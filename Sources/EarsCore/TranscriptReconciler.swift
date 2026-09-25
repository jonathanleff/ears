import Foundation

/// Stitches the live stabilizer output together with the whole-file
/// ("authoritative") pass that runs at finalization.
///
/// The rule is replacement, not merging: wherever the authoritative pass
/// produced text, it is the only text kept for that span. Live hypotheses are
/// retained solely for audio the authoritative pass did not cover, such as the
/// pauses between its segments or a candidate it rejected, and only where
/// another decode has not already placed the same word. Word-level alignment
/// of the two passes was tried before and interleaved their wording whenever
/// they disagreed ("Overlapping hypotheses interleaved the same words.").
public struct TranscriptReconciler: Sendable {
    /// Authoritative spans are widened by this much on each side before live
    /// words are tested against them. Whisper's segment boundaries jitter by a
    /// few hundred milliseconds between the streaming and whole-file decodes, and
    /// a live word straddling a boundary is the same word the authoritative pass
    /// already transcribed, not new speech.
    public static let coverageTolerance: TimeInterval = 0.35

    /// A live word outside authoritative coverage is still dropped when another
    /// decode placed a word with the same normalized spelling this close to it,
    /// or overlapping it. Whisper stretches a word's start back across the pause
    /// before it, so a live copy of the first word of the next authoritative
    /// segment ends on that word while its midpoint sits in the pause ("then Then").
    /// Where the whole-file pass lost a window, overlapping live decode windows
    /// re-emit the same words. Words of one live segment are never compared with
    /// each other, so a stutter inside one decode survives.
    public static let duplicateWordTolerance: TimeInterval = 0.3

    /// Only the last this-many seconds of a word are compared for duplicates.
    /// The stretched start of a long word must not reach back to an earlier,
    /// separate utterance of the same word.
    public static let spokenWordSpan: TimeInterval = 0.8

    private let tolerance: TimeInterval

    public init(coverageTolerance: TimeInterval = TranscriptReconciler.coverageTolerance) {
        tolerance = coverageTolerance
    }

    public func reconcile(stabilized: [TranscriptSegment], authoritative: [TranscriptSegment]) -> [TranscriptSegment] {
        AudioSource.allCases.flatMap { source in
            reconcileSource(
                stabilized.filter { $0.source == source },
                authoritative.filter { $0.source == source }
            )
        }.sorted {
            if $0.segment.startOffset != $1.segment.startOffset {
                return $0.segment.startOffset < $1.segment.startOffset
            }
            if $0.segment.source != $1.segment.source {
                return $0.segment.source.rawValue < $1.segment.source.rawValue
            }
            return $0.sequence < $1.sequence
        }.map(\.segment)
    }

    private struct Token {
        let raw: String
        let key: String
        /// Decoder words spelling this token: usually one, several when
        /// WhisperKit splits a token (" well" + "-known" for "well-known").
        let words: [TranscriptWord]

        var interval: ClosedRange<TimeInterval>? {
            guard let first = words.first, let last = words.last else { return nil }
            return first.startOffset...max(first.startOffset, last.endOffset)
        }
    }

    private struct Fragment {
        let segment: TranscriptSegment
        let sequence: Int
    }

    /// A word already in the transcript, keyed by its normalized spelling.
    private struct PlacedWord {
        let interval: ClosedRange<TimeInterval>
        /// Index of the live segment that placed it; nil for authoritative text.
        let owner: Int?
    }

    private func reconcileSource(_ live: [TranscriptSegment], _ whole: [TranscriptSegment]) -> [Fragment] {
        let whole = whole.sorted { $0.startOffset < $1.startOffset }
        var result = whole.enumerated().map { Fragment(segment: $0.element, sequence: $0.offset) }
        let coverage = coverageIntervals(whole)
        var placed: [String: [PlacedWord]] = [:]
        for token in whole.flatMap(tokens) {
            guard !token.key.isEmpty, let interval = token.interval else { continue }
            placed[token.key, default: []].append(PlacedWord(interval: interval, owner: nil))
        }
        for (owner, segment) in live.sorted(by: { $0.startOffset < $1.startOffset }).enumerated() {
            let tokens = self.tokens(segment)
            let slots = tokenSlots(segment, count: tokens.count)
            let timed = tokens.contains { $0.interval != nil }
            var keep: [Bool] = []
            for (index, token) in tokens.enumerated() {
                guard timed else {
                    let instant = (slots[index] + slots[index + 1]) / 2
                    keep.append(!coverage.contains { $0.contains(instant) })
                    continue
                }
                // A punctuation-only token with no decoder word of its own
                // follows the word before it.
                guard let interval = token.interval else {
                    keep.append(keep.last ?? true)
                    continue
                }
                let instant = (interval.lowerBound + interval.upperBound) / 2
                keep.append(
                    !coverage.contains { $0.contains(instant) }
                        && !isDuplicate(token.key, interval, owner: owner, in: placed)
                )
            }
            for (index, token) in tokens.enumerated() where keep[index] {
                guard !token.key.isEmpty, let interval = token.interval else { continue }
                placed[token.key, default: []].append(PlacedWord(interval: interval, owner: owner))
            }
            result += fragments(segment, tokens: tokens, keep: keep, slots: slots, sequence: result.count)
        }
        return result
    }

    /// Padded, merged authoritative spans in ascending order.
    private func coverageIntervals(_ whole: [TranscriptSegment]) -> [ClosedRange<TimeInterval>] {
        var intervals: [ClosedRange<TimeInterval>] = []
        for segment in whole {
            let range = (segment.startOffset - tolerance)...(segment.endOffset + tolerance)
            if let last = intervals.last, range.lowerBound <= last.upperBound {
                intervals[intervals.count - 1] = last.lowerBound...max(last.upperBound, range.upperBound)
            } else {
                intervals.append(range)
            }
        }
        return intervals
    }

    /// Whether a word spelled `key` from another decode, the authoritative text
    /// or an earlier live segment, lies within `duplicateWordTolerance` of the
    /// live word at `interval` or overlaps it.
    private func isDuplicate(
        _ key: String,
        _ interval: ClosedRange<TimeInterval>,
        owner: Int,
        in placed: [String: [PlacedWord]]
    ) -> Bool {
        guard !key.isEmpty, let candidates = placed[key] else { return false }
        let live = spoken(interval)
        return candidates.contains { word in
            guard word.owner != owner else { return false }
            // An authoritative word that ends before the live word is spoken
            // is a separate utterance: a short reply that only the live pass
            // caught ("Is that okay?" "Okay.").
            if word.owner == nil, word.interval.upperBound < live.lowerBound { return false }
            let other = spoken(word.interval)
            let gap = max(other.lowerBound, live.lowerBound) - min(other.upperBound, live.upperBound)
            return gap <= Self.duplicateWordTolerance
        }
    }

    /// The last `spokenWordSpan` of a word. Whisper absorbs the silence before
    /// a word into its start, so a long word was spoken at its end.
    private func spoken(_ interval: ClosedRange<TimeInterval>) -> ClosedRange<TimeInterval> {
        max(interval.lowerBound, interval.upperBound - Self.spokenWordSpan)...interval.upperBound
    }

    /// Whitespace tokens of the segment text, each paired with the decoder
    /// words that spell it. WhisperKit's words do not always split where the
    /// text does (" well" + "-known" for "well-known"), so words are consumed
    /// until their normalized spellings concatenate to the token's. It also
    /// leaves some punctuation as a word of its own (" 20" + "%" for "20%");
    /// such a word goes to the token whose text ends with it, not the next one.
    /// When the two cannot be aligned, no token carries timing and callers fall
    /// back to evenly spaced estimates.
    private func tokens(_ segment: TranscriptSegment) -> [Token] {
        let raw = segment.text.split(whereSeparator: \.isWhitespace).map(String.init)
        let untimed = raw.map { Token(raw: $0, key: normalize($0), words: []) }
        let pieces = segment.words.flatMap { word in
            word.text.split(whereSeparator: \.isWhitespace).map {
                (text: String($0), key: normalize(String($0)), word: word)
            }
        }
        guard !pieces.isEmpty else { return untimed }
        var result: [Token] = []
        var next = 0
        for text in raw {
            let key = normalize(text)
            var spelled = ""
            var words: [TranscriptWord] = []
            if key.isEmpty {
                while next < pieces.count, pieces[next].key.isEmpty {
                    words.append(pieces[next].word)
                    next += 1
                }
            } else {
                while next < pieces.count, spelled.count < key.count {
                    spelled += pieces[next].key
                    words.append(pieces[next].word)
                    next += 1
                    guard key.hasPrefix(spelled) else { return untimed }
                }
                guard spelled == key else { return untimed }
                var trailing = Substring(unspelledSuffix(text))
                let spelledTrailing = unspelledSuffix(pieces[next - 1].text)
                if trailing.hasPrefix(spelledTrailing) {
                    trailing = trailing.dropFirst(spelledTrailing.count)
                    while next < pieces.count, pieces[next].key.isEmpty, trailing.hasPrefix(pieces[next].text) {
                        trailing = trailing.dropFirst(pieces[next].text.count)
                        words.append(pieces[next].word)
                        next += 1
                    }
                }
            }
            result.append(Token(raw: text, key: key, words: words.reduce(into: []) { unique, word in
                if unique.last != word { unique.append(word) }
            }))
        }
        guard pieces[next...].allSatisfy({ $0.key.isEmpty }) else { return untimed }
        return result
    }

    private func normalize(_ text: String) -> String {
        String(text.lowercased().unicodeScalars.filter(isSpelled))
    }

    private func isSpelled(_ scalar: Unicode.Scalar) -> Bool {
        CharacterSet.alphanumerics.contains(scalar) || scalar == "'" || scalar == "\u{2019}"
    }

    /// The characters after the last one `normalize` keeps: "%," for "20%,".
    private func unspelledSuffix(_ text: String) -> String {
        let scalars = text.unicodeScalars
        guard let last = scalars.lastIndex(where: isSpelled) else { return text }
        return String(scalars[scalars.index(after: last)...])
    }

    /// `count + 1` boundaries dividing the segment evenly between its tokens.
    /// Used only when the segment carries no decoder word timings.
    private func tokenSlots(_ segment: TranscriptSegment, count: Int) -> [TimeInterval] {
        let duration = segment.endOffset - segment.startOffset
        return (0...max(count, 1)).map { index in
            segment.startOffset + duration * Double(index) / Double(max(count, 1))
        }
    }

    private func fragments(
        _ original: TranscriptSegment,
        tokens: [Token],
        keep: [Bool],
        slots: [TimeInterval],
        sequence: Int
    ) -> [Fragment] {
        if keep.allSatisfy({ $0 }) {
            return [Fragment(segment: original, sequence: sequence)]
        }
        var result: [Fragment] = []
        var index = 0
        while index < tokens.count {
            guard keep[index] else { index += 1; continue }
            let start = index
            index += 1
            while index < tokens.count && keep[index] { index += 1 }
            let retained = tokens[start..<index]
            var segment = original
            segment.id = UUID()
            segment.text = retained.map(\.raw).joined(separator: " ")
            segment.words = retained.flatMap(\.words).reduce(into: []) { words, word in
                if words.last != word { words.append(word) }
            }
            if let first = segment.words.first, let last = segment.words.last {
                segment.startOffset = first.startOffset
                segment.endOffset = last.endOffset
            } else {
                // Legacy transcripts lack word timing. Bound fragment-level
                // estimates to the source range; leave words empty so these
                // estimates can never masquerade as decoder word timestamps.
                segment.startOffset = slots[start]
                segment.endOffset = slots[index]
            }
            result.append(Fragment(segment: segment, sequence: sequence + result.count))
        }
        return result
    }
}

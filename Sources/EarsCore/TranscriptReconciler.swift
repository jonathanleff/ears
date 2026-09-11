import Foundation

/// Stitches the live stabilizer output together with the whole-file
/// ("authoritative") pass that runs at finalization.
///
/// The rule is replacement, not merging: wherever the authoritative pass
/// produced text, it is the only text kept for that span. Live hypotheses are
/// retained solely for audio the authoritative pass did not cover, such as the
/// pauses between its segments or a candidate it rejected. Word-level alignment
/// of the two passes was tried before and interleaved their wording whenever
/// they disagreed ("Overlapping hypotheses interleaved the same words.").
public struct TranscriptReconciler: Sendable {
    /// Authoritative spans are widened by this much on each side before live
    /// words are tested against them. Whisper's segment boundaries jitter by a
    /// few hundred milliseconds between the streaming and whole-file decodes, and
    /// a live word straddling a boundary is the same word the authoritative pass
    /// already transcribed, not new speech.
    public static let coverageTolerance: TimeInterval = 0.35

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
        let word: TranscriptWord?
    }

    private struct Fragment {
        let segment: TranscriptSegment
        let sequence: Int
    }

    private func reconcileSource(_ live: [TranscriptSegment], _ whole: [TranscriptSegment]) -> [Fragment] {
        let whole = whole.sorted { $0.startOffset < $1.startOffset }
        var result = whole.enumerated().map { Fragment(segment: $0.element, sequence: $0.offset) }
        guard !whole.isEmpty else {
            return live.sorted { $0.startOffset < $1.startOffset }
                .enumerated().map { Fragment(segment: $0.element, sequence: $0.offset) }
        }
        let coverage = coverageIntervals(whole)
        for segment in live.sorted(by: { $0.startOffset < $1.startOffset }) {
            let tokens = self.tokens(segment)
            let slots = tokenSlots(segment, count: tokens.count)
            let keep = tokens.indices.map { index -> Bool in
                let instant = tokens[index].word.map { ($0.startOffset + $0.endOffset) / 2 }
                    ?? (slots[index] + slots[index + 1]) / 2
                return !coverage.contains { $0.contains(instant) }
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

    private func tokens(_ segment: TranscriptSegment) -> [Token] {
        let raw = segment.text.split(whereSeparator: \.isWhitespace).map(String.init)
        let words = segment.words.flatMap { word in
            word.text.split(whereSeparator: \.isWhitespace).map { (normalize(String($0)), word) }
        }
        let wordsMatch = raw.map(normalize) == words.map { $0.0 }
        return raw.enumerated().map { index, text in
            Token(raw: text, word: wordsMatch ? words[index].1 : nil)
        }
    }

    private func normalize(_ text: String) -> String {
        String(text.lowercased().unicodeScalars.filter {
            CharacterSet.alphanumerics.contains($0) || $0 == "'" || $0 == "\u{2019}"
        })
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
            segment.words = retained.compactMap(\.word).reduce(into: []) { words, word in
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

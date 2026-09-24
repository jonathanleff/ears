import Foundation

/// Removes remote participants' speech that the microphone picked up from the
/// laptop or conference speakers.
///
/// The microphone is captured raw, so on a speakers-on call every remote
/// sentence reaches Whisper twice: cleanly on the system-audio track and again,
/// quieter and reverberant, on the microphone. The system track is the
/// reference: a run of microphone words that repeats the system transcript at a
/// consistent delay is echo, not a person in the room. Nothing here reads
/// audio; it works from the two transcripts and their word timings.
///
/// The two tracks are timestamped from their own first buffers, so the delay is
/// estimated from the transcripts before any word is judged. When no consistent
/// delay exists (headphones, a conference speaker with its own echo
/// cancellation, or a room-only meeting) nothing is removed.
public enum RemoteEchoFilter {
    /// Largest microphone-minus-system delay considered: capture start skew plus
    /// output and acoustic latency.
    public static let maximumTrackOffset: TimeInterval = 2
    public static let offsetBinWidth: TimeInterval = 0.1
    /// Matched words needed before a delay counts as echo rather than coincidence.
    public static let minimumOffsetVotes = 6
    /// Share of all candidate delays that must agree. Coincidental repeats of a
    /// word spread across the whole ±2 s window; echo piles up in one place.
    public static let minimumOffsetVoteShare = 0.4
    /// Only words this long vote on the delay, so "the" and "and" cannot fake one.
    public static let minimumOffsetTokenLength = 5
    /// Whisper word timings jitter between the clean and the echoed decode.
    public static let matchTolerance: TimeInterval = 0.8
    /// Unmatched words tolerated inside an echoed run: the echo is quieter and
    /// Whisper mishears some of it.
    public static let maximumFilledGap = 2
    public static let minimumEchoRunMatches = 3
    /// A segment whose words mostly repeat the system track is echo as a whole.
    public static let segmentEchoShare = 0.6
    /// A microphone speaker whose speaking time is mostly echo is a remote
    /// participant heard through the speakers.
    public static let echoSpeakerShare = 0.5

    public struct Result: Sendable, Equatable {
        public var segments: [TranscriptSegment]
        /// Microphone-timeline spans whose words were removed as echo.
        public var echoIntervals: [ClosedRange<TimeInterval>]
        /// Microphone time minus system time for the same sound, when echo was found.
        public var trackOffset: TimeInterval?
        public var removedWordCount: Int

        public init(
            segments: [TranscriptSegment],
            echoIntervals: [ClosedRange<TimeInterval>] = [],
            trackOffset: TimeInterval? = nil,
            removedWordCount: Int = 0
        ) {
            self.segments = segments
            self.echoIntervals = echoIntervals
            self.trackOffset = trackOffset
            self.removedWordCount = removedWordCount
        }
    }

    struct Token {
        var normalized: String
        var time: TimeInterval
    }

    public static func filter(_ segments: [TranscriptSegment]) -> Result {
        let systemTokens = segments
            .filter { $0.source == .others }
            .flatMap { words(of: $0).words }
            .map { Token(normalized: normalize($0.text), time: midpoint($0)) }
            .filter { !$0.normalized.isEmpty }
            .sorted { $0.time < $1.time }
        let microphoneSegments = segments.filter { $0.source == .me }
        guard !systemTokens.isEmpty, !microphoneSegments.isEmpty else { return Result(segments: segments) }
        let microphoneTokens = microphoneSegments
            .flatMap { words(of: $0).words }
            .map { Token(normalized: normalize($0.text), time: midpoint($0)) }
            .filter { !$0.normalized.isEmpty }
        guard let offset = estimateOffset(microphone: microphoneTokens, system: systemTokens) else {
            return Result(segments: segments)
        }

        var output: [TranscriptSegment] = []
        var intervals: [ClosedRange<TimeInterval>] = []
        var removedWordCount = 0
        for segment in segments {
            guard segment.source == .me else {
                output.append(segment)
                continue
            }
            let (segmentWords, synthesized) = words(of: segment)
            let removed = echoMask(for: segmentWords, system: systemTokens, offset: offset)
            guard removed.contains(true) else {
                output.append(segment)
                continue
            }
            if synthesized {
                // Without real word timings a partial cut would invent boundaries.
                guard !removed.contains(false) else {
                    output.append(segment)
                    continue
                }
                intervals.append(segment.startOffset...max(segment.startOffset, segment.endOffset))
                removedWordCount += segmentWords.count
                continue
            }
            removedWordCount += removed.filter { $0 }.count
            intervals += runs(of: true, in: removed).map { run in
                segmentWords[run.lowerBound].startOffset...max(
                    segmentWords[run.lowerBound].startOffset,
                    segmentWords[run.upperBound].endOffset
                )
            }
            output += rebuild(segment, keeping: runs(of: false, in: removed))
        }
        return Result(
            segments: output,
            echoIntervals: merged(intervals),
            trackOffset: offset,
            removedWordCount: removedWordCount
        )
    }

    /// Microphone speakers whose speaking time is mostly echo.
    public static func echoSpeakerIDs(
        in microphoneRanges: [DiarizationRange],
        echoIntervals: [ClosedRange<TimeInterval>]
    ) -> Set<String> {
        guard !echoIntervals.isEmpty else { return [] }
        let intervals = merged(echoIntervals)
        var totals: [String: (duration: TimeInterval, echo: TimeInterval)] = [:]
        for range in microphoneRanges {
            let duration = max(0, range.endOffset - range.startOffset)
            let echo = intervals.reduce(0.0) { sum, interval in
                sum + max(0, min(range.endOffset, interval.upperBound) - max(range.startOffset, interval.lowerBound))
            }
            totals[range.speakerID, default: (0, 0)].duration += duration
            totals[range.speakerID, default: (0, 0)].echo += echo
        }
        return Set(totals.compactMap { speakerID, total in
            total.duration > 0 && total.echo / total.duration >= echoSpeakerShare ? speakerID : nil
        })
    }

    /// Drops microphone words that the diarizer placed in an echo speaker's
    /// ranges while the system track was carrying speech. These are the echoed
    /// words Whisper misheard badly enough that the text match missed them.
    /// A word in an echo range while the system track was silent cannot be
    /// echo, so it is kept, and so is anything a real room speaker also covers.
    public static func removingEchoSpeakerSpeech(
        from segments: [TranscriptSegment],
        echoRanges: [DiarizationRange],
        keptRanges: [DiarizationRange],
        trackOffset: TimeInterval
    ) -> [TranscriptSegment] {
        guard !echoRanges.isEmpty else { return segments }
        let systemSpeech = merged(segments.filter { $0.source == .others }.map { segment in
            (segment.startOffset + trackOffset - matchTolerance)...(max(segment.startOffset, segment.endOffset) + trackOffset + matchTolerance)
        })
        func isEcho(_ instant: TimeInterval) -> Bool {
            echoRanges.contains { $0.startOffset <= instant && instant <= $0.endOffset }
                && !keptRanges.contains { $0.startOffset <= instant && instant <= $0.endOffset }
                && systemSpeech.contains { $0.contains(instant) }
        }
        return segments.flatMap { segment -> [TranscriptSegment] in
            guard segment.source == .me else { return [segment] }
            guard !segment.words.isEmpty else {
                return isEcho((segment.startOffset + segment.endOffset) / 2) ? [] : [segment]
            }
            let removed = segment.words.map { isEcho(midpoint($0)) }
            guard removed.contains(true) else { return [segment] }
            return rebuild(segment, keeping: runs(of: false, in: removed))
        }
    }

    // MARK: - Delay estimation

    static func estimateOffset(microphone: [Token], system: [Token]) -> TimeInterval? {
        var deltas: [TimeInterval] = []
        for token in microphone where token.normalized.count >= minimumOffsetTokenLength {
            var index = lowerBound(system, time: token.time - maximumTrackOffset)
            while index < system.count, system[index].time <= token.time + maximumTrackOffset {
                if system[index].normalized == token.normalized {
                    deltas.append(token.time - system[index].time)
                }
                index += 1
            }
        }
        guard deltas.count >= minimumOffsetVotes else { return nil }
        let binCount = Int((2 * maximumTrackOffset / offsetBinWidth).rounded()) + 1
        var bins = [Int](repeating: 0, count: binCount)
        for delta in deltas {
            let bin = Int(((delta + maximumTrackOffset) / offsetBinWidth).rounded())
            bins[min(binCount - 1, max(0, bin))] += 1
        }
        var bestCenter = 0
        var bestVotes = -1
        for center in bins.indices {
            let votes = bins[max(0, center - 1)...min(binCount - 1, center + 1)].reduce(0, +)
            if votes > bestVotes {
                bestVotes = votes
                bestCenter = center
            }
        }
        guard bestVotes >= minimumOffsetVotes,
              Double(bestVotes) >= minimumOffsetVoteShare * Double(deltas.count) else { return nil }
        let center = Double(bestCenter) * offsetBinWidth - maximumTrackOffset
        let peak = deltas.filter { abs($0 - center) <= 1.5 * offsetBinWidth }.sorted()
        guard !peak.isEmpty else { return nil }
        return peak.count.isMultiple(of: 2)
            ? (peak[peak.count / 2 - 1] + peak[peak.count / 2]) / 2
            : peak[peak.count / 2]
    }

    // MARK: - Word decisions

    /// `true` for each word judged to be echo.
    static func echoMask(for words: [TranscriptWord], system: [Token], offset: TimeInterval) -> [Bool] {
        let normalized = words.map { normalize($0.text) }
        let content = normalized.indices.filter { !normalized[$0].isEmpty }
        guard !content.isEmpty else { return words.map { _ in false } }
        let matched = content.map { index in
            matches(normalized[index], at: midpoint(words[index]) - offset, in: system)
        }

        // Fill short misheard gaps between matched words, then keep only runs
        // with enough real matches to rule out a coincidence.
        var echo = matched
        var position = 0
        while position < content.count {
            guard !matched[position] else {
                position += 1
                continue
            }
            var end = position
            while end < content.count, !matched[end] { end += 1 }
            if position > 0, end < content.count, end - position <= maximumFilledGap {
                for index in position..<end { echo[index] = true }
            }
            position = end
        }
        var removedContent = [Bool](repeating: false, count: content.count)
        for run in runs(of: true, in: echo) {
            let runMatches = run.filter { matched[$0] }.count
            if runMatches >= minimumEchoRunMatches {
                for index in run { removedContent[index] = true }
            }
        }
        let matchedCount = matched.filter { $0 }.count
        if Double(matchedCount) / Double(content.count) >= segmentEchoShare {
            removedContent = removedContent.map { _ in true }
        }

        // Punctuation-only words follow the nearest preceding content word.
        var mask = [Bool](repeating: false, count: words.count)
        var contentPosition = 0
        for index in words.indices {
            if contentPosition < content.count, content[contentPosition] == index {
                mask[index] = removedContent[contentPosition]
                contentPosition += 1
            } else {
                mask[index] = contentPosition > 0
                    ? removedContent[contentPosition - 1]
                    : removedContent[0]
            }
        }
        return mask
    }

    static func matches(_ word: String, at systemTime: TimeInterval, in system: [Token]) -> Bool {
        var index = lowerBound(system, time: systemTime - matchTolerance)
        while index < system.count, system[index].time <= systemTime + matchTolerance {
            if isSameWord(word, system[index].normalized) { return true }
            index += 1
        }
        return false
    }

    static func isSameWord(_ lhs: String, _ rhs: String) -> Bool {
        if lhs == rhs { return true }
        let lhsCharacters = Array(lhs)
        let rhsCharacters = Array(rhs)
        guard min(lhsCharacters.count, rhsCharacters.count) >= 5,
              abs(lhsCharacters.count - rhsCharacters.count) <= 1 else { return false }
        return editDistance(lhsCharacters, rhsCharacters) <= 1
    }

    static func editDistance(_ lhs: [Character], _ rhs: [Character]) -> Int {
        var previous = Array(0...rhs.count)
        for (i, left) in lhs.enumerated() {
            var current = [i + 1] + [Int](repeating: 0, count: rhs.count)
            for (j, right) in rhs.enumerated() {
                current[j + 1] = min(previous[j + 1] + 1, current[j] + 1, previous[j] + (left == right ? 0 : 1))
            }
            previous = current
        }
        return previous[rhs.count]
    }

    static func normalize(_ text: String) -> String {
        String(String.UnicodeScalarView(text.lowercased().unicodeScalars.filter(CharacterSet.alphanumerics.contains)))
    }

    // MARK: - Helpers

    /// A segment's words, or its text spread evenly over its span when Whisper
    /// returned no word timings.
    private static func words(of segment: TranscriptSegment) -> (words: [TranscriptWord], synthesized: Bool) {
        guard segment.words.isEmpty else { return (segment.words, false) }
        let parts = segment.text.split(whereSeparator: \.isWhitespace).map(String.init)
        guard !parts.isEmpty else { return ([], true) }
        let step = max(0, segment.endOffset - segment.startOffset) / Double(parts.count)
        return (parts.enumerated().map { index, text in
            TranscriptWord(
                text: text,
                startOffset: segment.startOffset + Double(index) * step,
                endOffset: segment.startOffset + Double(index + 1) * step,
                probability: 0
            )
        }, true)
    }

    private static func rebuild(_ segment: TranscriptSegment, keeping groups: [ClosedRange<Int>]) -> [TranscriptSegment] {
        var rebuilt: [TranscriptSegment] = []
        for group in groups {
            let words = Array(segment.words[group])
            let text = TranscriptSanitizer.clean(words.map(\.text).joined())
            guard !text.isEmpty, let first = words.first, let last = words.last else { continue }
            rebuilt.append(TranscriptSegment(
                id: rebuilt.isEmpty ? segment.id : UUID(),
                source: segment.source,
                startOffset: first.startOffset,
                endOffset: last.endOffset,
                text: text,
                isFinal: segment.isFinal,
                confidence: segment.confidence,
                diagnostics: segment.diagnostics,
                words: words,
                speakerAssignment: segment.speakerAssignment
            ))
        }
        return rebuilt
    }

    private static func runs(of value: Bool, in flags: [Bool]) -> [ClosedRange<Int>] {
        var result: [ClosedRange<Int>] = []
        var start: Int?
        for index in flags.indices {
            if flags[index] == value {
                if start == nil { start = index }
            } else if let runStart = start {
                result.append(runStart...(index - 1))
                start = nil
            }
        }
        if let start { result.append(start...(flags.count - 1)) }
        return result
    }

    private static func midpoint(_ word: TranscriptWord) -> TimeInterval {
        (word.startOffset + word.endOffset) / 2
    }

    private static func lowerBound(_ tokens: [Token], time: TimeInterval) -> Int {
        var low = 0
        var high = tokens.count
        while low < high {
            let middle = (low + high) / 2
            if tokens[middle].time < time { low = middle + 1 } else { high = middle }
        }
        return low
    }

    static func merged(_ intervals: [ClosedRange<TimeInterval>]) -> [ClosedRange<TimeInterval>] {
        var result: [ClosedRange<TimeInterval>] = []
        for interval in intervals.sorted(by: { $0.lowerBound < $1.lowerBound }) {
            if let last = result.last, interval.lowerBound <= last.upperBound {
                result[result.count - 1] = last.lowerBound...max(last.upperBound, interval.upperBound)
            } else {
                result.append(interval)
            }
        }
        return result
    }
}

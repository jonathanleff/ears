import Foundation

/// What the echo filter removed from a session's microphone transcript, saved
/// with the session so a later re-diarization of the retained tracks can still
/// recognize the echo cluster after the echoed words are gone.
public struct SpeakerEchoRecord: Codable, Hashable, Sendable {
    /// Microphone time minus system time for the same sound.
    public var trackOffset: TimeInterval
    /// Microphone-timeline spans whose words were removed as echo.
    public var intervals: [ClosedRange<TimeInterval>]
    public var removedWordCount: Int

    public init(trackOffset: TimeInterval, intervals: [ClosedRange<TimeInterval>], removedWordCount: Int) {
        self.trackOffset = trackOffset
        self.intervals = intervals
        self.removedWordCount = removedWordCount
    }
}

/// Removes remote participants' speech that the microphone picked up from the
/// laptop or conference speakers.
///
/// The microphone is captured raw, so on a speakers-on call every remote
/// sentence reaches Whisper twice: cleanly on the system-audio track and again,
/// quieter and reverberant, on the microphone. The system track is the
/// reference: a run of microphone words that repeats the system transcript, in
/// order and at a consistent delay, is echo rather than a person in the room.
/// Nothing here reads audio; it works from the two transcripts and their word
/// timings.
///
/// Deleting a real person's words is the worst outcome, so every rule errs
/// toward keeping speech. A short echoed phrase ("sounds good") is left in
/// place rather than risk removing the same phrase said in the room.
///
/// The tracks are timestamped from their own first buffers. When the capture
/// recorded how much later the microphone started (`microphoneStartDelay`), echo
/// can only arrive at a small positive acoustic delay after that correction, so
/// a microphone that leads the system track (the remote side playing your own
/// voice back) is never treated as echo. Without it, the delay is estimated in
/// both directions. When no consistent delay exists (headphones, a speakerphone
/// with its own echo cancellation, or a room-only meeting) nothing is removed.
public enum RemoteEchoFilter {
    /// Largest microphone-minus-system delay considered when the capture start
    /// gap is unknown: start skew plus output and acoustic latency.
    public static let maximumTrackOffset: TimeInterval = 2
    /// With a known start gap: how far the echo may lead the corrected system
    /// time (host-clock jitter between the two first buffers) …
    public static let startDelayTolerance: TimeInterval = 0.15
    /// … and how far it may trail it (output buffering, Bluetooth, room).
    public static let maximumAcousticDelay: TimeInterval = 1
    public static let offsetBinWidth: TimeInterval = 0.1
    /// Matched words needed before a delay counts as echo rather than coincidence.
    public static let minimumOffsetVotes = 6
    /// Share of all candidate delays that must agree. Coincidental repeats of a
    /// word spread across the whole window; echo piles up in one place.
    public static let minimumOffsetVoteShare = 0.4
    /// Words this long are distinctive: only they vote on the delay, and a run
    /// needs some of them, so "the", "and" and "that" cannot fake echo.
    public static let minimumOffsetTokenLength = 5
    /// Whisper word timings jitter between the clean and the echoed decode.
    public static let matchTolerance: TimeInterval = 0.8
    /// Unmatched words tolerated inside an echoed run: the echo is quieter and
    /// Whisper mishears some of it.
    public static let maximumFilledGap = 2
    public static let minimumEchoRunMatches = 3
    public static let minimumEchoRunDistinctiveMatches = 2
    /// A segment without word timings cannot be cut, so it is removed only when
    /// nearly all of it repeats the system track.
    public static let untimedSegmentEchoShare = 0.75
    /// A microphone speaker whose speaking time is overwhelmingly echo is a
    /// remote participant heard through the speakers.
    public static let echoSpeakerShare = 0.8
    /// Padding around system-audio speech when removing an echo speaker's
    /// remaining words.
    public static let systemSpeechPadding: TimeInterval = 0.3
    /// Share of an untimed segment's span that must be echo speech before the
    /// echo-speaker pass removes it.
    public static let untimedEchoSpeakerCoverage = 0.8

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

        /// What to save with the session, when echo was found.
        public var record: SpeakerEchoRecord? {
            trackOffset.map {
                SpeakerEchoRecord(trackOffset: $0, intervals: echoIntervals, removedWordCount: removedWordCount)
            }
        }

        /// Falls back to echo removed by an earlier pass over the same session,
        /// so re-running the pipeline on an already filtered transcript still
        /// recognizes the echo cluster. When this pass found echo itself, the
        /// transcript was not filtered before and the earlier record is ignored
        /// rather than counted twice.
        public func including(_ earlier: SpeakerEchoRecord?) -> Result {
            guard let earlier, trackOffset == nil else { return self }
            var combined = self
            combined.trackOffset = earlier.trackOffset
            combined.echoIntervals = earlier.intervals
            combined.removedWordCount = earlier.removedWordCount
            return combined
        }
    }

    struct Token {
        var normalized: String
        var time: TimeInterval
    }

    /// - Parameter microphoneStartDelay: how many seconds after the system track
    ///   the microphone track's first sample was captured, when known.
    public static func filter(_ segments: [TranscriptSegment], microphoneStartDelay: TimeInterval? = nil) -> Result {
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
        guard let offset = estimateOffset(
            microphone: microphoneTokens,
            system: systemTokens,
            window: offsetWindow(microphoneStartDelay: microphoneStartDelay)
        ) else {
            return Result(segments: segments)
        }

        var used = Set<Int>()
        var output: [TranscriptSegment] = []
        var intervals: [ClosedRange<TimeInterval>] = []
        var removedWordCount = 0
        for segment in segments.sorted(by: { $0.startOffset < $1.startOffset }) {
            guard segment.source == .me else {
                output.append(segment)
                continue
            }
            let (segmentWords, synthesized) = words(of: segment)
            let decision = echoDecision(for: segmentWords, system: systemTokens, offset: offset, used: used)
            if synthesized {
                // Without real word timings a partial cut would invent boundaries.
                guard decision.qualifies,
                      Double(decision.matchedCount) / Double(max(1, decision.contentCount)) >= untimedSegmentEchoShare else {
                    output.append(segment)
                    continue
                }
                used.formUnion(decision.matchedSystemIndices)
                intervals.append(segment.startOffset...max(segment.startOffset, segment.endOffset))
                removedWordCount += segmentWords.count
                continue
            }
            let removed = decision.mask
            guard removed.contains(true) else {
                output.append(segment)
                continue
            }
            used.formUnion(decision.removedSystemIndices)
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
            segments: output.sorted { lhs, rhs in
                if lhs.startOffset == rhs.startOffset { return lhs.source.rawValue < rhs.source.rawValue }
                return lhs.startOffset < rhs.startOffset
            },
            echoIntervals: merged(intervals),
            trackOffset: offset,
            removedWordCount: removedWordCount
        )
    }

    /// The microphone-minus-system delays echo can physically have.
    static func offsetWindow(microphoneStartDelay: TimeInterval?) -> ClosedRange<TimeInterval> {
        guard let delay = microphoneStartDelay, delay.isFinite else {
            return -maximumTrackOffset...maximumTrackOffset
        }
        // A sound played at system time t reaches the microphone after the
        // acoustic delay, and the microphone clock reads that instant `delay`
        // seconds lower than the system clock does.
        return (-delay - startDelayTolerance)...(-delay + maximumAcousticDelay)
    }

    /// Microphone speakers whose speaking time is overwhelmingly echo. The only
    /// microphone speaker is never one: with a single cluster the diarizer has
    /// merged the local voice with any echo, and dropping it would drop the user.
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
        let echoIDs = Set(totals.compactMap { speakerID, total in
            total.duration > 0 && total.echo / total.duration >= echoSpeakerShare ? speakerID : nil
        })
        return echoIDs.count < totals.count ? echoIDs : []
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
        let systemSpeech = Self.systemSpeech(in: segments, trackOffset: trackOffset)
        func isEcho(_ instant: TimeInterval) -> Bool {
            echoRanges.contains { $0.startOffset <= instant && instant <= $0.endOffset }
                && !keptRanges.contains { $0.startOffset <= instant && instant <= $0.endOffset }
                && systemSpeech.contains { $0.contains(instant) }
        }
        return segments.flatMap { segment -> [TranscriptSegment] in
            guard segment.source == .me else { return [segment] }
            guard !segment.words.isEmpty else {
                // Judge the whole span, not its midpoint: an untimed segment
                // cannot be cut, so it goes only when nearly all of it is echo.
                let samples = 20
                let span = max(0, segment.endOffset - segment.startOffset)
                let echoSamples = (0..<samples).filter { index in
                    isEcho(segment.startOffset + span * (Double(index) + 0.5) / Double(samples))
                }.count
                return Double(echoSamples) / Double(samples) >= untimedEchoSpeakerCoverage ? [] : [segment]
            }
            let removed = segment.words.map { isEcho(midpoint($0)) }
            guard removed.contains(true) else { return [segment] }
            return rebuild(segment, keeping: runs(of: false, in: removed))
        }
    }

    /// When the system track carried speech, on the microphone's timeline:
    /// each system segment shifted by `trackOffset` and padded by
    /// `systemSpeechPadding`, merged. Where the microphone picks up the
    /// speakers, any of this can reach it as echo.
    public static func systemSpeech(
        in segments: [TranscriptSegment],
        trackOffset: TimeInterval
    ) -> [ClosedRange<TimeInterval>] {
        merged(segments.filter { $0.source == .others }.map { segment in
            (segment.startOffset + trackOffset - systemSpeechPadding)...(max(segment.startOffset, segment.endOffset) + trackOffset + systemSpeechPadding)
        })
    }

    // MARK: - Delay estimation

    static func estimateOffset(
        microphone: [Token],
        system: [Token],
        window: ClosedRange<TimeInterval> = -maximumTrackOffset...maximumTrackOffset
    ) -> TimeInterval? {
        var deltas: [TimeInterval] = []
        for token in microphone where token.normalized.count >= minimumOffsetTokenLength {
            var index = lowerBound(system, time: token.time - window.upperBound)
            while index < system.count, system[index].time <= token.time - window.lowerBound {
                if system[index].normalized == token.normalized {
                    deltas.append(token.time - system[index].time)
                }
                index += 1
            }
        }
        guard deltas.count >= minimumOffsetVotes else { return nil }
        let binCount = Int(((window.upperBound - window.lowerBound) / offsetBinWidth).rounded()) + 1
        var bins = [Int](repeating: 0, count: binCount)
        for delta in deltas {
            let bin = Int(((delta - window.lowerBound) / offsetBinWidth).rounded())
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
        let center = Double(bestCenter) * offsetBinWidth + window.lowerBound
        let peak = deltas.filter { abs($0 - center) <= 1.5 * offsetBinWidth }.sorted()
        guard !peak.isEmpty else { return nil }
        return peak.count.isMultiple(of: 2)
            ? (peak[peak.count / 2 - 1] + peak[peak.count / 2]) / 2
            : peak[peak.count / 2]
    }

    // MARK: - Word decisions

    struct EchoDecision {
        /// `true` for each word judged to be echo.
        var mask: [Bool]
        var contentCount: Int
        var matchedCount: Int
        /// Whether the matched words, taken as one run, carry enough evidence.
        var qualifies: Bool
        var matchedSystemIndices: [Int]
        /// System tokens matched by the words in `mask`.
        var removedSystemIndices: [Int]
    }

    /// Aligns a segment's words to the system transcript one-to-one and in order
    /// at the estimated delay, then keeps only runs with enough evidence: at
    /// least three matches, two of them distinctive words. Short function words
    /// alone never remove anything, and unmatched words outside a run (a reply
    /// after the echo, a backchannel) are never touched.
    static func echoDecision(
        for words: [TranscriptWord],
        system: [Token],
        offset: TimeInterval,
        used: Set<Int>
    ) -> EchoDecision {
        let normalized = words.map { normalize($0.text) }
        let content = normalized.indices.filter { !normalized[$0].isEmpty }
        guard !content.isEmpty else {
            return EchoDecision(
                mask: words.map { _ in false }, contentCount: 0, matchedCount: 0,
                qualifies: false, matchedSystemIndices: [], removedSystemIndices: []
            )
        }
        var matchedIndex = [Int?](repeating: nil, count: content.count)
        var lastSystemIndex = -1
        for (position, wordIndex) in content.enumerated() {
            let systemTime = midpoint(words[wordIndex]) - offset
            var index = max(lowerBound(system, time: systemTime - matchTolerance), lastSystemIndex + 1)
            while index < system.count, system[index].time <= systemTime + matchTolerance {
                if !used.contains(index), isSameWord(normalized[wordIndex], system[index].normalized) {
                    matchedIndex[position] = index
                    lastSystemIndex = index
                    break
                }
                index += 1
            }
        }
        let matched = matchedIndex.map { $0 != nil }
        func isDistinctive(_ position: Int) -> Bool {
            normalized[content[position]].count >= minimumOffsetTokenLength
        }
        func hasEvidence(_ positions: [Int]) -> Bool {
            let hits = positions.filter { matched[$0] }
            return hits.count >= minimumEchoRunMatches
                && hits.filter(isDistinctive).count >= minimumEchoRunDistinctiveMatches
        }

        // Fill short misheard gaps between matched words, then keep only runs
        // with enough real evidence to rule out a coincidence.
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
        for run in runs(of: true, in: echo) where hasEvidence(Array(run)) {
            for index in run { removedContent[index] = true }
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
        return EchoDecision(
            mask: mask,
            contentCount: content.count,
            matchedCount: matched.filter { $0 }.count,
            qualifies: hasEvidence(Array(content.indices)),
            matchedSystemIndices: matchedIndex.compactMap { $0 },
            removedSystemIndices: content.indices.compactMap { removedContent[$0] ? matchedIndex[$0] : nil }
        )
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

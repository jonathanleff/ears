import Foundation

public struct DiarizationRange: Codable, Hashable, Sendable {
    public var speakerID: String
    public var startOffset: TimeInterval
    public var endOffset: TimeInterval
    public var qualityScore: Float

    public init(speakerID: String, startOffset: TimeInterval, endOffset: TimeInterval, qualityScore: Float) {
        self.speakerID = speakerID
        self.startOffset = startOffset
        self.endOffset = endOffset
        self.qualityScore = qualityScore
    }
}

public struct DiarizationSpeakerSummary: Codable, Hashable, Sendable {
    public var speakerID: String
    public var rangeCount: Int
    public var totalDuration: TimeInterval
    public var firstOffset: TimeInterval
    public var lastOffset: TimeInterval
    public var averageQuality: Float

    public init(
        speakerID: String,
        rangeCount: Int,
        totalDuration: TimeInterval,
        firstOffset: TimeInterval,
        lastOffset: TimeInterval,
        averageQuality: Float
    ) {
        self.speakerID = speakerID
        self.rangeCount = rangeCount
        self.totalDuration = totalDuration
        self.firstOffset = firstOffset
        self.lastOffset = lastOffset
        self.averageQuality = averageQuality
    }
}

/// Stage timings for one whole-call speaker analysis (TSK-71), so long-recording
/// performance is recorded from real sessions and not only from benchmarks.
public struct DiarizationTimingReport: Codable, Hashable, Sendable {
    public var audioDuration: TimeInterval
    public var inference: TimeInterval
    public var embeddingWindowCount: Int
    public var embeddingExtraction: TimeInterval
    public var clustering: TimeInterval
    public var clusterCount: Int
    public var total: TimeInterval

    public var realTimeFactor: Double { audioDuration > 0 ? total / audioDuration : 0 }

    public init(
        audioDuration: TimeInterval,
        inference: TimeInterval,
        embeddingWindowCount: Int,
        embeddingExtraction: TimeInterval,
        clustering: TimeInterval,
        clusterCount: Int,
        total: TimeInterval
    ) {
        self.audioDuration = audioDuration
        self.inference = inference
        self.embeddingWindowCount = embeddingWindowCount
        self.embeddingExtraction = embeddingExtraction
        self.clustering = clustering
        self.clusterCount = clusterCount
        self.total = total
    }
}

public struct DiarizationDiagnosticReport: Codable, Hashable, Sendable {
    public var isAuthoritative: Bool
    public var warning: String?
    public var ranges: [DiarizationRange]
    public var speakers: [DiarizationSpeakerSummary]
    /// A single-track session's timings.
    public var timings: DiarizationTimingReport?
    /// An automatic session's timings, one entry per analysed track
    /// (`microphone`, `systemAudio`), rather than a sum that describes neither.
    public var trackTimings: [String: DiarizationTimingReport]?

    public init(
        isAuthoritative: Bool,
        warning: String?,
        ranges: [DiarizationRange],
        timings: DiarizationTimingReport? = nil,
        trackTimings: [String: DiarizationTimingReport]? = nil
    ) {
        self.isAuthoritative = isAuthoritative
        self.warning = warning
        self.ranges = ranges
        self.speakers = Self.summarize(ranges)
        self.timings = timings
        self.trackTimings = trackTimings
    }

    private static func summarize(_ ranges: [DiarizationRange]) -> [DiarizationSpeakerSummary] {
        let orderedIDs = ranges
            .sorted { lhs, rhs in
                if lhs.startOffset == rhs.startOffset { return lhs.speakerID < rhs.speakerID }
                return lhs.startOffset < rhs.startOffset
            }
            .reduce(into: [String]()) { ids, range in
                if !ids.contains(range.speakerID) { ids.append(range.speakerID) }
            }
        return orderedIDs.compactMap { speakerID in
            let speakerRanges = ranges.filter { $0.speakerID == speakerID }
            guard let firstOffset = speakerRanges.map(\.startOffset).min(),
                  let lastOffset = speakerRanges.map(\.endOffset).max() else { return nil }
            let durations = speakerRanges.map { max(0, $0.endOffset - $0.startOffset) }
            let totalDuration = durations.reduce(0, +)
            let weightedQuality = zip(speakerRanges, durations).reduce(0.0) { result, pair in
                result + Double(pair.0.qualityScore) * pair.1
            }
            return DiarizationSpeakerSummary(
                speakerID: speakerID,
                rangeCount: speakerRanges.count,
                totalDuration: totalDuration,
                firstOffset: firstOffset,
                lastOffset: lastOffset,
                averageQuality: totalDuration > 0 ? Float(weightedQuality / totalDuration) : 0
            )
        }
    }
}

public struct SpeakerIDRegistry: Sendable {
    /// The single speaker an automatic session finds on the microphone: the
    /// person wearing the headset or sitting at the laptop.
    public static let meSpeakerID = "me"
    /// System-audio speakers, and every speaker of a legacy single-track session.
    public static let remotePrefix = "remote"
    /// Microphone speakers of an automatic session.
    public static let roomPrefix = "room"

    private var canonicalIDs: [String: String] = [:]
    private var nextNumber = 1

    public init() {}

    /// Numbers are shared across prefixes, so `remote-1` and `room-2` never both
    /// render as "Speaker 1".
    public mutating func canonicalID(for modelID: String, prefix: String = remotePrefix) -> String {
        let key = "\(prefix)\u{1F}\(modelID)"
        if let existing = canonicalIDs[key] { return existing }
        let canonical = "\(prefix)-\(nextNumber)"
        nextNumber += 1
        canonicalIDs[key] = canonical
        return canonical
    }

    public mutating func canonicalize(_ ranges: [DiarizationRange], prefix: String = remotePrefix) -> [DiarizationRange] {
        ranges
            .sorted { lhs, rhs in
                if lhs.startOffset == rhs.startOffset { return lhs.speakerID < rhs.speakerID }
                return lhs.startOffset < rhs.startOffset
            }
            .map { range in
                DiarizationRange(
                    speakerID: canonicalID(for: range.speakerID, prefix: prefix),
                    startOffset: range.startOffset,
                    endOffset: range.endOffset,
                    qualityScore: range.qualityScore
                )
            }
    }

    /// Canonicalizes every diarized track with one numbering, in order of first
    /// appearance across the whole session. Each track's model IDs stay
    /// distinct even when both engines returned the same raw label. With
    /// `soleMicrophoneSpeakerIsMe`, a microphone that carried exactly one voice
    /// is `me` and takes no number.
    public static func canonicalizeTracks(
        _ tracks: [AudioSource: [DiarizationRange]],
        microphonePrefix: String = remotePrefix,
        soleMicrophoneSpeakerIsMe: Bool = false
    ) -> [AudioSource: [DiarizationRange]] {
        let microphoneIsMe = soleMicrophoneSpeakerIsMe
            && Set((tracks[.me] ?? []).map(\.speakerID)).count == 1
        let ordered = tracks
            .flatMap { source, ranges in ranges.map { (source: source, range: $0) } }
            .sorted { lhs, rhs in
                if lhs.range.startOffset != rhs.range.startOffset { return lhs.range.startOffset < rhs.range.startOffset }
                if lhs.source != rhs.source { return lhs.source.rawValue < rhs.source.rawValue }
                return lhs.range.speakerID < rhs.range.speakerID
            }
        var registry = SpeakerIDRegistry()
        var result = tracks.mapValues { _ in [DiarizationRange]() }
        for (source, range) in ordered {
            var canonical = range
            if source == .me, microphoneIsMe {
                canonical.speakerID = meSpeakerID
            } else {
                canonical.speakerID = registry.canonicalID(
                    for: range.speakerID,
                    prefix: source == .me ? microphonePrefix : remotePrefix
                )
            }
            result[source, default: []].append(canonical)
        }
        return result
    }
}

/// One track's whole-call speaker analysis, as handed to `SessionSpeakerAttribution`.
public struct TrackDiarization: Sendable, Equatable {
    public var ranges: [DiarizationRange]
    public var isAuthoritative: Bool

    public init(ranges: [DiarizationRange], isAuthoritative: Bool) {
        self.ranges = ranges
        self.isAuthoritative = isAuthoritative
    }
}

/// Turns per-track diarization into labeled transcript segments for a session.
/// Automatic sessions diarize both tracks; microphone speakers that turn out to
/// be remote participants heard through the speakers are dropped before
/// numbering, and a microphone that carried one voice is labeled `Me`.
public enum SessionSpeakerAttribution {
    public struct Outcome: Sendable, Equatable {
        public var segments: [TranscriptSegment]
        /// Canonical ranges of every diarized track, echo speakers excluded.
        public var ranges: [DiarizationRange]
        public var echoSpeakerCount: Int
    }

    /// Transcribed speech an automatic session's track needs before it is
    /// diarized. One stray segment (a notification sound, a Whisper
    /// hallucination on a silent track) is not a conversation to separate.
    public static let minimumDiarizedSpeechSeconds: TimeInterval = 3

    /// The tracks to diarize, system audio first. Legacy topologies always
    /// analyse their one track. An automatic session analyses a track only when
    /// it carried enough transcribed speech (after echo removal), so a silent
    /// system track in a room meeting, or a microphone that only heard the
    /// speakers, costs nothing and warns about nothing.
    public static func diarizedSources(
        for topology: CaptureTopology,
        segments: [TranscriptSegment]
    ) -> [AudioSource] {
        [AudioSource.others, .me].filter { source in
            guard topology.diarizes(source) else { return false }
            guard topology == .automatic else { return true }
            let speech = segments
                .filter { $0.source == source }
                .reduce(0.0) { $0 + max(0, $1.endOffset - $1.startOffset) }
            return speech >= minimumDiarizedSpeechSeconds
        }
    }

    /// - Parameters:
    ///   - segments: transcript segments, already passed through `RemoteEchoFilter`
    ///     when `echo` is supplied.
    ///   - tracks: the diarization of each track that was analysed. A track that
    ///     was not analysed passes through unlabeled.
    public static func attribute(
        _ segments: [TranscriptSegment],
        tracks: [AudioSource: TrackDiarization],
        topology: CaptureTopology,
        echo: RemoteEchoFilter.Result? = nil
    ) -> Outcome {
        var segments = segments
        var rangesBySource = tracks.mapValues(\.ranges)
        var echoSpeakerCount = 0
        var foreignSpeech: [AudioSource: SpeakerAttributor.ForeignSpeech] = [:]
        if let echo, let offset = echo.trackOffset, let microphoneRanges = rangesBySource[.me] {
            // The microphone picked up the speakers, so an uncovered
            // microphone word near a local voice may be a remote reply.
            var microphoneForeignSpeech = SpeakerAttributor.ForeignSpeech(
                spans: RemoteEchoFilter.systemSpeech(in: segments, trackOffset: offset)
            )
            let echoIDs = RemoteEchoFilter.echoSpeakerIDs(in: microphoneRanges, echoIntervals: echo.echoIntervals)
            if !echoIDs.isEmpty {
                let echoRanges = microphoneRanges.filter { echoIDs.contains($0.speakerID) }
                let keptRanges = microphoneRanges.filter { !echoIDs.contains($0.speakerID) }
                segments = RemoteEchoFilter.removingEchoSpeakerSpeech(
                    from: segments,
                    echoRanges: echoRanges,
                    keptRanges: keptRanges,
                    trackOffset: offset
                )
                rangesBySource[.me] = keptRanges
                echoSpeakerCount = echoIDs.count
                microphoneForeignSpeech.ranges = echoRanges
            }
            foreignSpeech[.me] = microphoneForeignSpeech
        }
        let canonical = SpeakerIDRegistry.canonicalizeTracks(
            rangesBySource,
            microphonePrefix: topology == .automatic ? SpeakerIDRegistry.roomPrefix : SpeakerIDRegistry.remotePrefix,
            soleMicrophoneSpeakerIsMe: topology == .automatic
        )
        let tentativeSources = Set(tracks.compactMap { source, track in track.isAuthoritative ? nil : source })
        var aligned = SpeakerAttributor.align(
            segments,
            tracks: canonical,
            tentativeSources: tentativeSources,
            foreignSpeech: foreignSpeech
        )
        if !tentativeSources.isEmpty {
            aligned = SpeakerAttributor.markAssignmentsLowConfidence(aligned, sources: tentativeSources)
        }
        let ranges = canonical.values.flatMap { $0 }.sorted { lhs, rhs in
            if lhs.startOffset == rhs.startOffset { return lhs.speakerID < rhs.speakerID }
            return lhs.startOffset < rhs.startOffset
        }
        return Outcome(segments: aligned, ranges: ranges, echoSpeakerCount: echoSpeakerCount)
    }
}

public enum SpeakerAttributor {
    public static let leadThreshold = 0.20
    public static let qualityThreshold: Float = 0.60
    /// The share of a microphone word its speaker must cover to be labeled
    /// without doubt. System audio has no floor: its uncovered time is the
    /// silence Whisper's word edges spill into, while a gap on a room
    /// microphone can be the diarizer's real doubt.
    public static let microphoneCoverageFloor = 0.10
    public static let bridgeGap: TimeInterval = 1
    /// The longest run of uncovered words at the start or end of a Whisper
    /// segment that takes the speaker of the words beside it. Whisper often
    /// opens a segment a word before the diarizer's range, or closes it a word
    /// after; a longer uncovered run stays unknown.
    public static let edgeRunSpan: TimeInterval = 1
    /// The widest gap between such an edge run and the words it joins.
    public static let edgeRunGap: TimeInterval = 1
    /// The longest Whisper segment that no range touches which may still take
    /// the speaker of the nearest range, as a one-word aside does. The
    /// diarizer found no speech under a longer one (a speaker it missed,
    /// crosstalk, a hallucination over silence), so that stays unknown.
    public static let nearestRangeSpan: TimeInterval = 1
    /// How far a Whisper segment that no range touches may lie from the nearest
    /// range on its track and still take that range's speaker.
    public static let nearestRangeReach: TimeInterval = 1
    /// How much farther every other speaker's nearest range must be before an
    /// uncovered edge run or segment takes the nearest one's speaker; closer
    /// than this, it stays unknown.
    public static let nearestRangeMargin: TimeInterval = 0.3

    /// Speech on a track from voices that none of the track's own ranges
    /// name. On a call where the microphone picked up the speakers, this is
    /// the dropped echo speaker's ranges and the spans where the system track
    /// carried speech, on the microphone's timeline. The edge-run and
    /// nearest-range rules count `ranges` as another speaker's and leave a
    /// word whose midpoint falls in `spans` unknown, so a remote reply the
    /// microphone heard does not join a local voice's line.
    public struct ForeignSpeech: Sendable, Equatable {
        public var ranges: [DiarizationRange]
        public var spans: [ClosedRange<TimeInterval>]

        public init(ranges: [DiarizationRange] = [], spans: [ClosedRange<TimeInterval>] = []) {
            self.ranges = ranges
            self.spans = spans
        }

        func isHeard(during words: some Sequence<TranscriptWord>) -> Bool {
            words.contains { word in
                let midpoint = (word.startOffset + word.endOffset) / 2
                return spans.contains { $0.contains(midpoint) }
            }
        }
    }

    /// Attributes speakers to the segments captured on `diarizedSource`; every
    /// other segment passes through untouched. Remote calls diarize the system
    /// track (`.others`); in-person meetings diarize the microphone (`.me`).
    public static func align(
        _ segments: [TranscriptSegment],
        to ranges: [DiarizationRange],
        tentative: Bool,
        diarizedSource: AudioSource = .others
    ) -> [TranscriptSegment] {
        align(segments, tracks: [diarizedSource: ranges], tentativeSources: tentative ? [diarizedSource] : [])
    }

    /// Attributes each segment to the ranges diarized on its own track. A
    /// source absent from `tracks` passes through untouched.
    public static func align(
        _ segments: [TranscriptSegment],
        tracks: [AudioSource: [DiarizationRange]],
        tentativeSources: Set<AudioSource> = [],
        foreignSpeech: [AudioSource: ForeignSpeech] = [:]
    ) -> [TranscriptSegment] {
        let diarizedSources = Set(tracks.keys)
        var aligned = segments.flatMap { segment in
            guard let ranges = tracks[segment.source] else { return [segment] }
            return alignSegment(
                segment,
                to: ranges,
                tentative: tentativeSources.contains(segment.source),
                foreignSpeech: foreignSpeech[segment.source] ?? ForeignSpeech()
            )
        }
        .sorted { lhs, rhs in
            if lhs.startOffset == rhs.startOffset { return lhs.source.rawValue < rhs.source.rawValue }
            return lhs.startOffset < rhs.startOffset
        }
        bridgeUncoveredSegments(&aligned, tentativeSources: tentativeSources, diarizedSources: diarizedSources)
        return coalesceAdjacentAssignments(aligned, diarizedSources: diarizedSources)
    }

    public static func markAssignmentsLowConfidence(
        _ segments: [TranscriptSegment],
        sources: Set<AudioSource>? = nil
    ) -> [TranscriptSegment] {
        segments.map { segment in
            guard sources?.contains(segment.source) ?? true,
                  var assignment = segment.speakerAssignment else { return segment }
            var updated = segment
            assignment.confidence = .low
            updated.speakerAssignment = assignment
            return updated
        }
    }

    private struct AttributedWord {
        var word: TranscriptWord
        var assignment: SpeakerAssignment
    }

    private struct SpeakerEvidence {
        var overlap: TimeInterval = 0
        var weightedQuality: Double = 0
    }

    private static func alignSegment(
        _ segment: TranscriptSegment,
        to ranges: [DiarizationRange],
        tentative: Bool,
        foreignSpeech: ForeignSpeech
    ) -> [TranscriptSegment] {
        let hasWordTimings = !segment.words.isEmpty
        let sourceWords = hasWordTimings
            ? segment.words
            : [TranscriptWord(
                text: segment.text,
                startOffset: segment.startOffset,
                endOffset: segment.endOffset,
                probability: 0
            )]
        let minimumCoverage = switch segment.source {
        case .me: microphoneCoverageFloor
        case .others: 0.0
        }
        var attributed = sourceWords.map { word in
            AttributedWord(
                word: word,
                assignment: assignment(
                    for: word,
                    ranges: ranges,
                    tentative: tentative,
                    unknownWhenUncovered: !ranges.isEmpty,
                    minimumCoverage: minimumCoverage
                )
            )
        }
        bridgeUncoveredWords(&attributed, tentative: tentative)
        absorbUncoveredEdgeRuns(&attributed, ranges: ranges, foreignSpeech: foreignSpeech, tentative: tentative)
        if attributed.allSatisfy({ $0.assignment.speakerID == nil }),
           let speakerID = nearestSpeaker(to: sourceWords, in: ranges, foreignSpeech: foreignSpeech) {
            for index in attributed.indices {
                attributed[index].assignment = SpeakerAssignment(
                    speakerID: speakerID,
                    confidence: .low,
                    isTentative: tentative
                )
            }
        }

        var groups: [[AttributedWord]] = []
        for word in attributed {
            if let last = groups.indices.last,
               groups[last].last?.assignment.speakerID == word.assignment.speakerID,
               groups[last].last?.assignment.isUnknown == word.assignment.isUnknown {
                groups[last].append(word)
            } else {
                groups.append([word])
            }
        }

        return groups.enumerated().compactMap { index, group in
            guard let first = group.first, let last = group.last else { return nil }
            let text = TranscriptSanitizer.clean(group.map(\.word.text).joined())
            guard !text.isEmpty else { return nil }
            return TranscriptSegment(
                id: index == 0 ? segment.id : UUID(),
                source: segment.source,
                startOffset: first.word.startOffset,
                endOffset: last.word.endOffset,
                text: text,
                isFinal: segment.isFinal,
                confidence: segment.confidence,
                diagnostics: segment.diagnostics,
                words: hasWordTimings ? group.map(\.word) : [],
                speakerAssignment: mergedAssignment(for: group)
            )
        }
    }

    private static func mergedAssignment(for words: [AttributedWord]) -> SpeakerAssignment {
        let first = words[0].assignment
        return SpeakerAssignment(
            speakerID: first.speakerID,
            confidence: words.contains { $0.assignment.confidence == .low } ? .low : .high,
            isOverlapping: words.contains { $0.assignment.isOverlapping },
            isTentative: words.contains { $0.assignment.isTentative },
            isUnknown: words.contains { $0.assignment.isUnknown }
        )
    }

    private static func bridgeUncoveredSegments(
        _ segments: inout [TranscriptSegment],
        tentativeSources: Set<AudioSource>,
        diarizedSources: Set<AudioSource>
    ) {
        guard segments.count >= 3 else { return }
        for index in 1..<(segments.count - 1) {
            let source = segments[index].source
            guard diarizedSources.contains(source),
                  segments[index].speakerAssignment?.speakerID == nil,
                  segments[index - 1].source == source,
                  segments[index + 1].source == source,
                  let speakerID = segments[index - 1].speakerAssignment?.speakerID,
                  segments[index + 1].speakerAssignment?.speakerID == speakerID,
                  segments[index].endOffset - segments[index].startOffset <= bridgeGap,
                  segments[index].startOffset - segments[index - 1].endOffset <= bridgeGap,
                  segments[index + 1].startOffset - segments[index].endOffset <= bridgeGap else { continue }
            segments[index].speakerAssignment = SpeakerAssignment(
                speakerID: speakerID,
                confidence: .low,
                isTentative: tentativeSources.contains(source)
            )
        }
    }

    private static func coalesceAdjacentAssignments(
        _ segments: [TranscriptSegment],
        diarizedSources: Set<AudioSource>
    ) -> [TranscriptSegment] {
        var coalesced: [TranscriptSegment] = []
        for segment in segments {
            guard var previous = coalesced.last,
                  diarizedSources.contains(segment.source),
                  previous.source == segment.source,
                  let previousAssignment = previous.speakerAssignment,
                  let assignment = segment.speakerAssignment,
                  previousAssignment.speakerID == assignment.speakerID,
                  previousAssignment.isUnknown == assignment.isUnknown,
                  segment.startOffset - previous.endOffset <= bridgeGap else {
                coalesced.append(segment)
                continue
            }
            previous.endOffset = max(previous.endOffset, segment.endOffset)
            previous.text = TranscriptSanitizer.clean("\(previous.text) \(segment.text)")
            previous.isFinal = previous.isFinal && segment.isFinal
            previous.confidence = previous.confidence == .low || segment.confidence == .low ? .low : .high
            previous.words.append(contentsOf: segment.words)
            previous.speakerAssignment = SpeakerAssignment(
                speakerID: assignment.speakerID,
                confidence: previousAssignment.confidence == .low || assignment.confidence == .low ? .low : .high,
                isOverlapping: previousAssignment.isOverlapping || assignment.isOverlapping,
                isTentative: previousAssignment.isTentative || assignment.isTentative,
                isUnknown: previousAssignment.isUnknown || assignment.isUnknown
            )
            coalesced[coalesced.count - 1] = previous
        }
        return coalesced
    }

    /// The speaker who covers most of `word`. Uncovered time alone is not
    /// doubt, because Whisper's word edges spill into the silence around a
    /// turn: the word is low confidence only when another speaker competes for
    /// it (a lead under `leadThreshold`, ties included), the diarizer's quality
    /// is poor, or its speaker covers less than `minimumCoverage` of it.
    private static func assignment(
        for word: TranscriptWord,
        ranges: [DiarizationRange],
        tentative: Bool,
        unknownWhenUncovered: Bool,
        minimumCoverage: Double
    ) -> SpeakerAssignment {
        let duration = max(0.01, word.endOffset - word.startOffset)
        var evidence: [String: SpeakerEvidence] = [:]
        for range in ranges {
            let overlap = max(0, min(word.endOffset, range.endOffset) - max(word.startOffset, range.startOffset))
            guard overlap > 0 else { continue }
            evidence[range.speakerID, default: SpeakerEvidence()].overlap += overlap
            evidence[range.speakerID, default: SpeakerEvidence()].weightedQuality += overlap * Double(range.qualityScore)
        }
        let ranked = evidence.sorted { lhs, rhs in
            if lhs.value.overlap == rhs.value.overlap { return lhs.key < rhs.key }
            return lhs.value.overlap > rhs.value.overlap
        }
        guard let best = ranked.first else {
            return SpeakerAssignment(
                speakerID: nil,
                confidence: .low,
                isTentative: tentative,
                isUnknown: unknownWhenUncovered
            )
        }

        let runnerUp = ranked.dropFirst().first?.value.overlap ?? 0
        let coverage = best.value.overlap / duration
        let lead = (best.value.overlap - runnerUp) / duration
        let quality = best.value.overlap > 0
            ? Float(best.value.weightedQuality / best.value.overlap)
            : 0
        let isContested = ranked.count > 1 && lead < leadThreshold
        let confidence: SpeakerAssignmentConfidence =
            isContested || quality < qualityThreshold || coverage < minimumCoverage
            ? .low
            : .high
        return SpeakerAssignment(
            speakerID: best.key,
            confidence: confidence,
            isOverlapping: ranked.count > 1,
            isTentative: tentative
        )
    }

    /// Gives a short uncovered word the speaker of the words on both sides.
    /// Inside one Whisper segment, between two words of the same speaker, the
    /// diarizer merely left the word uncovered, so it is high confidence;
    /// `bridgeUncoveredSegments`, which crosses segment boundaries, stays low.
    private static func bridgeUncoveredWords(_ words: inout [AttributedWord], tentative: Bool) {
        guard words.count >= 3 else { return }
        for index in 1..<(words.count - 1) where words[index].assignment.speakerID == nil {
            let previous = words[index - 1]
            let next = words[index + 1]
            guard let speakerID = previous.assignment.speakerID,
                  next.assignment.speakerID == speakerID,
                  words[index].word.endOffset - words[index].word.startOffset <= bridgeGap,
                  words[index].word.startOffset - previous.word.endOffset <= bridgeGap,
                  next.word.startOffset - words[index].word.endOffset <= bridgeGap else { continue }
            words[index].assignment = SpeakerAssignment(
                speakerID: speakerID,
                confidence: .high,
                isTentative: tentative
            )
        }
    }

    /// Gives a short uncovered run at the start or end of a Whisper segment the
    /// speaker of the words beside it, when that speaker's range is also the
    /// clearly nearest to the run: every other speaker's nearest range, and
    /// every range of `foreignSpeech`, must be at least `nearestRangeMargin`
    /// farther. A backchannel that Whisper appends to another speaker's segment
    /// lies next to its own speaker's range, so it stays unknown instead of
    /// joining the wrong line, and so does a run heard during `foreignSpeech`.
    /// No range covers the absorbed words, so they stay low confidence. An
    /// uncovered run between two speakers is not at an edge and stays unknown.
    private static func absorbUncoveredEdgeRuns(
        _ words: inout [AttributedWord],
        ranges: [DiarizationRange],
        foreignSpeech: ForeignSpeech,
        tentative: Bool
    ) {
        guard let firstCovered = words.firstIndex(where: { $0.assignment.speakerID != nil }),
              let lastCovered = words.lastIndex(where: { $0.assignment.speakerID != nil }) else { return }
        func absorb(_ run: Range<Int>, into neighbor: Int) {
            guard let first = run.first, let last = run.last,
                  let speakerID = words[neighbor].assignment.speakerID else { return }
            let start = words[first].word.startOffset
            let end = words[last].word.endOffset
            let gap = neighbor > last
                ? words[neighbor].word.startOffset - end
                : start - words[neighbor].word.endOffset
            guard end - start <= edgeRunSpan,
                  gap <= edgeRunGap,
                  !foreignSpeech.isHeard(during: words[run].map(\.word)),
                  clearlyNearestRange(from: start, to: end, in: ranges, rivals: foreignSpeech.ranges)?.speakerID
                    == speakerID else { return }
            for index in run {
                words[index].assignment = SpeakerAssignment(
                    speakerID: speakerID,
                    confidence: .low,
                    isTentative: tentative
                )
            }
        }
        absorb(0..<firstCovered, into: firstCovered)
        absorb((lastCovered + 1)..<words.count, into: lastCovered)
    }

    /// The speaker of the range nearest a Whisper segment that no range
    /// touches, when the segment spans at most `nearestRangeSpan`, that range
    /// lies within `nearestRangeReach` of it, every other speaker's nearest
    /// range and every range of `foreignSpeech` is at least
    /// `nearestRangeMargin` farther, and no word was heard during
    /// `foreignSpeech`.
    private static func nearestSpeaker(
        to words: [TranscriptWord],
        in ranges: [DiarizationRange],
        foreignSpeech: ForeignSpeech
    ) -> String? {
        guard let start = words.map(\.startOffset).min(),
              let end = words.map(\.endOffset).max(),
              end - start <= nearestRangeSpan,
              !foreignSpeech.isHeard(during: words),
              let nearest = clearlyNearestRange(from: start, to: end, in: ranges, rivals: foreignSpeech.ranges),
              nearest.distance <= nearestRangeReach else { return nil }
        return nearest.speakerID
    }

    /// The speaker whose range lies nearest `start...end`, and how far it is,
    /// when every other speaker's nearest range is at least
    /// `nearestRangeMargin` farther. Two speakers about as near give nil.
    /// `rivals` count as another speaker's ranges but are never the answer,
    /// so a rival that is nearest, or within the margin, also gives nil.
    private static func clearlyNearestRange(
        from start: TimeInterval,
        to end: TimeInterval,
        in ranges: [DiarizationRange],
        rivals: [DiarizationRange]
    ) -> (speakerID: String, distance: TimeInterval)? {
        func distance(to range: DiarizationRange) -> TimeInterval {
            max(0, range.startOffset - end, start - range.endOffset)
        }
        var distances: [String: TimeInterval] = [:]
        for range in ranges {
            distances[range.speakerID] = min(distances[range.speakerID] ?? .infinity, distance(to: range))
        }
        let ranked = distances.sorted { lhs, rhs in
            lhs.value == rhs.value ? lhs.key < rhs.key : lhs.value < rhs.value
        }
        guard let nearest = ranked.first else { return nil }
        let runnerUp = min(
            ranked.dropFirst().first?.value ?? .infinity,
            rivals.map(distance(to:)).min() ?? .infinity
        )
        guard runnerUp - nearest.value >= nearestRangeMargin else { return nil }
        return (nearest.key, nearest.value)
    }
}

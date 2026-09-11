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
    public var timings: DiarizationTimingReport?

    public init(
        isAuthoritative: Bool,
        warning: String?,
        ranges: [DiarizationRange],
        timings: DiarizationTimingReport? = nil
    ) {
        self.isAuthoritative = isAuthoritative
        self.warning = warning
        self.ranges = ranges
        self.speakers = Self.summarize(ranges)
        self.timings = timings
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
    private var canonicalIDs: [String: String] = [:]

    public init() {}

    public mutating func canonicalID(for modelID: String) -> String {
        if let existing = canonicalIDs[modelID] { return existing }
        let canonical = "remote-\(canonicalIDs.count + 1)"
        canonicalIDs[modelID] = canonical
        return canonical
    }

    public mutating func canonicalize(_ ranges: [DiarizationRange]) -> [DiarizationRange] {
        ranges
            .sorted { lhs, rhs in
                if lhs.startOffset == rhs.startOffset { return lhs.speakerID < rhs.speakerID }
                return lhs.startOffset < rhs.startOffset
            }
            .map { range in
                DiarizationRange(
                    speakerID: canonicalID(for: range.speakerID),
                    startOffset: range.startOffset,
                    endOffset: range.endOffset,
                    qualityScore: range.qualityScore
                )
            }
    }
}

public enum SpeakerAttributor {
    public static let dominantCoverageThreshold = 0.70
    public static let leadThreshold = 0.20
    public static let qualityThreshold: Float = 0.60
    public static let bridgeGap: TimeInterval = 1

    /// Attributes speakers to the segments captured on `diarizedSource`; every
    /// other segment passes through untouched. Remote calls diarize the system
    /// track (`.others`); in-person meetings diarize the microphone (`.me`).
    public static func align(
        _ segments: [TranscriptSegment],
        to ranges: [DiarizationRange],
        tentative: Bool,
        diarizedSource: AudioSource = .others
    ) -> [TranscriptSegment] {
        var aligned = segments.flatMap { segment in
            guard segment.source == diarizedSource else { return [segment] }
            return alignSegment(segment, to: ranges, tentative: tentative)
        }
        .sorted { lhs, rhs in
            if lhs.startOffset == rhs.startOffset { return lhs.source.rawValue < rhs.source.rawValue }
            return lhs.startOffset < rhs.startOffset
        }
        bridgeUncoveredSegments(&aligned, tentative: tentative, diarizedSource: diarizedSource)
        return coalesceAdjacentAssignments(aligned, diarizedSource: diarizedSource)
    }

    public static func markAssignmentsLowConfidence(_ segments: [TranscriptSegment]) -> [TranscriptSegment] {
        segments.map { segment in
            guard var assignment = segment.speakerAssignment else { return segment }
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
        tentative: Bool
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
        var attributed = sourceWords.map { word in
            AttributedWord(
                word: word,
                assignment: assignment(
                    for: word,
                    ranges: ranges,
                    tentative: tentative,
                    unknownWhenUncovered: !ranges.isEmpty
                )
            )
        }
        bridgeUncoveredWords(&attributed, tentative: tentative)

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
        tentative: Bool,
        diarizedSource: AudioSource
    ) {
        guard segments.count >= 3 else { return }
        for index in 1..<(segments.count - 1) {
            guard segments[index].source == diarizedSource,
                  segments[index].speakerAssignment?.speakerID == nil,
                  segments[index - 1].source == diarizedSource,
                  segments[index + 1].source == diarizedSource,
                  let speakerID = segments[index - 1].speakerAssignment?.speakerID,
                  segments[index + 1].speakerAssignment?.speakerID == speakerID,
                  segments[index].endOffset - segments[index].startOffset <= bridgeGap,
                  segments[index].startOffset - segments[index - 1].endOffset <= bridgeGap,
                  segments[index + 1].startOffset - segments[index].endOffset <= bridgeGap else { continue }
            segments[index].speakerAssignment = SpeakerAssignment(
                speakerID: speakerID,
                confidence: .low,
                isTentative: tentative
            )
        }
    }

    private static func coalesceAdjacentAssignments(
        _ segments: [TranscriptSegment],
        diarizedSource: AudioSource
    ) -> [TranscriptSegment] {
        var coalesced: [TranscriptSegment] = []
        for segment in segments {
            guard var previous = coalesced.last,
                  previous.source == diarizedSource,
                  segment.source == diarizedSource,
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

    private static func assignment(
        for word: TranscriptWord,
        ranges: [DiarizationRange],
        tentative: Bool,
        unknownWhenUncovered: Bool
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
        let confidence: SpeakerAssignmentConfidence =
            coverage >= dominantCoverageThreshold && lead >= leadThreshold && quality >= qualityThreshold
            ? .high
            : .low
        return SpeakerAssignment(
            speakerID: best.key,
            confidence: confidence,
            isOverlapping: ranked.count > 1,
            isTentative: tentative
        )
    }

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
                confidence: .low,
                isTentative: tentative
            )
        }
    }
}

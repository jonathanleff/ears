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

    public static func align(
        _ segments: [TranscriptSegment],
        to ranges: [DiarizationRange],
        tentative: Bool
    ) -> [TranscriptSegment] {
        segments.flatMap { segment in
            guard segment.source == .others else { return [segment] }
            return alignRemoteSegment(segment, to: ranges, tentative: tentative)
        }
        .sorted { lhs, rhs in
            if lhs.startOffset == rhs.startOffset { return lhs.source.rawValue < rhs.source.rawValue }
            return lhs.startOffset < rhs.startOffset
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

    private static func alignRemoteSegment(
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
            AttributedWord(word: word, assignment: assignment(for: word, ranges: ranges, tentative: tentative))
        }
        bridgeUncoveredWords(&attributed, tentative: tentative)

        var groups: [[AttributedWord]] = []
        for word in attributed {
            if let last = groups.indices.last, groups[last].last?.assignment == word.assignment {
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
                speakerAssignment: first.assignment
            )
        }
    }

    private static func assignment(
        for word: TranscriptWord,
        ranges: [DiarizationRange],
        tentative: Bool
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
            return SpeakerAssignment(speakerID: nil, confidence: .low, isTentative: tentative)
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

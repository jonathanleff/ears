import Foundation

public struct SegmentStabilizer: Sendable {
    private var previous: [AudioSource: [TranscriptSegment]] = [:]
    private var committed: [TranscriptSegment] = []
    private let overlap: TimeInterval

    private let textMatchThreshold: Double = 0.72
    private let overlapMatchThreshold: Double = 0.40

    private struct MatchProfile {
        let candidate: TranscriptSegment
        let textSimilarity: Double
        let temporalOverlapRatio: Double
        let textMatchThreshold: Double
        let overlapMatchThreshold: Double

        var isStrongMatch: Bool {
            textSimilarity >= textMatchThreshold && temporalOverlapRatio >= overlapMatchThreshold
        }

        var similarityScore: Double {
            (textSimilarity + temporalOverlapRatio) / 2
        }
    }

    public init(overlap: TimeInterval = 2) {
        self.overlap = overlap
    }

    public mutating func update(
        source: AudioSource,
        candidates: [TranscriptSegment],
        latestAudioTime: TimeInterval,
        forceFinal: Bool = false
    ) -> [TranscriptSegment] {
        let old = previous[source] ?? []
        let cutoff = latestAudioTime - overlap
        var nextUnstable: [TranscriptSegment] = []
        var consumedCandidateIDs: Set<UUID> = []

        if forceFinal {
            for var pending in old where pending.confidence == .high {
                pending.isFinal = true
                appendIfUnique(pending)
            }
        } else {
            for pending in old {
                if let match = strongestMatch(for: pending, among: candidates), match.isStrongMatch {
                    consumedCandidateIDs.insert(match.candidate.id)
                    continue
                }

                if pending.confidence == .high && pending.endOffset <= cutoff {
                    var finalPending = pending
                    finalPending.isFinal = true
                    appendIfUnique(finalPending)
                    continue
                }

                if pending.endOffset > cutoff {
                    nextUnstable.append(pending)
                }
            }
        }

        for var candidate in candidates.sorted(by: { $0.startOffset < $1.startOffset }) where !candidate.text.isEmpty {
            let strongMatchToPending = consumedCandidateIDs.contains(candidate.id) || strongestMatch(for: candidate, among: old)?.isStrongMatch == true
            candidate.isFinal = forceFinal || strongMatchToPending
            if candidate.confidence == .high {
                candidate.isFinal = candidate.isFinal || candidate.endOffset <= cutoff
            }

            if !candidate.isFinal {
                nextUnstable.append(candidate)
            } else {
                appendIfUnique(candidate)
            }
        }

        previous[source] = forceFinal ? [] : nextUnstable
        return visibleSegments
    }

    public var visibleSegments: [TranscriptSegment] {
        let unstable = previous.values.flatMap { $0 }
        return (committed + unstable).sorted {
            if $0.startOffset == $1.startOffset { return $0.source.rawValue < $1.source.rawValue }
            return $0.startOffset < $1.startOffset
        }
    }

    public var finalSegments: [TranscriptSegment] {
        committed.sorted {
            if $0.startOffset == $1.startOffset { return $0.source.rawValue < $1.source.rawValue }
            return $0.startOffset < $1.startOffset
        }
    }

    public mutating func removeDiagnostics() {
        committed = committed.map { segment in
            var cleaned = segment
            cleaned.diagnostics = nil
            return cleaned
        }
        previous = previous.mapValues { segments in
            segments.map { segment in
                var cleaned = segment
                cleaned.diagnostics = nil
                return cleaned
            }
        }
    }

    private let containmentThreshold: Double = 0.7
    private let containmentOverlapThreshold: Double = 0.6

    private mutating func appendIfUnique(_ candidate: TranscriptSegment) {
        let candidateTokens = normalizedTokens(candidate.text)
        for index in committed.indices.reversed() {
            let existing = committed[index]
            guard existing.source == candidate.source else { continue }
            let existingTokens = normalizedTokens(existing.text)
            if existingTokens == candidateTokens, abs(existing.startOffset - candidate.startOffset) < 1.5 {
                return
            }
            // Overlapping decode windows can re-hypothesize the tail of a
            // phrase that is already committed ("sample010 sample011 sample012 diamonds"
            // inside "...sample009 sample010 sample011 sample012 sample006"). The same audio span
            // cannot hold both, so keep the longer wording.
            guard temporalOverlapRatio(segment: candidate, other: existing) >= containmentOverlapThreshold else { continue }
            let coverage = tokenCoverage(candidateTokens, within: existingTokens)
            if candidateTokens.count <= existingTokens.count, coverage.lhs >= containmentThreshold {
                return
            }
            if candidateTokens.count > existingTokens.count, coverage.rhs >= containmentThreshold {
                committed.remove(at: index)
            }
        }
        committed.append(candidate)
    }

    private func strongestMatch(for segment: TranscriptSegment, among candidates: [TranscriptSegment]) -> MatchProfile? {
        candidates
            .filter { $0.source == segment.source }
            .compactMap { candidate in
                let temporal = temporalOverlapRatio(segment: segment, other: candidate)
                guard temporal >= 0.01 else { return nil }
                let textSimilarity = normalizedSimilarity(segment.text, candidate.text)
                let score = MatchProfile(
                    candidate: candidate,
                    textSimilarity: textSimilarity,
                    temporalOverlapRatio: temporal,
                    textMatchThreshold: textMatchThreshold,
                    overlapMatchThreshold: overlapMatchThreshold
                )
                return score
            }
            .max { lhs, rhs in lhs.similarityScore < rhs.similarityScore }
    }

    private func temporalOverlapRatio(segment: TranscriptSegment, other: TranscriptSegment) -> Double {
        let overlapStart = max(segment.startOffset, other.startOffset)
        let overlapEnd = min(segment.endOffset, other.endOffset)
        let overlap = max(0, overlapEnd - overlapStart)
        guard overlap > 0 else { return 0 }
        let segmentDuration = max(0.01, segment.endOffset - segment.startOffset)
        let otherDuration = max(0.01, other.endOffset - other.startOffset)
        return overlap / min(segmentDuration, otherDuration)
    }

    private func normalizedSimilarity(_ lhs: String, _ rhs: String) -> Double {
        let coverage = tokenCoverage(normalizedTokens(lhs), within: normalizedTokens(rhs))
        return (coverage.lhs + coverage.rhs) / 2
    }

    /// Fraction of each token list matched by the other, as a multiset.
    private func tokenCoverage(_ lhsTokens: [String], within rhsTokens: [String]) -> (lhs: Double, rhs: Double) {
        guard !lhsTokens.isEmpty, !rhsTokens.isEmpty else { return (0, 0) }

        var rhsCounts: [String: Int] = [:]
        for token in rhsTokens {
            rhsCounts[token, default: 0] += 1
        }

        var matchedTokens = 0
        for token in lhsTokens {
            guard let count = rhsCounts[token], count > 0 else { continue }
            rhsCounts[token] = count - 1
            matchedTokens += 1
        }

        return (
            Double(matchedTokens) / Double(lhsTokens.count),
            Double(matchedTokens) / Double(rhsTokens.count)
        )
    }

    private func normalizedTokens(_ text: String) -> [String] {
        let cleaned = text
            .lowercased()
            .unicodeScalars
            .map { scalar in
                CharacterSet.alphanumerics.contains(scalar) || scalar == "'" || scalar == "\u{2019}"
                    ? String(scalar)
                    : " "
            }
            .joined()

        return cleaned
            .split(whereSeparator: { $0.isWhitespace })
            .map(String.init)
    }
}

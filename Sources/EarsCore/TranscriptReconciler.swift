import Foundation

public struct TranscriptReconciler: Sendable {
    private let duplicateTextThreshold: Double = 0.60
    private let duplicateTemporalThreshold: Double = 0.32

    public init() {}

    public func reconcile(stabilized: [TranscriptSegment], authoritative: [TranscriptSegment]) -> [TranscriptSegment] {
        var merged: [TranscriptSegment] = []
        for source in AudioSource.allCases {
            merged.append(contentsOf: reconcileForSource(
                stabilized: stabilized.filter { $0.source == source },
                authoritative: authoritative.filter { $0.source == source }
            ))
        }
        return merged
            .sorted {
                if $0.startOffset == $1.startOffset { return $0.source.rawValue < $1.source.rawValue }
                return $0.startOffset < $1.startOffset
            }
    }

    private func reconcileForSource(
        stabilized: [TranscriptSegment],
        authoritative: [TranscriptSegment]
    ) -> [TranscriptSegment] {
        let orderedStabilized = stabilized.sorted { $0.startOffset < $1.startOffset }
        let orderedAuthoritative = authoritative.sorted { $0.startOffset < $1.startOffset }
        var usedAuth = Set<Int>()
        var merged: [TranscriptSegment] = []

        for stable in orderedStabilized {
            let bestMatch = bestMatch(for: stable, in: orderedAuthoritative, excluding: usedAuth)
            guard let match = bestMatch else {
                merged.append(stable)
                continue
            }

            let isStrong = match.profile.isStrong
            let suppressAuthoritative = match.profile.isDuplicate
            if isStrong {
                merged.append(match.segment)
            } else {
                merged.append(stable)
            }

            if suppressAuthoritative {
                usedAuth.insert(match.index)
            }
        }

        for (index, segment) in orderedAuthoritative.enumerated() where !usedAuth.contains(index) {
            merged.append(segment)
        }

        return merged.sorted {
            if $0.startOffset == $1.startOffset { return $0.source.rawValue < $1.source.rawValue }
            return $0.startOffset < $1.startOffset
        }
    }

    private func bestMatch(
        for stable: TranscriptSegment,
        in authoritative: [TranscriptSegment],
        excluding used: Set<Int>
    ) -> MatchedAuthoritative? {
        var best: MatchedAuthoritative?
        for index in authoritative.indices where !used.contains(index) {
            let authoritativeSegment = authoritative[index]
            let profile = matchProfile(stable, authoritativeSegment)
            guard profile.textScore >= duplicateTextThreshold,
                  profile.temporalScore >= duplicateTemporalThreshold else { continue }

            if let current = best {
                if profile.combinedScore > current.profile.combinedScore {
                    best = MatchedAuthoritative(index: index, segment: authoritativeSegment, profile: profile)
                }
            } else {
                best = MatchedAuthoritative(index: index, segment: authoritativeSegment, profile: profile)
            }
        }
        return best
    }

    private func matchProfile(_ stable: TranscriptSegment, _ authoritative: TranscriptSegment) -> MatchProfile {
        let temporal = temporalOverlapRatio(stable: stable, authoritative: authoritative)
        let text = normalizedSimilarity(stable.text, authoritative.text)
        return MatchProfile(textScore: text, temporalScore: temporal)
    }

    private func temporalOverlapRatio(stable: TranscriptSegment, authoritative: TranscriptSegment) -> Double {
        let overlapStart = max(stable.startOffset, authoritative.startOffset)
        let overlapEnd = min(stable.endOffset, authoritative.endOffset)
        let overlap = max(0, overlapEnd - overlapStart)
        if overlap <= 0 { return 0 }
        let stableDuration = max(0.01, stable.endOffset - stable.startOffset)
        let authoritativeDuration = max(0.01, authoritative.endOffset - authoritative.startOffset)
        return overlap / min(stableDuration, authoritativeDuration)
    }

    private func normalizedSimilarity(_ lhs: String, _ rhs: String) -> Double {
        let lhsTokens = normalizedTokens(lhs)
        let rhsTokens = normalizedTokens(rhs)
        guard !lhsTokens.isEmpty, !rhsTokens.isEmpty else { return 0 }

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

        let lhsCoverage = Double(matchedTokens) / Double(lhsTokens.count)
        let rhsCoverage = Double(matchedTokens) / Double(rhsTokens.count)
        return (lhsCoverage + rhsCoverage) / 2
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

    private struct MatchProfile {
        let textScore: Double
        let temporalScore: Double

        var combinedScore: Double {
            (textScore + temporalScore) / 2
        }

        var isStrong: Bool {
            textScore >= 0.82 && temporalScore >= 0.45
        }

        var isDuplicate: Bool {
            textScore >= 0.60 && temporalScore >= 0.32
        }
    }

    private struct MatchedAuthoritative {
        let index: Int
        let segment: TranscriptSegment
        let profile: MatchProfile
    }
}

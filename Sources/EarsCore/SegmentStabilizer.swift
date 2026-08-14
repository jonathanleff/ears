import Foundation

public struct SegmentStabilizer: Sendable {
    private var previous: [AudioSource: [TranscriptSegment]] = [:]
    private var committed: [TranscriptSegment] = []
    private let overlap: TimeInterval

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

        if forceFinal {
            for var pending in old where pending.confidence == .high {
                pending.isFinal = true
                appendIfUnique(pending)
            }
        } else if candidates.isEmpty {
            for var pending in old where pending.confidence == .high {
                if pending.endOffset <= cutoff {
                    pending.isFinal = true
                    appendIfUnique(pending)
                } else {
                    nextUnstable.append(pending)
                }
            }
        }

        for var candidate in candidates where !candidate.text.isEmpty {
            let unchanged = old.contains {
                normalized($0.text) == normalized(candidate.text)
                    && abs($0.startOffset - candidate.startOffset) < 0.75
            }
            if candidate.confidence == .low {
                candidate.isFinal = unchanged
            } else {
                candidate.isFinal = forceFinal || unchanged || candidate.endOffset <= cutoff
            }
            if candidate.isFinal {
                appendIfUnique(candidate)
            } else {
                nextUnstable.append(candidate)
            }
        }

        previous[source] = forceFinal ? [] : nextUnstable
        return visibleSegments
    }

    public var visibleSegments: [TranscriptSegment] {
        let unstable = previous.values.flatMap { $0 }
        return (committed + unstable).sorted { $0.startOffset < $1.startOffset }
    }

    public var finalSegments: [TranscriptSegment] {
        committed.sorted { $0.startOffset < $1.startOffset }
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

    private mutating func appendIfUnique(_ candidate: TranscriptSegment) {
        let duplicate = committed.contains {
            $0.source == candidate.source
                && normalized($0.text) == normalized(candidate.text)
                && abs($0.startOffset - candidate.startOffset) < 1.5
        }
        if !duplicate { committed.append(candidate) }
    }

    private func normalized(_ text: String) -> String {
        text.lowercased().split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
    }
}

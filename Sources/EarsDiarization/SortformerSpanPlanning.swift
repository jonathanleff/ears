import EarsCore
import Foundation

struct ExperimentalSortformerEmbeddingSpan: Sendable {
    var sourceSpeakerID: String
    var startOffset: TimeInterval
    var endOffset: TimeInterval
    var embedding: [Float]

    var duration: TimeInterval { endOffset - startOffset }
}

/// Turns Sortformer's per-slot speech ranges into the clean single-speaker windows that
/// feed WeSpeaker, and maps ranges back to their nearest window afterwards.
///
/// TSK-71: both directions used to scan every range per interval, which is quadratic in
/// the segment count of a long call. The sweep and the binary search below produce
/// exactly the same results in near-linear time.
enum SortformerSpanPlanner {
    /// Intervals of the boundary partition at least half a second long where exactly one
    /// Sortformer range is active at the midpoint.
    static func singleSpeakerSpans(from ranges: [DiarizationRange]) -> [DiarizationRange] {
        let boundaries = Set(ranges.flatMap { [$0.startOffset, $0.endOffset] }).sorted()
        let byStart = ranges.indices.sorted { ranges[$0].startOffset < ranges[$1].startOffset }
        var next = 0
        var active: [Int] = []
        var spans: [DiarizationRange] = []
        // Midpoints strictly increase, so a range admitted for one interval stays admitted
        // and a range retired for one interval stays retired.
        for (start, end) in zip(boundaries, boundaries.dropFirst()) {
            let midpoint = (start + end) / 2
            while next < byStart.count, ranges[byStart[next]].startOffset < midpoint {
                active.append(byStart[next])
                next += 1
            }
            active.removeAll { ranges[$0].endOffset <= midpoint }
            guard end - start >= 0.5, active.count == 1 else { continue }
            let source = ranges[active[0]]
            spans.append(DiarizationRange(
                speakerID: source.speakerID,
                startOffset: start,
                endOffset: end,
                qualityScore: source.qualityScore
            ))
        }
        return spans
    }

    /// Chops a span into windows of at most `maximum` seconds; a trailing remainder shorter
    /// than `minimum` extends the last window instead of becoming its own.
    static func embeddingWindows(
        for span: DiarizationRange,
        minimum: TimeInterval,
        maximum: TimeInterval
    ) -> [DiarizationRange] {
        guard span.endOffset - span.startOffset >= minimum else { return [] }
        var windows: [DiarizationRange] = []
        var start = span.startOffset
        while span.endOffset - start > maximum {
            windows.append(DiarizationRange(
                speakerID: span.speakerID,
                startOffset: start,
                endOffset: start + maximum,
                qualityScore: span.qualityScore
            ))
            start += maximum
        }
        if span.endOffset - start >= minimum {
            windows.append(DiarizationRange(
                speakerID: span.speakerID,
                startOffset: start,
                endOffset: span.endOffset,
                qualityScore: span.qualityScore
            ))
        } else if !windows.isEmpty {
            windows[windows.count - 1].endOffset = span.endOffset
        }
        return windows
    }

    static func embeddingDistance(
        _ span: ExperimentalSortformerEmbeddingSpan,
        from time: TimeInterval
    ) -> TimeInterval {
        if span.startOffset <= time, span.endOffset >= time { return 0 }
        return min(abs(time - span.startOffset), abs(time - span.endOffset))
    }
}

/// Which embedding windows get a vote in clustering.
///
/// WeSpeaker embeddings from windows under about two seconds are unreliable: on a real
/// in-person session an adult's 1–2 s replies sat at cosine distance 0.89 from each other
/// and pulled every window into one identity, even though Sortformer had separated the
/// speakers into different slots. Windows of at least `minimumVotingDuration` cluster on
/// their own embedding. Shorter windows inherit the identity of the nearest voting window
/// from the same Sortformer slot, and a slot with no voting window pools its short windows
/// into one duration-weighted item so a quiet participant still has a voice.
struct SortformerVotingPlan {
    struct Item: Equatable {
        var embedding: [Float]
        var duration: TimeInterval
    }

    var items: [Item]
    /// Item index for each window, in the original span order.
    var windowItems: [Int]

    static func make(
        spans: [ExperimentalSortformerEmbeddingSpan],
        minimumVotingDuration: TimeInterval
    ) -> SortformerVotingPlan {
        var items: [Item] = []
        var windowItems = [Int](repeating: -1, count: spans.count)
        var votersBySlot: [String: [Int]] = [:]
        for (index, span) in spans.enumerated() where span.duration >= minimumVotingDuration {
            windowItems[index] = items.count
            items.append(Item(embedding: span.embedding, duration: span.duration))
            votersBySlot[span.sourceSpeakerID, default: []].append(index)
        }

        var pooledBySlot: [String: Int] = [:]
        for (index, span) in spans.enumerated() where windowItems[index] < 0 {
            if let voters = votersBySlot[span.sourceSpeakerID] {
                let midpoint = (span.startOffset + span.endOffset) / 2
                let nearest = voters.min { lhs, rhs in
                    abs(spans[lhs].midpoint - midpoint) < abs(spans[rhs].midpoint - midpoint)
                }!
                windowItems[index] = windowItems[nearest]
            } else {
                let itemIndex: Int
                if let existing = pooledBySlot[span.sourceSpeakerID] {
                    itemIndex = existing
                } else {
                    itemIndex = items.count
                    items.append(Item(embedding: [Float](repeating: 0, count: span.embedding.count), duration: 0))
                    pooledBySlot[span.sourceSpeakerID] = itemIndex
                }
                // The clusterer normalizes on ingest, so a weighted sum is a weighted mean.
                let unit = ExperimentalSortformerClustering.normalized(span.embedding)
                let weight = Float(span.duration)
                for k in unit.indices where k < items[itemIndex].embedding.count {
                    items[itemIndex].embedding[k] += unit[k] * weight
                }
                items[itemIndex].duration += span.duration
                windowItems[index] = itemIndex
            }
        }
        return SortformerVotingPlan(items: items, windowItems: windowItems)
    }
}

private extension ExperimentalSortformerEmbeddingSpan {
    var midpoint: TimeInterval { (startOffset + endOffset) / 2 }
}

/// Looks up the embedding window closest to a range's midpoint, preferring windows cut
/// from the same Sortformer slot.
///
/// Requires `candidates` in ascending start order without overlap (touching endpoints are
/// fine), which is how `SortformerSpanPlanner` produces them. Under that ordering the
/// distance to windows before the midpoint falls monotonically and the distance to windows
/// after it rises monotonically, so the minimum sits at the last window starting at or
/// before the midpoint or one of its neighbours; the earlier neighbour only matters for the
/// exact-touch tie, where the linear scan preferred the earlier window.
struct EmbeddingSpanIndex {
    private let candidates: [ExperimentalSortformerEmbeddingSpan]
    private let bySpeaker: [String: [Int]]
    private let all: [Int]

    init(candidates: [ExperimentalSortformerEmbeddingSpan]) {
        self.candidates = candidates
        all = Array(candidates.indices)
        bySpeaker = Dictionary(grouping: candidates.indices) { candidates[$0].sourceSpeakerID }
    }

    func bestIndex(for range: DiarizationRange) -> Int? {
        let pool = bySpeaker[range.speakerID] ?? all
        guard !pool.isEmpty else { return nil }
        let midpoint = (range.startOffset + range.endOffset) / 2
        var low = 0
        var high = pool.count
        while low < high {
            let middle = (low + high) / 2
            if candidates[pool[middle]].startOffset <= midpoint {
                low = middle + 1
            } else {
                high = middle
            }
        }
        let anchor = low - 1
        var best: Int?
        var bestDistance: TimeInterval = 0
        for position in max(0, anchor - 1)...min(pool.count - 1, anchor + 1) {
            let distance = SortformerSpanPlanner.embeddingDistance(candidates[pool[position]], from: midpoint)
            if best == nil || distance < bestDistance {
                best = pool[position]
                bestDistance = distance
            }
        }
        return best
    }
}

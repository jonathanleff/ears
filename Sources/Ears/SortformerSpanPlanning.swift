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

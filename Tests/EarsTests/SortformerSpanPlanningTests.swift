import EarsCore
import Foundation
import Testing
@testable import Ears

// MARK: - Reference implementations (pre-TSK-71, verbatim; do not optimize)

private enum ReferenceSpanPlanner {
    static func singleSpeakerSpans(from ranges: [DiarizationRange]) -> [DiarizationRange] {
        let boundaries = Set(ranges.flatMap { [$0.startOffset, $0.endOffset] }).sorted()
        return zip(boundaries, boundaries.dropFirst()).compactMap { start, end in
            guard end - start >= 0.5 else { return nil }
            let midpoint = (start + end) / 2
            let active = ranges.filter { $0.startOffset < midpoint && $0.endOffset > midpoint }
            guard active.count == 1, let source = active.first else { return nil }
            return DiarizationRange(
                speakerID: source.speakerID,
                startOffset: start,
                endOffset: end,
                qualityScore: source.qualityScore
            )
        }
    }

    static func bestEmbeddingIndex(
        for range: DiarizationRange,
        candidates: [ExperimentalSortformerEmbeddingSpan]
    ) -> Int? {
        let sameSlot = candidates.indices.filter { candidates[$0].sourceSpeakerID == range.speakerID }
        let pool = sameSlot.isEmpty ? Array(candidates.indices) : sameSlot
        let midpoint = (range.startOffset + range.endOffset) / 2
        return pool.min { lhs, rhs in
            embeddingDistance(candidates[lhs], from: midpoint)
                < embeddingDistance(candidates[rhs], from: midpoint)
        }
    }

    static func embeddingDistance(
        _ span: ExperimentalSortformerEmbeddingSpan,
        from time: TimeInterval
    ) -> TimeInterval {
        if span.startOffset <= time, span.endOffset >= time { return 0 }
        return min(abs(time - span.startOffset), abs(time - span.endOffset))
    }
}

// MARK: - Generators

/// Sortformer-like output: four slots on an 0.08 s frame grid with random turns, gaps,
/// overlaps between slots, shared boundaries, and the occasional zero-length range.
func syntheticSortformerTimeline(rangeCount: Int, seed: UInt64) -> [DiarizationRange] {
    var random = SplitMix64(seed: seed)
    let frame = 0.08
    var cursors = [Int](repeating: 0, count: 4)
    var ranges: [DiarizationRange] = []
    for _ in 0..<rangeCount {
        let slot = Int(random.next() % 4)
        let gap = Int(random.next() % 40)
        let length = random.next() % 12 == 0 ? 0 : Int(random.next() % 250)
        let start = cursors[slot] + gap
        let end = start + length
        cursors[slot] = end
        ranges.append(DiarizationRange(
            speakerID: "sortformer-\(slot)",
            startOffset: Double(start) * frame,
            endOffset: Double(end) * frame,
            qualityScore: Float(random.nextDouble())
        ))
    }
    return ranges.sorted { lhs, rhs in
        if lhs.startOffset == rhs.startOffset { return lhs.speakerID < rhs.speakerID }
        return lhs.startOffset < rhs.startOffset
    }
}

private func candidates(for timeline: [DiarizationRange]) -> [ExperimentalSortformerEmbeddingSpan] {
    ExperimentalSortformerDiarizationBackend.planWindows(from: timeline).map { window in
        ExperimentalSortformerEmbeddingSpan(
            sourceSpeakerID: window.speakerID,
            startOffset: window.startOffset,
            endOffset: window.endOffset,
            embedding: []
        )
    }
}

// MARK: - Tests

// TSK-71: The sweep yields exactly the intervals the per-interval scan did.
@Test func singleSpeakerSpansMatchReferenceOnRandomTimelines() {
    for rangeCount in [50, 500] {
        for seed in UInt64(1)...3 {
            let timeline = syntheticSortformerTimeline(rangeCount: rangeCount, seed: seed)
            let expected = ReferenceSpanPlanner.singleSpeakerSpans(from: timeline)
            #expect(SortformerSpanPlanner.singleSpeakerSpans(from: timeline) == expected)
            #expect(!expected.isEmpty)
        }
    }
}

// TSK-71: Overlaps, sub-half-second slivers, and silent gaps produce no windows.
@Test func singleSpeakerSpansDropOverlapsShortIntervalsAndGaps() {
    let timeline = [
        DiarizationRange(speakerID: "sortformer-0", startOffset: 0, endOffset: 4, qualityScore: 0.9),
        DiarizationRange(speakerID: "sortformer-1", startOffset: 3, endOffset: 7, qualityScore: 0.8),
        DiarizationRange(speakerID: "sortformer-0", startOffset: 8, endOffset: 8.4, qualityScore: 0.7),
        DiarizationRange(speakerID: "sortformer-2", startOffset: 10, endOffset: 12, qualityScore: 0.6),
    ]

    #expect(SortformerSpanPlanner.singleSpeakerSpans(from: timeline) == [
        DiarizationRange(speakerID: "sortformer-0", startOffset: 0, endOffset: 3, qualityScore: 0.9),
        DiarizationRange(speakerID: "sortformer-1", startOffset: 4, endOffset: 7, qualityScore: 0.8),
        DiarizationRange(speakerID: "sortformer-2", startOffset: 10, endOffset: 12, qualityScore: 0.6),
    ])
}

// TSK-71: The indexed lookup picks the same window as the linear scan, ties included.
@Test func bestEmbeddingIndexMatchesLinearScan() {
    for seed in UInt64(1)...3 {
        let timeline = syntheticSortformerTimeline(rangeCount: 200, seed: seed)
        let windows = candidates(for: timeline)
        let index = EmbeddingSpanIndex(candidates: windows)
        var probes = timeline
        var random = SplitMix64(seed: seed &+ 50)
        for _ in 0..<40 {
            let start = random.nextDouble() * 400
            probes.append(DiarizationRange(
                speakerID: "sortformer-9",
                startOffset: start,
                endOffset: start + random.nextDouble() * 3,
                qualityScore: 1
            ))
        }
        for window in windows {
            for boundary in [window.startOffset, window.endOffset] {
                for speakerID in [window.sourceSpeakerID, "sortformer-9"] {
                    probes.append(DiarizationRange(
                        speakerID: speakerID,
                        startOffset: boundary - 1,
                        endOffset: boundary + 1,
                        qualityScore: 1
                    ))
                }
            }
        }
        for probe in probes {
            let expected = ReferenceSpanPlanner.bestEmbeddingIndex(for: probe, candidates: windows)
            #expect(index.bestIndex(for: probe) == expected)
        }
    }
    #expect(EmbeddingSpanIndex(candidates: []).bestIndex(
        for: DiarizationRange(speakerID: "sortformer-0", startOffset: 0, endOffset: 1, qualityScore: 1)
    ) == nil)
}

// TSK-71: Window chopping is unchanged: 8 s chunks, 0.8 s minimum, short tails absorbed.
@Test func embeddingWindowsSplitLongSpansAndAbsorbTails() {
    func windows(_ start: TimeInterval, _ end: TimeInterval) -> [(TimeInterval, TimeInterval)] {
        SortformerSpanPlanner.embeddingWindows(
            for: DiarizationRange(speakerID: "sortformer-0", startOffset: start, endOffset: end, qualityScore: 1),
            minimum: 0.8,
            maximum: 8
        ).map { ($0.startOffset, $0.endOffset) }
    }

    #expect(windows(0, 20).map(\.0) == [0, 8, 16] && windows(0, 20).map(\.1) == [8, 16, 20])
    #expect(windows(0, 16.5).map(\.0) == [0, 8] && windows(0, 16.5).map(\.1) == [8, 16.5])
    #expect(windows(0, 8).map(\.1) == [8])
    #expect(windows(0, 0.5).isEmpty)
}

// TSK-71: Recorded scaling of span planning against segment count (opt-in).
@Test func spanPlanningBenchmarkScalesWithRangeCount() {
    guard ProcessInfo.processInfo.environment["EARS_RUN_CLUSTERING_BENCHMARK"] == "1" else { return }
    let clock = ContinuousClock()
    for rangeCount in [1000, 4000, 16000] {
        let timeline = syntheticSortformerTimeline(rangeCount: rangeCount, seed: 42)
        var oldSpans: [DiarizationRange] = []
        var newSpans: [DiarizationRange] = []
        let oldElapsed = clock.measure { oldSpans = ReferenceSpanPlanner.singleSpeakerSpans(from: timeline) }
        let newElapsed = clock.measure { newSpans = SortformerSpanPlanner.singleSpeakerSpans(from: timeline) }
        #expect(oldSpans == newSpans)
        let windows = candidates(for: timeline)
        let index = EmbeddingSpanIndex(candidates: windows)
        let oldLookup = clock.measure {
            for range in timeline { _ = ReferenceSpanPlanner.bestEmbeddingIndex(for: range, candidates: windows) }
        }
        let newLookup = clock.measure {
            for range in timeline { _ = index.bestIndex(for: range) }
        }
        print(String(
            format: "SPAN_BENCHMARK ranges=%d windows=%d spans_old_ms=%.1f spans_new_ms=%.1f lookup_old_ms=%.1f lookup_new_ms=%.1f",
            rangeCount, windows.count,
            milliseconds(oldElapsed), milliseconds(newElapsed),
            milliseconds(oldLookup), milliseconds(newLookup)
        ))
    }
}

func milliseconds(_ duration: Duration) -> Double {
    Double(duration.components.seconds) * 1000 + Double(duration.components.attoseconds) / 1e15
}

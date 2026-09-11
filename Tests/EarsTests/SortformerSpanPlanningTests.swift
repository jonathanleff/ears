import EarsCore
import Foundation
import Testing
@testable import Ears
@testable import EarsDiarization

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

// MARK: - Voting plan and tail padding

private func span(_ slot: String, _ start: TimeInterval, _ end: TimeInterval, _ embedding: [Float]) -> ExperimentalSortformerEmbeddingSpan {
    ExperimentalSortformerEmbeddingSpan(sourceSpeakerID: slot, startOffset: start, endOffset: end, embedding: embedding)
}

// TSK-71: Windows of at least two seconds vote on their own embedding, in order.
@Test func votingPlanGivesLongWindowsTheirOwnItems() {
    let spans = [
        span("sortformer-0", 0, 3, [1, 0, 0]),
        span("sortformer-1", 3, 5.5, [0, 1, 0]),
        span("sortformer-0", 6, 8, [0, 0, 1]),
    ]
    let plan = SortformerVotingPlan.make(spans: spans, minimumVotingDuration: 2)

    #expect(plan.items == [
        .init(embedding: [1, 0, 0], duration: 3),
        .init(embedding: [0, 1, 0], duration: 2.5),
        .init(embedding: [0, 0, 1], duration: 2),
    ])
    #expect(plan.windowItems == [0, 1, 2])
}

// TSK-71: A short window follows the nearest voting window of its own slot, never another slot's.
@Test func votingPlanAttachesShortWindowsToNearestVoterInSlot() {
    let spans = [
        span("sortformer-0", 0, 3, [1, 0]),
        span("sortformer-1", 3, 6, [0, 1]),
        span("sortformer-0", 6.2, 7.2, [0.7, 0.7]),
        span("sortformer-0", 20, 23, [1, 0.1]),
        span("sortformer-0", 21.5, 22.5, [0, 0]),
        span("sortformer-0", 40, 41, [0.5, 0.5]),
    ]
    let plan = SortformerVotingPlan.make(spans: spans, minimumVotingDuration: 2)

    #expect(plan.items.count == 3)
    #expect(plan.windowItems == [0, 1, 0, 2, 2, 2])
}

// TSK-71: A slot with only short windows becomes one duration-weighted item.
@Test func votingPlanPoolsSlotsWithoutVoters() {
    let spans = [
        span("sortformer-0", 0, 4, [1, 0]),
        span("sortformer-1", 5, 6, [0, 2]),
        span("sortformer-1", 8, 9.5, [0, 0.5]),
        span("sortformer-2", 10, 10.9, [3, 3]),
    ]
    let plan = SortformerVotingPlan.make(spans: spans, minimumVotingDuration: 2)

    #expect(plan.items.count == 3)
    #expect(plan.windowItems == [0, 1, 1, 2])
    #expect(plan.items[1].duration == 2.5)
    #expect(plan.items[1].embedding[0] == 0)
    #expect(abs(plan.items[1].embedding[1] - 2.5) < 1e-6)
    #expect(abs(plan.items[2].duration - 0.9) < 1e-9)
    #expect(abs(plan.items[2].embedding[0] - Float(0.9 / 2.0.squareRoot())) < 1e-6)
}

// TSK-71: The in-person case that motivated voting: noisy short windows no longer merge a quiet adult into the child.
@Test func votingPlanKeepsQuietParticipantSeparate() {
    var random = SplitMix64(seed: 3)
    func noisy(_ base: [Float], _ scale: Double) -> [Float] {
        base.map { $0 + Float(random.nextGaussian() * scale) }
    }
    let child: [Float] = [1, 0, 0, 0]
    let adult: [Float] = [0, 0, 1, 0]
    var spans: [ExperimentalSortformerEmbeddingSpan] = []
    var cursor: TimeInterval = 0
    for turn in 0..<12 {
        let long = turn % 2 == 0
        let length: TimeInterval = long ? 3 : 1
        spans.append(span("sortformer-0", cursor, cursor + length, noisy(child, long ? 0.05 : 0.9)))
        cursor += length + 0.5
    }
    spans.append(span("sortformer-1", cursor, cursor + 2, noisy(adult, 0.05)))
    cursor += 3
    spans.append(span("sortformer-2", cursor, cursor + 1.2, noisy(adult, 0.3)))
    cursor += 2
    spans.append(span("sortformer-0", cursor, cursor + 1, noisy(child, 0.9)))

    let plan = SortformerVotingPlan.make(spans: spans, minimumVotingDuration: 2)
    let itemAssignments = ExperimentalSortformerClustering.assignments(
        embeddings: plan.items.map(\.embedding),
        durations: plan.items.map(\.duration),
        threshold: ExperimentalSortformerDiarizationBackend.clusteringThreshold,
        minimumClusterDuration: ExperimentalSortformerDiarizationBackend.minimumClusterDuration
    )
    let assignments = plan.windowItems.map { itemAssignments[$0] }

    let childLabels = Set(spans.indices.filter { spans[$0].sourceSpeakerID == "sortformer-0" }.map { assignments[$0] })
    let adultLabels = Set(spans.indices.filter { spans[$0].sourceSpeakerID != "sortformer-0" }.map { assignments[$0] })
    #expect(childLabels.count == 1)
    #expect(adultLabels.count == 1)
    #expect(childLabels != adultLabels)
}

// TSK-71: Padding reaches the next chunk boundary plus the right context so the tail is diarized.
@Test func sortformerPaddingCoversTheFinalChunk() {
    let config = ExperimentalSortformerDiarizationBackend.sortformerConfig
    let chunk = config.chunkLen * config.subsamplingFactor * config.melStride
    let rightContext = config.chunkRightContext * config.subsamplingFactor * config.melStride
    #expect(chunk == 435_200 && rightContext == 51_200)

    #expect(ExperimentalSortformerDiarizationBackend.paddedSampleCount(for: 111 * 16_000) == 5 * chunk + rightContext + 16_000)
    #expect(ExperimentalSortformerDiarizationBackend.paddedSampleCount(for: chunk) == chunk + rightContext + 16_000)
    #expect(ExperimentalSortformerDiarizationBackend.paddedSampleCount(for: 1) == chunk + rightContext + 16_000)
    for seconds in [0.5, 27.2, 27.3, 84.79, 84.81, 111, 5043.4] {
        let count = Int(seconds * 16_000)
        let padded = ExperimentalSortformerDiarizationBackend.paddedSampleCount(for: count)
        #expect(padded >= count + rightContext)
        #expect((padded - rightContext - 16_000) % chunk == 0)
    }

    let clipped = ExperimentalSortformerDiarizationBackend.clipped([
        DiarizationRange(speakerID: "sortformer-0", startOffset: 100, endOffset: 112, qualityScore: 1),
        DiarizationRange(speakerID: "sortformer-1", startOffset: 111.5, endOffset: 113, qualityScore: 1),
    ], to: 111)
    #expect(clipped.map(\.endOffset) == [111])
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

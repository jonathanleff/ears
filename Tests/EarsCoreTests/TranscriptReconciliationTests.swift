import Testing
@testable import EarsCore

@Test func stabilizerKeepsReplacedBoundarySegmentWhenWindowChanges() {
    var stabilizer = SegmentStabilizer()
    let first = TranscriptSegment(
        source: .me,
        startOffset: 98.06,
        endOffset: 102.02,
        text: "we started the call",
        isFinal: false,
        confidence: .high
    )
    _ = stabilizer.update(
        source: .me,
        candidates: [first],
        latestAudioTime: 102.06,
        forceFinal: false
    )

    let second = TranscriptSegment(
        source: .me,
        startOffset: 98.06,
        endOffset: 102.96,
        text: "we started the call already",
        isFinal: false,
        confidence: .high
    )
    _ = stabilizer.update(
        source: .me,
        candidates: [second],
        latestAudioTime: 104.06,
        forceFinal: false
    )

    #expect(stabilizer.finalSegments.map(\.text) == ["we started the call already"])
}

@Test func stabilizerHandlesPunctuationAndWhitespaceNormalization() {
    var stabilizer = SegmentStabilizer()
    let first = TranscriptSegment(
        source: .others,
        startOffset: 2,
        endOffset: 4,
        text: "Hello, everyone!",
        isFinal: false,
        confidence: .high
    )
    _ = stabilizer.update(
        source: .others,
        candidates: [first],
        latestAudioTime: 4,
        forceFinal: false
    )

    let second = TranscriptSegment(
        source: .others,
        startOffset: 2,
        endOffset: 4.2,
        text: "hello everyone",
        isFinal: false,
        confidence: .high
    )
    _ = stabilizer.update(
        source: .others,
        candidates: [second],
        latestAudioTime: 6,
        forceFinal: false
    )

    #expect(stabilizer.finalSegments.count == 1)
    #expect(stabilizer.finalSegments.first?.text == "hello everyone")
}

@Test func stabilizerMatchesPrefixSuffixGrowthAcrossWindows() {
    var stabilizer = SegmentStabilizer()
    let first = TranscriptSegment(
        source: .me,
        startOffset: 10,
        endOffset: 11,
        text: "Thanks for",
        isFinal: false,
        confidence: .high
    )
    _ = stabilizer.update(
        source: .me,
        candidates: [first],
        latestAudioTime: 11,
        forceFinal: false
    )

    let second = TranscriptSegment(
        source: .me,
        startOffset: 10,
        endOffset: 11.7,
        text: "Thanks for helping",
        isFinal: false,
        confidence: .high
    )
    _ = stabilizer.update(
        source: .me,
        candidates: [second],
        latestAudioTime: 13,
        forceFinal: false
    )

    #expect(stabilizer.finalSegments.map { $0.text.lowercased() } == ["thanks for helping"])
}

@Test func stabilizerPreservesShortInterjectionThroughBoundaryRebuild() {
    var stabilizer = SegmentStabilizer()
    let first = TranscriptSegment(
        source: .me,
        startOffset: 20,
        endOffset: 20.24,
        text: "uh",
        isFinal: false,
        confidence: .low
    )
    _ = stabilizer.update(
        source: .me,
        candidates: [first],
        latestAudioTime: 20.24,
        forceFinal: false
    )

    let second = TranscriptSegment(
        source: .me,
        startOffset: 20,
        endOffset: 20.24,
        text: "uh",
        isFinal: false,
        confidence: .low
    )
    _ = stabilizer.update(
        source: .me,
        candidates: [second],
        latestAudioTime: 22,
        forceFinal: false
    )

    #expect(stabilizer.finalSegments.map(\.text) == ["uh"])
}

@Test func stabilizerCommitsPendingAfterSilentWindowAdvance() {
    var stabilizer = SegmentStabilizer()
    let candidate = TranscriptSegment(
        source: .me,
        startOffset: 32,
        endOffset: 34,
        text: "quiet trailing speech",
        isFinal: false,
        confidence: .high
    )

    _ = stabilizer.update(
        source: .me,
        candidates: [candidate],
        latestAudioTime: 34,
        forceFinal: false
    )
    _ = stabilizer.update(
        source: .me,
        candidates: [],
        latestAudioTime: 38,
        forceFinal: false
    )

    #expect(stabilizer.finalSegments.map(\.text) == ["quiet trailing speech"])
}

@Test func stabilizerFinalizationPathAllowsUnstableCandidateReplacement() {
    var stabilizer = SegmentStabilizer()
    let stable = TranscriptSegment(
        source: .me,
        startOffset: 1,
        endOffset: 2,
        text: "first segment",
        isFinal: false,
        confidence: .high
    )
    _ = stabilizer.update(
        source: .me,
        candidates: [stable],
        latestAudioTime: 2,
        forceFinal: false
    )

    let replacement = TranscriptSegment(
        source: .me,
        startOffset: 5,
        endOffset: 6,
        text: "forced final segment",
        isFinal: false,
        confidence: .high
    )
    let final = stabilizer.update(
        source: .me,
        candidates: [replacement],
        latestAudioTime: 10,
        forceFinal: true
    )

    #expect(final.map(\.text).contains("first segment"))
    #expect(final.map(\.text).contains("forced final segment"))
}

@Test func stabilizerProcessingRemainsPerChannel() {
    var stabilizer = SegmentStabilizer()
    _ = stabilizer.update(
        source: .me,
        candidates: [TranscriptSegment(source: .me, startOffset: 2, endOffset: 3, text: "my line", isFinal: false)],
        latestAudioTime: 3,
        forceFinal: false
    )
    _ = stabilizer.update(
        source: .others,
        candidates: [TranscriptSegment(source: .others, startOffset: 2, endOffset: 3, text: "your line", isFinal: false)],
        latestAudioTime: 10,
        forceFinal: false
    )

    #expect(stabilizer.visibleSegments.map(\.source) == [.me, .others])
}

@Test func reconcilerSuppressesDuplicateAuthoritativeMatches() {
    let reconciler = TranscriptReconciler()
    let stable = [
        TranscriptSegment(
            source: .me,
            startOffset: 1,
            endOffset: 3,
            text: "hello there",
            isFinal: true,
            confidence: .high
        )
    ]
    let authoritative = [
        TranscriptSegment(
            source: .me,
            startOffset: 1.02,
            endOffset: 3.1,
            text: "Hello there",
            isFinal: true,
            confidence: .high
        )
    ]

    let merged = reconciler.reconcile(stabilized: stable, authoritative: authoritative)

    #expect(merged.count == 1)
    #expect(merged.first?.text == "Hello there")
}

@Test func reconcilerKeepsUnmatchedAuthoritativeBoundaries() {
    let reconciler = TranscriptReconciler()
    let stable = [
        TranscriptSegment(
            source: .me,
            startOffset: 10,
            endOffset: 12,
            text: "first phrase",
            isFinal: true,
            confidence: .high
        )
    ]
    let authoritative = [
        TranscriptSegment(
            source: .me,
            startOffset: 10,
            endOffset: 12,
            text: "first phrase",
            isFinal: true,
            confidence: .high
        ),
        TranscriptSegment(
            source: .me,
            startOffset: 14,
            endOffset: 16,
            text: "authoritative only phrase",
            isFinal: true,
            confidence: .high
        ),
    ]

    let merged = reconciler.reconcile(stabilized: stable, authoritative: authoritative)

    #expect(merged.map(\.text).contains("authoritative only phrase"))
    #expect(merged.count == 2)
}

@Test func reconcilerPrefersStableWhenAuthoritativeOverlapIsWeak() {
    let reconciler = TranscriptReconciler()
    let stable = [TranscriptSegment(
        source: .others,
        startOffset: 0,
        endOffset: 5,
        text: "the meeting starts now",
        isFinal: true,
        confidence: .high
    )]
    let authoritative = [TranscriptSegment(
        source: .others,
        startOffset: 0,
        endOffset: 5,
        text: "the meeting start now",
        isFinal: true,
        confidence: .high
    )]

    let merged = reconciler.reconcile(stabilized: stable, authoritative: authoritative)

    #expect(merged.count == 1)
    #expect(merged.first?.text == "the meeting starts now")
}

@Test func reconcilerDoesNotBlendChannels() {
    let reconciler = TranscriptReconciler()
    let stable = [TranscriptSegment(
        source: .me,
        startOffset: 1,
        endOffset: 2,
        text: "mine",
        isFinal: true
    )]
    let authoritative = [TranscriptSegment(
        source: .others,
        startOffset: 1,
        endOffset: 2,
        text: "theirs",
        isFinal: true
    )]

    let merged = reconciler.reconcile(stabilized: stable, authoritative: authoritative)

    #expect(merged.count == 2)
    #expect(merged.map(\.source) == [.me, .others])
}

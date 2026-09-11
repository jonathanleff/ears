import Foundation
import Testing
@testable import EarsCore

private func phrase(_ text: String, start: Double = 0, end: Double = 5, source: AudioSource = .me) -> TranscriptSegment {
    TranscriptSegment(source: source, startOffset: start, endOffset: end, text: text, isFinal: true)
}

private func timed(_ text: String, start: Double, source: AudioSource = .me, confidence: TranscriptConfidence = .high) -> TranscriptSegment {
    let tokens = text.split(separator: " ").map(String.init)
    var segment = phrase(text, start: start, end: start + Double(tokens.count), source: source)
    segment.confidence = confidence
    segment.words = tokens.enumerated().map {
        TranscriptWord(text: $0.element, startOffset: start + Double($0.offset), endOffset: start + Double($0.offset + 1), probability: 0.9)
    }
    return segment
}

@Test func authoritativeWordingReplacesLiveOverTheSameSpan() {
    let cases: [(String, String)] = [
        ("we should ship", "we should ship tomorrow after the meeting"),
        ("ship tomorrow", "we should ship tomorrow"),
        ("we should ship tomorrow", "we should ship"),
        ("we should ship", "ship tomorrow"),
        ("we really should ship", "we should ship"),
        ("we should ship", "we really should ship"),
        ("we should ship ship tomorrow", "we should ship ship tomorrow"),
        ("the meeting starts now", "the meeting start now"),
    ]
    for (live, whole) in cases {
        let result = TranscriptReconciler().reconcile(stabilized: [phrase(live)], authoritative: [phrase(whole)])
        #expect(result.map(\.text) == [whole])
    }
}

@Test func liveWordsOutsideAuthoritativeCoverageSurviveExactlyOnce() {
    let reconciler = TranscriptReconciler()
    // Trailing growth: the authoritative pass stopped before "tomorrow".
    let trailing = reconciler.reconcile(
        stabilized: [timed("we should ship tomorrow", start: 0)],
        authoritative: [timed("we should ship", start: 0)]
    )
    #expect(trailing.map(\.text) == ["we should ship", "tomorrow"])
    #expect(trailing.last?.words.map(\.text) == ["tomorrow"])
    #expect(trailing.last?.startOffset == 3)

    // Leading growth: the authoritative pass started late.
    let leading = reconciler.reconcile(
        stabilized: [timed("we really should ship", start: 0)],
        authoritative: [timed("should ship", start: 2)]
    )
    #expect(leading.map(\.text) == ["we really", "should ship"])

    // Interior gap between two authoritative segments.
    let interior = reconciler.reconcile(
        stabilized: [timed("we should ship tomorrow after the meeting", start: 0)],
        authoritative: [timed("we should", start: 0), timed("after the meeting", start: 4)]
    )
    #expect(interior.map(\.text) == ["we should", "ship tomorrow", "after the meeting"])
    #expect(Set(interior.map(\.id)).count == interior.count)
}

@Test func reconciliationCrossesDifferentSegmentBoundaries() {
    let split = [phrase("we should", start: 0, end: 2), phrase("ship tomorrow", start: 2, end: 5)]
    let whole = [phrase("we should ship tomorrow")]
    let reconciler = TranscriptReconciler()
    #expect(reconciler.reconcile(stabilized: split, authoritative: whole).map(\.text).joined(separator: " ") == "we should ship tomorrow")
    #expect(reconciler.reconcile(stabilized: whole, authoritative: split).map(\.text).joined(separator: " ") == "we should ship tomorrow")
}

@Test func reconciliationPreservesUncoveredWordsAndMetadata() {
    var live = phrase("we should ship", start: 0, end: 3)
    live.words = ["we", "should", "ship"].enumerated().map {
        TranscriptWord(text: $0.element, startOffset: Double($0.offset), endOffset: Double($0.offset + 1), probability: 0.9)
    }
    var whole = phrase("ship tomorrow after the meeting", start: 2, end: 7)
    whole.confidence = .low
    whole.words = ["ship", "tomorrow", "after", "the", "meeting"].enumerated().map {
        TranscriptWord(text: $0.element, startOffset: Double($0.offset + 2), endOffset: Double($0.offset + 3), probability: 0.7)
    }
    let result = TranscriptReconciler().reconcile(stabilized: [live], authoritative: [whole])
    #expect(result.map(\.text) == ["we should", "ship tomorrow after the meeting"])
    let head = result.first!
    #expect(head.words == Array(live.words.dropLast()))
    #expect(head.startOffset == 0)
    #expect(head.endOffset == 2)
    #expect(head.confidence == .high)
    // The authoritative segment passes through untouched.
    #expect(result.last == whole)
}

@Test func legacySegmentsWithoutWordTimingsUseBoundedEstimates() {
    let live = phrase("we should ship tomorrow after", start: 0, end: 5)
    let whole = phrase("ship tomorrow", start: 2, end: 4)
    let result = TranscriptReconciler(coverageTolerance: 0).reconcile(stabilized: [live], authoritative: [whole])
    #expect(result.map(\.text) == ["we should", "ship tomorrow", "after"])
    let head = result[0]
    let tail = result[2]
    #expect(head.words.isEmpty && tail.words.isEmpty)
    #expect(head.startOffset == 0 && head.endOffset == 2)
    #expect(tail.startOffset == 4 && tail.endOffset == 5)
}

@Test func punctuationAndChannelsDoNotEraseAuthoritativeTails() {
    let result = TranscriptReconciler().reconcile(
        stabilized: [phrase("We should ship!", end: 2)],
        authoritative: [phrase("we should ship tomorrow"), phrase("we should ship tomorrow", source: .others)]
    )
    #expect(result.filter { $0.source == .me }.map(\.text) == ["we should ship tomorrow"])
    #expect(result.filter { $0.source == .others }.map(\.text) == ["we should ship tomorrow"])
}

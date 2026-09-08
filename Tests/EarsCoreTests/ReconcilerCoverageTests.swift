import Foundation
import Testing
@testable import EarsCore

private func phrase(_ text: String, start: Double = 0, end: Double = 5, source: AudioSource = .me) -> TranscriptSegment {
    TranscriptSegment(source: source, startOffset: start, endOffset: end, text: text, isFinal: true)
}

@Test func authoritativeGrowthSurvivesExactlyOnce() {
    let cases: [(String, String, String)] = [
        ("we should ship", "we should ship tomorrow after the meeting", "we should ship tomorrow after the meeting"),
        ("ship tomorrow", "we should ship tomorrow", "we should ship tomorrow"),
        ("we should ship tomorrow", "we should ship", "we should ship tomorrow"),
        ("we should ship", "ship tomorrow", "we should ship tomorrow"),
        ("we really should ship", "we should ship", "we really should ship"),
        ("we should ship", "we really should ship", "we really should ship"),
        ("we should ship ship tomorrow", "we should ship ship tomorrow", "we should ship ship tomorrow"),
    ]
    for (live, whole, expected) in cases {
        let result = TranscriptReconciler().reconcile(stabilized: [phrase(live)], authoritative: [phrase(whole)])
        #expect(result.map(\.text).joined(separator: " ") == expected)
        #expect(Set(result.map(\.id)).count == result.count)
    }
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
    #expect(result.map(\.text).joined(separator: " ") == "we should ship tomorrow after the meeting")
    let tail = result.last!
    #expect(tail.words == Array(whole.words.dropFirst()))
    #expect(tail.confidence == .low)
    #expect(tail.startOffset == 3)
    #expect(tail.endOffset == 7)
    #expect(tail.source == .me)
}

@Test func punctuationAndChannelsDoNotEraseAuthoritativeTails() {
    let result = TranscriptReconciler().reconcile(
        stabilized: [phrase("We should ship!", end: 2)],
        authoritative: [phrase("we should ship tomorrow"), phrase("we should ship tomorrow", source: .others)]
    )
    #expect(result.filter { $0.source == .me }.map(\.text) == ["we should ship tomorrow"])
    #expect(result.filter { $0.source == .others }.map(\.text) == ["we should ship tomorrow"])
}

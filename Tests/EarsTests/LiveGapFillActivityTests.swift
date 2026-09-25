import EarsCore
import Foundation
import Testing
@testable import Ears

// Finalization keeps live text wherever the whole-file pass left a gap. That
// text must meet the activity rule the whole-file text already met, measured
// on the same recovery audio, or a live hypothesis on silence survives.

/// A segment with a decoder word per space-separated word, shaped like
/// WhisperKit output.
private func decoded(_ source: AudioSource, _ words: [(String, Double, Double)]) -> TranscriptSegment {
    let texts = words.enumerated().map { ($0.offset == 0 ? "" : " ") + $0.element.0 }
    return TranscriptSegment(
        source: source,
        startOffset: words.first!.1,
        endOffset: words.last!.2,
        text: texts.joined(),
        isFinal: true,
        words: zip(texts, words).map { text, word in
            TranscriptWord(text: text, startOffset: word.1, endOffset: word.2, probability: 0.9)
        }
    )
}

private func segment(_ source: AudioSource, _ text: String, _ start: Double, _ end: Double) -> TranscriptSegment {
    TranscriptSegment(source: source, startOffset: start, endOffset: end, text: text, isFinal: true)
}

private func timeline(_ ranges: [(Double, Double)]) -> AudioActivityTimeline {
    var timeline = AudioActivityTimeline()
    for (start, end) in ranges { timeline.record(active: true, start: start, end: end) }
    return timeline
}

private func finalized(
    live: [TranscriptSegment],
    wholeFile: [TranscriptSegment],
    timelines: [AudioSource: AudioActivityTimeline]
) -> [String] {
    let reconciled = TranscriptReconciler().reconcile(stabilized: live, authoritative: wholeFile)
    return LocalTranscriptionService.removingGapFillWithoutActivity(
        from: reconciled,
        authoritative: wholeFile,
        timelines: timelines
    ).map(\.text)
}

@Test func liveGapFillOnSilenceIsDroppedAndSpeechIsKept() {
    let wholeFile = [
        segment(.others, "Good morning everyone.", 5.0, 7.0),
        segment(.others, "Let's get started.", 30.0, 32.0),
    ]
    let live = [
        segment(.others, "That works for me.", 10.2, 11.8),
        segment(.others, "Thanks.", 20.0, 20.3),
        // The whole-file pass measured no microphone timeline here, so
        // microphone live text is not checked.
        segment(.me, "Sure.", 20.0, 20.3),
    ]
    let timelines: [AudioSource: AudioActivityTimeline] = [
        .others: timeline([(5.0, 7.0), (10.0, 12.0), (30.0, 32.0)]),
    ]

    // Both system-audio live segments fall in gaps, so the reconciler alone
    // keeps the one on silence.
    let unchecked = TranscriptReconciler().reconcile(stabilized: live, authoritative: wholeFile)
    #expect(unchecked.map(\.text).contains("Thanks."))

    #expect(finalized(live: live, wholeFile: wholeFile, timelines: timelines) == [
        "Good morning everyone.", "That works for me.", "Sure.", "Let's get started.",
    ])
}

@Test func uncoveredWordsOfALiveSegmentAreCheckedOnTheirOwn() {
    let wholeFile = [
        decoded(.others, [("We", 50.0, 50.3), ("can", 50.3, 50.6), ("ship", 50.6, 51.0), ("Friday.", 51.0, 52.0)]),
        decoded(.others, [("Let", 60.0, 60.4), ("me", 60.4, 60.7), ("check.", 60.7, 61.5)]),
    ]
    // Each live segment repeats a whole-file segment and runs past its
    // coverage. The first one's extra word lies on silence, the second one's
    // on speech the whole-file pass did not transcribe.
    let onSilence = decoded(.others, [
        ("we", 50.0, 50.3), ("can", 50.3, 50.6), ("ship", 50.6, 51.0), ("Friday", 51.0, 52.0), ("then.", 52.6, 52.9),
    ])
    let onSpeech = decoded(.others, [
        ("let", 60.0, 60.4), ("me", 60.4, 60.7), ("check", 60.7, 61.5), ("the", 61.95, 62.1), ("numbers.", 62.1, 62.6),
    ])
    let timelines: [AudioSource: AudioActivityTimeline] = [.others: timeline([(49.9, 52.1), (60.0, 63.0)])]

    // As a whole, the live segment on silence has plenty of activity under it.
    let wholeSegmentActivity = LocalTranscriptionService.activeAudioDuration(
        in: timelines[.others],
        startOffset: onSilence.startOffset,
        endOffset: onSilence.endOffset
    )
    #expect((wholeSegmentActivity ?? 0) > 2)

    #expect(finalized(live: [onSilence, onSpeech], wholeFile: wholeFile, timelines: timelines) == [
        "We can ship Friday.", "Let me check.", "the numbers.",
    ])
}

@Test func liveGapFillNeedsActivityForEachWord() {
    // 0.2 s of activity just before the segment, inside the 0.25 s padding:
    // enough for one word (0.1 s), not for three (0.3 s).
    let timelines: [AudioSource: AudioActivityTimeline] = [.others: timeline([(40.0, 40.2)])]
    let oneWord = segment(.others, "Right.", 40.25, 40.45)
    let threeWords = segment(.others, "See you then.", 40.25, 40.90)

    #expect(finalized(live: [oneWord], wholeFile: [], timelines: timelines) == ["Right."])
    #expect(finalized(live: [threeWords], wholeFile: [], timelines: timelines).isEmpty)
}

@Test func wholeFileTextIsNeverRechecked() {
    // The whole-file pass already applied the check; its segments pass through.
    let wholeFile = [segment(.others, "Good morning everyone.", 5.0, 7.0)]
    #expect(finalized(live: [], wholeFile: wholeFile, timelines: [.others: timeline([])]) == ["Good morning everyone."])
}

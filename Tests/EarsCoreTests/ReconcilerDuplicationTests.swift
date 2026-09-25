import Foundation
import Testing
@testable import EarsCore

// Live gap-fill must not add a second copy of a word the transcript already
// has. Timings follow Whisper's habit of stretching a word's start back across
// the pause before it, which is how live copies slip into the holes between
// padded whole-file spans.

typealias TimedWord = (text: String, start: Double, end: Double)

/// A decoded segment shaped like WhisperKit output: every word after the first
/// carries a leading space, except a continuation such as "-known" or a "%"
/// that WhisperKit leaves as a word of its own.
private func decoded(_ words: [TimedWord]) -> TranscriptSegment {
    let texts = words.enumerated().map { index, word in
        (index == 0 || word.text.hasPrefix("-") || word.text.hasPrefix("%") ? "" : " ") + word.text
    }
    return TranscriptSegment(
        source: .others,
        startOffset: words.first!.start,
        endOffset: words.last!.end,
        text: texts.joined(),
        isFinal: true,
        words: zip(texts, words).map { text, word in
            TranscriptWord(text: text, startOffset: word.start, endOffset: word.end, probability: 0.9)
        }
    )
}

private func joined(_ segments: [TranscriptSegment]) -> String {
    segments.map(\.text).joined(separator: " ")
}

// MARK: - Seam duplicates are removed

/// The live pass stretched a word back across the pause before the next
/// whole-file segment, which starts with the same word. Its midpoint lands in
/// the hole between the padded spans, so coverage alone kept it.
@Test(arguments: [
    // The live copy ends on the whole-file word ("then Then").
    (("ready,", 12.10, 12.60), ("then", 12.95, 14.40), ("Then", 14.10, 14.30), ("let's", 14.30, 14.60)),
    // The live copy ends just before the whole-file word.
    (("right.", 30.00, 30.40), ("okay,", 30.80, 31.30), ("Okay,", 31.50, 31.80), ("noted.", 31.80, 32.00)),
    // A longer word, stretched well past the spoken-span window.
    (("the", 50.00, 50.20), ("results", 50.45, 52.10), ("results", 51.70, 52.20), ("look", 52.20, 52.50)),
] as [(TimedWord, TimedWord, TimedWord, TimedWord)])
func liveCopyOfABoundaryWordIsDropped(previous: TimedWord, stretched: TimedWord, boundary: TimedWord, following: TimedWord) {
    let before = decoded([previous])
    let after = decoded([boundary, following])
    let live = decoded([previous, stretched, following])
    let result = TranscriptReconciler().reconcile(stabilized: [live], authoritative: [before, after])
    #expect(result.map(\.text) == [before.text, after.text], "kept \(joined(result))")
}

@Test func overlappingLiveHypothesesAreKeptOnce() {
    // The whole-file pass lost this window, and each live decode re-emitted
    // the tail of the one before it.
    let first = decoded([
        ("then", 104.00, 104.30), ("we", 104.30, 104.45), ("can", 104.45, 104.70),
        ("review", 104.70, 105.10), ("the", 105.10, 105.20), ("draft", 105.20, 105.60),
    ])
    let second = decoded([
        ("review", 104.75, 105.10), ("the", 105.10, 105.25), ("draft", 105.25, 105.70),
        ("and", 105.70, 105.90), ("send", 105.90, 106.20), ("it", 106.20, 106.35), ("out.", 106.35, 106.70),
    ])
    let third = decoded([
        ("send", 105.85, 106.25), ("it", 106.25, 106.40), ("out", 106.40, 106.80), ("today.", 106.80, 107.30),
    ])
    let earlier = decoded([("Okay,", 100.00, 100.40), ("thanks.", 100.40, 100.90)])
    let reconciler = TranscriptReconciler()

    let result = reconciler.reconcile(stabilized: [third, first, second], authoritative: [earlier])
    #expect(joined(result) == "Okay, thanks. then we can review the draft and send it out. today.")

    // A channel with no whole-file text at all is de-duplicated the same way.
    let liveOnly = reconciler.reconcile(stabilized: [first, second, third], authoritative: [])
    #expect(joined(liveOnly) == "then we can review the draft and send it out. today.")
}

@Test func hyphenatedLiveWordsKeepTheirTimings() {
    // WhisperKit spells "long-term" as " long" + "-term". The live segment used
    // to lose every word timing and fall back to evenly spaced estimates, which
    // put its "next" in the pause instead of on the whole-file "Next".
    let before = decoded([("a", 10.00, 10.10), ("long", 10.10, 10.40), ("-term", 10.40, 10.70), ("plan.", 10.70, 11.20)])
    let after = decoded([("Next", 13.00, 13.30), ("week", 13.30, 13.60)])
    #expect(before.text == "a long-term plan.")
    let live = decoded([
        ("a", 10.00, 10.10), ("long", 10.10, 10.40), ("-term", 10.40, 10.70),
        ("plan,", 10.70, 11.30), ("next", 11.75, 13.35), ("week", 13.35, 13.60),
    ])
    let seam = TranscriptReconciler().reconcile(stabilized: [live], authoritative: [before, after])
    #expect(seam.map(\.text) == [before.text, after.text])

    // In a real gap the hyphenated word is kept with its decoder timings.
    let gap = TranscriptReconciler().reconcile(
        stabilized: [decoded([
            ("plan.", 10.70, 11.20), ("A", 11.70, 11.80), ("well", 11.80, 12.05),
            ("-known", 12.05, 12.40), ("issue.", 12.40, 12.60),
        ])],
        authoritative: [before, after]
    )
    #expect(gap.map(\.text) == [before.text, "A well-known issue.", after.text])
    let kept = gap[1]
    #expect(kept.words.map(\.text) == [" A", " well", "-known", " issue."])
    #expect(kept.startOffset == 11.70 && kept.endOffset == 12.60)
}

/// WhisperKit makes "%" a decoder word of its own (" 20" + "%"). It belongs to
/// the token "20%", not to whichever token follows, so a fragment boundary next
/// to it neither loses the sign nor moves it into the next fragment.
@Test func aPercentSignStaysWithItsNumberAtAFragmentBoundary() {
    let earlier = decoded([("Okay.", 8.00, 8.40)])
    let reconciler = TranscriptReconciler()

    // Only the number is live text; the whole-file pass covers what follows.
    let tail = decoded([("of", 13.20, 13.35), ("the", 13.35, 13.50), ("total.", 13.50, 13.90)])
    let live = decoded([
        ("roughly", 11.60, 11.90), ("20", 11.90, 12.30), ("%", 12.30, 12.60),
        ("of", 13.20, 13.35), ("the", 13.35, 13.50), ("total.", 13.50, 13.90),
    ])
    #expect(live.text == "roughly 20% of the total.")
    let number = reconciler.reconcile(stabilized: [live], authoritative: [earlier, tail])
    #expect(number.map(\.text) == ["Okay.", "roughly 20%", "of the total."])
    #expect(number[1].words.map(\.text) == ["roughly", " 20", "%"])
    #expect(number[1].endOffset == 12.60)

    // The same at the end of a live segment.
    let lead = decoded([("It", 9.60, 9.80), ("is", 9.80, 10.20)])
    let end = reconciler.reconcile(
        stabilized: [decoded([("is", 9.80, 10.20), ("20", 11.00, 11.40), ("%", 11.40, 11.70)])],
        authoritative: [lead]
    )
    #expect(end.map(\.text) == ["It is", "20%"])
    #expect(end[1].words.map(\.text) == [" 20", "%"])
    #expect(end[1].endOffset == 11.70)
}

/// When the whole-file text ends on "20%", the live words after it neither take
/// the "%" nor have their start dragged back to it, which could also move a
/// real word's midpoint into coverage and drop it.
@Test(arguments: [(13.40, 13.70), (13.10, 13.30)])
func liveWordsAfterAPercentSignKeepTheirOwnTimings(start: Double, end: Double) {
    let number = decoded([("roughly", 11.60, 11.90), ("20", 11.90, 12.30), ("%", 12.30, 12.60)])
    let later = decoded([("Right.", 16.00, 16.40)])
    let live = decoded([
        ("roughly", 11.60, 11.90), ("20", 11.90, 12.30), ("%", 12.30, 12.60),
        ("of", start, end), ("them.", end, end + 0.40),
    ])
    let result = TranscriptReconciler().reconcile(stabilized: [live], authoritative: [number, later])
    #expect(result.map(\.text) == ["roughly 20%", "of them.", "Right."])
    guard result.count == 3 else { return }
    #expect(result[1].words.map(\.text) == [" of", " them."])
    #expect(result[1].startOffset == start)
}

// MARK: - Genuine repeats are kept

@Test func aRealRepeatHalfASecondApartIsKept() {
    let before = decoded([("done.", 30.00, 30.50)])
    let after = decoded([("Yeah,", 32.00, 32.30), ("that", 32.30, 32.50), ("works.", 32.50, 32.90)])
    let live = decoded([("done.", 30.00, 30.50), ("Yeah.", 31.20, 31.50), ("Yeah,", 32.00, 32.30), ("that", 32.30, 32.50)])
    let result = TranscriptReconciler().reconcile(stabilized: [live], authoritative: [before, after])
    #expect(result.map(\.text) == ["done.", "Yeah.", "Yeah, that works."])
}

@Test func aStutterInsideOneLiveDecodeIsKept() {
    let live = decoded([("I", 40.00, 40.20), ("I", 40.35, 40.55), ("think", 40.55, 40.90), ("so.", 40.90, 41.20)])
    #expect(TranscriptReconciler().reconcile(stabilized: [live], authoritative: []) == [live])

    let before = decoded([("Okay.", 38.00, 38.40)])
    let after = decoded([("Right.", 43.00, 43.40)])
    let result = TranscriptReconciler().reconcile(stabilized: [live], authoritative: [before, after])
    #expect(result.map(\.text) == ["Okay.", "I I think so.", "Right."])
}

// MARK: - Guards against over-eager de-duplication

/// Another speaker's one-word reply echoes the last word of the question.
/// Only the live pass caught it, and the whole-file copy lies wholly before it.
@Test(arguments: [(8.85, 9.60), (9.05, 9.45)])
func anEchoReplyOnlyTheLivePassCaughtIsKept(start: Double, end: Double) {
    let question = decoded([("Is", 8.00, 8.20), ("that", 8.20, 8.40), ("okay?", 8.40, 8.80)])
    let next = decoded([("So", 12.00, 12.20), ("next", 12.20, 12.60)])
    let result = TranscriptReconciler().reconcile(
        stabilized: [question, decoded([("Okay.", start, end)])],
        authoritative: [question, next]
    )
    #expect(result.map(\.text) == ["Is that okay?", "Okay.", "So next"])
}

@Test func anEchoReplyInsideTheQuestionsLiveSegmentIsKept() {
    let question = decoded([("Is", 8.00, 8.20), ("that", 8.20, 8.40), ("okay?", 8.40, 8.80)])
    let next = decoded([("So", 12.00, 12.20), ("next", 12.20, 12.60)])
    let live = decoded([("Is", 8.00, 8.20), ("that", 8.20, 8.40), ("okay?", 8.40, 8.80), ("Okay.", 8.95, 9.40)])
    let result = TranscriptReconciler().reconcile(stabilized: [live], authoritative: [question, next])
    #expect(result.map(\.text) == ["Is that okay?", "Okay.", "So next"])
}

/// Different words that share a prefix are not copies of each other, in
/// either order across the seam.
@Test(arguments: [
    ("over", "there.", "Therefore", "we"),
    ("we", "count", "country", "by"),
    ("tried", "again,", "against", "it"),
], [true, false])
func wordsThatOnlyShareAPrefixAreKept(phrase: (String, String, String, String), liveHasTheSecondWord: Bool) {
    let (lead, first, second, tail) = phrase
    let firstHalf = decoded([(lead, 19.10, 19.40), (first, 19.40, 19.90)])
    let secondHalf = decoded([(second, 20.10, 20.70), (tail, 20.70, 21.10)])
    let reconciler = TranscriptReconciler()
    if liveHasTheSecondWord {
        let later = decoded([("Right.", 23.00, 23.40)])
        let result = reconciler.reconcile(stabilized: [secondHalf], authoritative: [firstHalf, later])
        #expect(result.map(\.text) == [firstHalf.text, secondHalf.text, later.text])
    } else {
        let earlier = decoded([("Right.", 17.00, 17.40)])
        let result = reconciler.reconcile(stabilized: [firstHalf], authoritative: [earlier, secondHalf])
        #expect(result.map(\.text) == [earlier.text, firstHalf.text, secondHalf.text])
    }
}

@Test func aRealWordStretchedAcrossASmallHoleIsKept() {
    // The whole-file pass skipped "Great." Its stretched timing overlaps both
    // padded spans, but its midpoint is in the hole and nothing repeats it.
    let before = decoded([("sounds", 70.00, 70.40), ("good", 70.40, 70.80)])
    let after = decoded([("let's", 71.90, 72.10), ("go.", 72.10, 72.40)])
    let result = TranscriptReconciler().reconcile(
        stabilized: [decoded([("Great.", 70.85, 71.85)])],
        authoritative: [before, after]
    )
    #expect(result.map(\.text) == ["sounds good", "Great.", "let's go."])
}

@Test func aQuickReplySplitAcrossLiveSegmentsLosesOneCopy() {
    // Known limitation: where the whole-file pass has no text, two live
    // segments are treated as separate decodes of the same audio, so a reply
    // that repeats the previous segment's last word within the duplicate
    // tolerance is taken for a re-decode and dropped.
    let result = TranscriptReconciler().reconcile(
        stabilized: [
            decoded([("Yeah?", 40.00, 40.30)]),
            decoded([("Yeah.", 40.50, 40.80), ("Let's", 40.80, 41.00), ("start.", 41.00, 41.40)]),
        ],
        authoritative: [decoded([("Earlier.", 1.00, 1.50)])]
    )
    withKnownIssue("A repeat split across live segments in an uncovered span is collapsed") {
        #expect(joined(result) == "Earlier. Yeah? Yeah. Let's start.")
    }
}

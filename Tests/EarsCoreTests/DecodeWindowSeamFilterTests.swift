import Foundation
import Testing
@testable import EarsCore

private func word(_ text: String, _ start: TimeInterval, _ end: TimeInterval, _ probability: Float = 0.9) -> TranscriptWord {
    TranscriptWord(text: text, startOffset: start, endOffset: end, probability: probability)
}

private func texts(_ outcome: DecodeWindowSeamFilter.Outcome) -> [String]? {
    guard case let .adjusted(words) = outcome else { return nil }
    return words.map(\.text)
}

// A window's audio ends at its chunk's end, or 30 s after it starts, whichever is first.
@Test func decodedAudioEndIsBoundedByChunkAndWindowLength() {
    #expect(DecodeWindowSeamFilter.decodedAudioEnd(windowStart: 100, chunkEnd: 124.0) == 124.0)
    #expect(DecodeWindowSeamFilter.decodedAudioEnd(windowStart: 122.8, chunkEnd: 124.0) == 124.0)
    #expect(DecodeWindowSeamFilter.decodedAudioEnd(windowStart: 100, chunkEnd: 200) == 130)
}

// A 1.1 s sliver window decoded as "<0.00> Thank you.<29.98>": alignment put both
// words 25 s into the padding and the decoder's end timestamp runs past the sliver
// too, so the segment is text Whisper wrote into the padding.
@Test func seamFilterDropsSegmentWrittenIntoWindowPadding() {
    let filter = DecodeWindowSeamFilter()
    let outcome = filter.filter(
        words: [word(" Thank", 125.0, 126.4, 0.4), word(" you.", 126.4, 127.8, 1)],
        decodedAudioEnd: 101.1,
        decoderEnd: 100.0 + 29.98
    )

    #expect(outcome == .dropped)
}

// A real one-word reply whose alignment slid past the end of its chunk, while the
// decoder placed it inside the audio, is kept at the end of the window.
@Test func seamFilterClampsRealWordThatSlidPastWindow() throws {
    let filter = DecodeWindowSeamFilter()
    let outcome = filter.filter(
        words: [word(" Yes.", 26.4, 26.9, 0.97)],
        decodedAudioEnd: 26.0,
        decoderEnd: 25.6
    )

    guard case let .adjusted(words) = outcome else {
        Issue.record("Expected the reply to be kept, got \(outcome)")
        return
    }
    let yes = try #require(words.first)
    #expect(words.count == 1)
    #expect(yes.text == " Yes.")
    #expect(yes.probability == 0.97)
    #expect(abs(yes.startOffset - 25.8) < 0.0001)
    #expect(yes.endOffset == 26.0)
}

// Without the decoder's timestamps there is no proof of padding, so the segment is clamped.
@Test func seamFilterClampsWhenDecoderEndIsUnknown() {
    let filter = DecodeWindowSeamFilter()
    let outcome = filter.filter(
        words: [word(" Okay.", 40.3, 40.8)],
        decodedAudioEnd: 40.0,
        decoderEnd: nil
    )

    #expect(texts(outcome) == [" Okay."])
}

// A silence hallucination spanning its whole window, "<0.00> Thank you.<22.50>" in a
// 22.5 s window, closes where the audio stops; with its words aligned past the
// audio it is dropped too, rather than clamped to the end of the chunk.
@Test func seamFilterDropsWholeWindowTextClosedAtAudioEnd() {
    let filter = DecodeWindowSeamFilter()
    let words = [word(" Thank", 227.0, 228.4, 0.4), word(" you.", 228.4, 229.8, 1)]

    #expect(filter.filter(words: words, decodedAudioEnd: 222.5, decoderEnd: 222.5) == .dropped)
    #expect(filter.filter(words: words, decodedAudioEnd: 222.5, decoderEnd: 222.49) == .dropped)
    #expect(texts(filter.filter(words: words, decodedAudioEnd: 222.5, decoderEnd: 222.3)) == [" Thank", " you."])
}

// A loop that runs on past the end of the chunk is cut back to the words heard in the window.
@Test func seamFilterTrimsLoopRunningIntoPadding() {
    let filter = DecodeWindowSeamFilter()
    let words = [
        word(" so", 10.0, 10.2), word(" I", 10.3, 10.4), word(" mean", 10.4, 10.6),
        word("…I", 10.7, 10.8), word(" mean", 10.8, 10.95),
        word("…I", 11.1, 11.4), word(" mean", 11.4, 12.9), word("…I", 12.9, 14.2), word(" mean", 14.2, 14.2),
    ]
    let outcome = filter.filter(words: words, decodedAudioEnd: 11.0, decoderEnd: 11.0)

    #expect(outcome == .adjusted(Array(words.prefix(5))))
}

// One real last word pushed past the window is clamped and kept even when it
// repeats an earlier word: one repeated word is not a loop.
@Test func seamFilterKeepsSingleTrailingWordThatRepeatsEarlierWord() {
    let filter = DecodeWindowSeamFilter()
    let store = filter.filter(
        words: [
            word(" go", 10.0, 10.2), word(" to", 10.2, 10.4), word(" the", 10.4, 10.6), word(" store", 10.6, 10.8),
            word(" the", 14.0, 14.4),
        ],
        decodedAudioEnd: 11.0,
        decoderEnd: 11.0
    )
    let fourBack = filter.filter(
        words: [
            word(" we", 10.0, 10.2), word(" could", 10.2, 10.4), word(" do", 10.4, 10.6), word(" that", 10.6, 10.8),
            word(" and", 10.8, 11.0), word(" we", 11.0, 11.2), word(" do", 14.0, 14.4),
        ],
        decodedAudioEnd: 12.0,
        decoderEnd: 12.0
    )

    #expect(texts(store) == [" go", " to", " the", " store", " the"])
    #expect(texts(fourBack) == [" we", " could", " do", " that", " and", " we", " do"])
}

// A clamped word follows the words kept before it, and nothing ends past the window.
@Test func seamFilterClampsTrailingWordsInsideWindow() {
    let filter = DecodeWindowSeamFilter()
    let outcome = filter.filter(
        words: [
            word(" and", 60.0, 60.2), word(" then.", 60.2, 61.5), word(" Next", 64.0, 64.5, 0.95),
            word(" one", 64.5, 64.8),
        ],
        decodedAudioEnd: 61.2,
        decoderEnd: 61.0
    )

    guard case let .adjusted(words) = outcome else {
        Issue.record("Expected the words to be kept, got \(outcome)")
        return
    }
    #expect(words.map(\.text) == [" and", " then.", " Next", " one"])
    #expect(words[0] == word(" and", 60.0, 60.2))
    #expect(words[1].startOffset == 60.2)
    #expect(words[1].endOffset == 61.2)
    #expect(words[2].startOffset == 61.2)
    #expect(words.allSatisfy { $0.endOffset <= 61.2 && $0.startOffset <= $0.endOffset })
    #expect(zip(words, words.dropFirst()).allSatisfy { $0.endOffset <= $1.startOffset })
}

// Segments inside their window are untouched, including genuine repeats at its edge.
@Test func seamFilterLeavesWordsInsideWindowUntouched() {
    let filter = DecodeWindowSeamFilter()
    let words = [
        word(" Yeah,", 28.9, 29.1), word(" yeah,", 29.1, 29.3), word(" yeah.", 29.3, 29.5), word(" So", 29.6, 29.9),
    ]

    #expect(filter.filter(words: words, decodedAudioEnd: 30, decoderEnd: 29.9) == .unchanged)
    #expect(filter.filter(words: words, decodedAudioEnd: 30, decoderEnd: nil) == .unchanged)
    #expect(filter.filter(words: [], decodedAudioEnd: 30, decoderEnd: 29.9) == .unchanged)
}

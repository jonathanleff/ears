import EarsCore
import Foundation
import Testing
import WhisperKit
@testable import Ears

private let timeTokenBegin = 50_365

/// Decoder timestamp token for `seconds` into a decode window.
private func timestamp(_ seconds: Double) -> Int {
    timeTokenBegin + Int((seconds / 0.02).rounded())
}

private func segment(
    windowStart: Double,
    decoderSpan: (Double, Double),
    words: [(String, Float, Float)]
) -> TranscriptionSegment {
    TranscriptionSegment(
        seek: Int(windowStart * 16_000),
        start: words.first?.1 ?? 0,
        end: words.last?.2 ?? 0,
        text: words.map(\.0).joined(),
        tokens: [timestamp(decoderSpan.0)] + words.indices.map { 1_000 + $0 } + [timestamp(decoderSpan.1)],
        avgLogprob: -0.2,
        words: words.enumerated().map { index, word in
            WordTiming(word: word.0, tokens: [1_000 + index], start: word.1, end: word.2, probability: 0.9)
        }
    )
}

// Each whole-file result is one voice-activity chunk: it starts at `seekTime` and
// holds `inputAudioSeconds` of audio.
@Test func wholeFileChunkEndComesFromResultSeekAndAudioLength() {
    var timings = TranscriptionTimings()
    timings.inputAudioSeconds = 24.5
    let chunk = TranscriptionResult(text: "", segments: [], language: "en", timings: timings, seekTime: 90)
    let whole = TranscriptionResult(text: "", segments: [], language: "en", timings: timings)

    #expect(LocalTranscriptionService.chunkEnd(of: chunk) == 114.5)
    #expect(LocalTranscriptionService.chunkEnd(of: whole) == 24.5)
}

@Test func decoderEndIsLastTimestampTokenInsideItsWindow() throws {
    let decoded = segment(windowStart: 100, decoderSpan: (0, 29.98), words: [(" Thank", 125, 126.4), (" you.", 126.4, 127.8)])

    let end = try #require(LocalTranscriptionService.decoderEnd(of: decoded, timeTokenBegin: timeTokenBegin))
    #expect(abs(end - 129.98) < 0.001)
    #expect(LocalTranscriptionService.decoderEnd(of: TranscriptionSegment(tokens: [1_000]), timeTokenBegin: timeTokenBegin) == nil)
}

// A sliver window at the end of a chunk decoded as "Thank you." over its zero padding,
// with the words aligned into the next chunk's speech, never reaches the transcript.
@Test func wholeFileSeamFilterDropsTextWrittenIntoPadding() {
    let decoded = segment(windowStart: 100, decoderSpan: (0, 29.98), words: [(" Thank", 125, 126.4), (" you.", 126.4, 127.8)])

    #expect(LocalTranscriptionService.seamFilteredSegment(decoded, chunkEnd: 101.1, timeTokenBegin: timeTokenBegin) == nil)
}

// Without a tokenizer the decoder's timestamps cannot be read, so the words are clamped.
@Test func wholeFileSeamFilterClampsWithoutTimestampTokens() throws {
    let decoded = segment(windowStart: 100, decoderSpan: (0, 29.98), words: [(" Thank", 125, 126.4), (" you.", 126.4, 127.8)])

    let clamped = try #require(LocalTranscriptionService.seamFilteredSegment(decoded, chunkEnd: 101.1, timeTokenBegin: nil))
    #expect(clamped.text == " Thank you.")
    #expect(clamped.end <= 101.1)
}

// A real reply the decoder placed inside the chunk keeps its text, moved back from the padding.
@Test func wholeFileSeamFilterClampsRealReplyThatSlidPastChunk() throws {
    let decoded = segment(windowStart: 200, decoderSpan: (25.4, 25.6), words: [(" Yes.", 226.4, 226.9)])

    let clamped = try #require(LocalTranscriptionService.seamFilteredSegment(decoded, chunkEnd: 226, timeTokenBegin: timeTokenBegin))
    #expect(clamped.text == " Yes.")
    #expect(abs(Double(clamped.start) - 225.8) < 0.001)
    #expect(clamped.end == 226)
    #expect(clamped.words?.map(\.word) == [" Yes."])
    #expect(clamped.words?.first?.tokens == [1_000])
}

// A loop running on past the chunk loses its tail, and the segment text is rebuilt
// from the words that remain.
@Test func wholeFileSeamFilterRebuildsTextAfterTrimmingLoop() throws {
    let decoded = segment(
        windowStart: 300,
        decoderSpan: (0, 11),
        words: [
            (" so", 310, 310.2), (" I", 310.3, 310.4), (" mean", 310.4, 310.6), ("…I", 310.7, 310.8), (" mean", 310.8, 310.95),
            ("…I", 311.1, 311.4), (" mean", 311.4, 312.9), ("…I", 312.9, 314.2),
        ]
    )

    let trimmed = try #require(LocalTranscriptionService.seamFilteredSegment(decoded, chunkEnd: 311, timeTokenBegin: timeTokenBegin))
    #expect(trimmed.text == " so I mean…I mean")
    #expect(TranscriptSanitizer.clean(trimmed.text) == "so I mean…I mean")
    #expect(trimmed.words?.count == 5)
    #expect(trimmed.start == 310)
    #expect(trimmed.end == Float(310.95))
}

@Test func wholeFileSeamFilterReturnsSegmentsInsideTheirWindowUnchanged() {
    let decoded = segment(windowStart: 0, decoderSpan: (0, 2), words: [(" these", 0.4, 0.8), (" are", 0.8, 1.0), (" fine.", 1.0, 1.6)])

    #expect(LocalTranscriptionService.seamFilteredSegment(decoded, chunkEnd: 24, timeTokenBegin: timeTokenBegin) == decoded)
}

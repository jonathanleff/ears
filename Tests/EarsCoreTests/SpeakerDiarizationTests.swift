import Foundation
import Testing
@testable import EarsCore

// TS-55-1: Model cluster IDs become stable anonymous IDs in order of first appearance.
@Test func speakerIDsAreStableByFirstAppearance() {
    var registry = SpeakerIDRegistry()

    #expect(registry.canonicalID(for: "cluster-b") == "remote-1")
    #expect(registry.canonicalID(for: "cluster-a") == "remote-2")
    #expect(registry.canonicalID(for: "cluster-b") == "remote-1")
}

// TS-D5: The debug report preserves raw ranges and summarizes clusters in first-appearance order.
@Test func diarizationDiagnosticReportSummarizesObservedClusters() throws {
    let report = DiarizationDiagnosticReport(
        isAuthoritative: false,
        warning: "Offline diarization failed.",
        ranges: [
            DiarizationRange(speakerID: "remote-2", startOffset: 1, endOffset: 3, qualityScore: 0.8),
            DiarizationRange(speakerID: "remote-1", startOffset: 4, endOffset: 5, qualityScore: 0.6),
            DiarizationRange(speakerID: "remote-2", startOffset: 6, endOffset: 7, qualityScore: 1),
        ]
    )

    #expect(report.isAuthoritative == false)
    #expect(report.warning == "Offline diarization failed.")
    #expect(report.ranges.count == 3)
    #expect(report.speakers.map(\.speakerID) == ["remote-2", "remote-1"])
    #expect(report.speakers[0].rangeCount == 2)
    #expect(report.speakers[0].totalDuration == 3)
    #expect(report.speakers[0].firstOffset == 1)
    #expect(report.speakers[0].lastOffset == 7)
    #expect(abs(report.speakers[0].averageQuality - (2.6 / 3)) < 0.0001)

    let encoded = try JSONEncoder().encode(report)
    #expect(try JSONDecoder().decode(DiarizationDiagnosticReport.self, from: encoded) == report)
}

// TSK-71: Diagnostic reports round-trip stage timings and still decode without them.
@Test func diarizationDiagnosticReportRoundTripsOptionalTimings() throws {
    let timings = DiarizationTimingReport(
        audioDuration: 2700,
        inference: 40,
        embeddingWindowCount: 900,
        embeddingExtraction: 30,
        clustering: 0.4,
        clusterCount: 3,
        total: 71
    )
    let report = DiarizationDiagnosticReport(
        isAuthoritative: true,
        warning: nil,
        ranges: [DiarizationRange(speakerID: "remote-1", startOffset: 0, endOffset: 2, qualityScore: 1)],
        timings: timings
    )

    let encoded = try JSONEncoder().encode(report)
    let decoded = try JSONDecoder().decode(DiarizationDiagnosticReport.self, from: encoded)
    #expect(decoded == report)
    #expect(decoded.timings?.embeddingWindowCount == 900)
    #expect(abs((decoded.timings?.realTimeFactor ?? 0) - 71.0 / 2700.0) < 1e-9)

    let legacy = Data(#"{"isAuthoritative":false,"warning":"Offline diarization failed.","ranges":[],"speakers":[]}"#.utf8)
    let legacyReport = try JSONDecoder().decode(DiarizationDiagnosticReport.self, from: legacy)
    #expect(legacyReport.timings == nil)
    #expect(legacyReport.warning == "Offline diarization failed.")
}

// TS-55-2: Word timestamps split a Whisper segment at authoritative speaker changes.
@Test func diarizationAlignsWordsAndSplitsSpeakerTurns() {
    let segment = TranscriptSegment(
        source: .others,
        startOffset: 0,
        endOffset: 2,
        text: "Hello there",
        isFinal: true,
        words: [
            TranscriptWord(text: "Hello", startOffset: 0, endOffset: 0.9, probability: 0.95),
            TranscriptWord(text: " there", startOffset: 1.1, endOffset: 2, probability: 0.94),
        ]
    )
    let ranges = [
        DiarizationRange(speakerID: "remote-1", startOffset: 0, endOffset: 1, qualityScore: 0.9),
        DiarizationRange(speakerID: "remote-2", startOffset: 1, endOffset: 2, qualityScore: 0.85),
    ]

    let aligned = SpeakerAttributor.align([segment], to: ranges, tentative: false)

    #expect(aligned.count == 2)
    #expect(aligned.map(\.text) == ["Hello", "there"])
    #expect(aligned.map(\.speakerAssignment?.speakerID) == ["remote-1", "remote-2"])
    #expect(aligned.allSatisfy { $0.speakerAssignment?.confidence == .high })
    #expect(TranscriptFormatter.format(aligned) == "[00:00] Speaker 1: Hello\n[00:01] Speaker 2: there")
}

// TS-55-3: Competing speakers are retained as a visibly uncertain assignment.
@Test func overlappingSpeakerAssignmentIsLowConfidence() {
    let segment = TranscriptSegment(
        source: .others,
        startOffset: 0,
        endOffset: 1,
        text: "Right",
        isFinal: true,
        words: [TranscriptWord(text: "Right", startOffset: 0, endOffset: 1, probability: 0.9)]
    )
    let ranges = [
        DiarizationRange(speakerID: "remote-1", startOffset: 0, endOffset: 0.8, qualityScore: 0.9),
        DiarizationRange(speakerID: "remote-2", startOffset: 0.2, endOffset: 1, qualityScore: 0.9),
    ]

    let aligned = SpeakerAttributor.align([segment], to: ranges, tentative: false)

    #expect(aligned[0].speakerAssignment?.confidence == .low)
    #expect(aligned[0].speakerAssignment?.isOverlapping == true)
    #expect(TranscriptFormatter.format(aligned).contains("Speaker 1?:"))
}

// TS-55-4: A short uncovered interjection inherits only an agreeing nearby speaker.
// Inside one Whisper segment the inherited word carries no doubt.
@Test func uncoveredInterjectionBridgesAgreeingSpeakerTurns() {
    let segment = TranscriptSegment(
        source: .others,
        startOffset: 0,
        endOffset: 2.4,
        text: "Start yep continue",
        isFinal: true,
        words: [
            TranscriptWord(text: "Start", startOffset: 0, endOffset: 0.8, probability: 0.9),
            TranscriptWord(text: " yep", startOffset: 0.9, endOffset: 1.1, probability: 0.9),
            TranscriptWord(text: " continue", startOffset: 1.2, endOffset: 2.4, probability: 0.9),
        ]
    )
    let ranges = [
        DiarizationRange(speakerID: "remote-1", startOffset: 0, endOffset: 0.85, qualityScore: 0.9),
        DiarizationRange(speakerID: "remote-1", startOffset: 1.15, endOffset: 2.4, qualityScore: 0.9),
    ]

    let aligned = SpeakerAttributor.align([segment], to: ranges, tentative: false)

    #expect(aligned.count == 1)
    #expect(aligned[0].speakerAssignment?.speakerID == "remote-1")
    #expect(aligned[0].speakerAssignment?.confidence == .high)
    #expect(aligned[0].words.count == 3)
}

// TS-55-5: The microphone channel is never relabeled by remote diarization.
@Test func microphoneSegmentsRemainMe() {
    let segment = TranscriptSegment(
        source: .me,
        startOffset: 0,
        endOffset: 1,
        text: "Mine",
        isFinal: true,
        words: [TranscriptWord(text: "Mine", startOffset: 0, endOffset: 1, probability: 1)]
    )
    let ranges = [DiarizationRange(speakerID: "remote-1", startOffset: 0, endOffset: 1, qualityScore: 1)]

    let aligned = SpeakerAttributor.align([segment], to: ranges, tentative: false)

    #expect(aligned == [segment])
    #expect(TranscriptFormatter.format(aligned) == "[00:00] Me: Mine")
}

// TS-55-6: Older JSON remains readable without a migration rewrite.
@Test func legacySegmentsAndSessionsDecodeWithoutDiarizationMetadata() throws {
    let data = #"{"id":"00000000-0000-0000-0000-000000000001","startedAt":0,"status":"ready","segments":[{"id":"00000000-0000-0000-0000-000000000002","source":"others","startOffset":0,"endOffset":1,"text":"Legacy","isFinal":true}]}"#.data(using: .utf8)!
    let decoder = JSONDecoder()
    decoder.dateDecodingStrategy = .secondsSince1970

    let session = try decoder.decode(TranscriptSession.self, from: data)

    #expect(session.speakerNames.isEmpty)
    #expect(session.segments[0].words.isEmpty)
    #expect(session.segments[0].speakerAssignment == nil)
    #expect(TranscriptFormatter.format(session.segments) == "[00:00] Others: Legacy")
}

// TS-55-7: Tentative assignments are explicit even when model confidence is strong.
@Test func liveAssignmentsRemainTentative() {
    let segment = TranscriptSegment(source: .others, startOffset: 0, endOffset: 1, text: "Live", isFinal: false)
    let ranges = [DiarizationRange(speakerID: "remote-1", startOffset: 0, endOffset: 1, qualityScore: 1)]

    let aligned = SpeakerAttributor.align([segment], to: ranges, tentative: true)

    #expect(aligned[0].speakerAssignment?.isTentative == true)
}

// TS-55-15: Persisted live fallback assignments are always visibly low confidence.
@Test func fallbackAssignmentsAreForcedToLowConfidence() {
    let segment = TranscriptSegment(
        source: .others,
        startOffset: 0,
        endOffset: 1,
        text: "Fallback",
        isFinal: true,
        speakerAssignment: SpeakerAssignment(speakerID: "remote-1", confidence: .high, isTentative: true)
    )

    let lowered = SpeakerAttributor.markAssignmentsLowConfidence([segment])

    #expect(lowered[0].speakerAssignment?.speakerID == "remote-1")
    #expect(lowered[0].speakerAssignment?.confidence == .low)
}

// TS-55-20: Missing coverage can inherit across adjacent Whisper segment boundaries.
// Across a segment boundary the inherited word stays doubtful.
@Test func uncoveredWordBridgesAcrossTranscriptSegments() {
    let segments = [
        TranscriptSegment(
            source: .others,
            startOffset: 0,
            endOffset: 0.5,
            text: "Before",
            isFinal: true,
            words: [TranscriptWord(text: "Before", startOffset: 0, endOffset: 0.5, probability: 0.9)]
        ),
        TranscriptSegment(
            source: .others,
            startOffset: 0.6,
            endOffset: 0.8,
            text: "uh",
            isFinal: true,
            words: [TranscriptWord(text: "uh", startOffset: 0.6, endOffset: 0.8, probability: 0.8)]
        ),
        TranscriptSegment(
            source: .others,
            startOffset: 0.9,
            endOffset: 1.4,
            text: "After",
            isFinal: true,
            words: [TranscriptWord(text: "After", startOffset: 0.9, endOffset: 1.4, probability: 0.9)]
        ),
    ]
    let ranges = [
        DiarizationRange(speakerID: "remote-1", startOffset: 0, endOffset: 0.5, qualityScore: 0.9),
        DiarizationRange(speakerID: "remote-1", startOffset: 0.9, endOffset: 1.4, qualityScore: 0.9),
    ]

    let aligned = SpeakerAttributor.align(segments, to: ranges, tentative: false)

    #expect(aligned.count == 1)
    #expect(aligned[0].text == "Before uh After")
    #expect(aligned[0].speakerAssignment?.speakerID == "remote-1")
    #expect(aligned[0].speakerAssignment?.confidence == .low)
}

// The segment bridge also fills an uncovered segment that the nearest-range
// rule leaves unknown. Here Whisper stretched the words on either side over
// the pause, and the ranges cover only their far ends, so no range lies within
// reach of the middle segment.
@Test(arguments: [AudioSource.others, .me])
func uncoveredSegmentBridgesBetweenStretchedWordsOfOneSpeaker(source: AudioSource) {
    func segment(_ text: String, from start: TimeInterval, to end: TimeInterval) -> TranscriptSegment {
        TranscriptSegment(
            source: source,
            startOffset: start,
            endOffset: end,
            text: text,
            isFinal: true,
            words: [TranscriptWord(text: text, startOffset: start, endOffset: end, probability: 0.9)]
        )
    }
    let segments = [
        segment("Before", from: 0, to: 0.9),
        segment("uh", from: 1.5, to: 1.7),
        segment("After", from: 2.3, to: 3),
    ]
    let ranges = [
        // Ends 1.2 s before "uh".
        DiarizationRange(speakerID: "remote-1", startOffset: 0, endOffset: 0.3, qualityScore: 0.9),
        // Starts 1.1 s after it.
        DiarizationRange(speakerID: "remote-1", startOffset: 2.8, endOffset: 3, qualityScore: 0.9),
    ]

    let aligned = SpeakerAttributor.align(segments, tracks: [source: ranges])

    #expect(aligned.map(\.text) == ["Before uh After"])
    #expect(aligned.first?.speakerAssignment?.speakerID == "remote-1")
    #expect(aligned.first?.speakerAssignment?.confidence == .low)
    #expect(aligned.first?.speakerAssignment?.isUnknown == false)
}

// Inside one Whisper segment, bridgeUncoveredWords fills only a single
// uncovered word. A run of two between words of one speaker splits into a
// segment of its own, which the segment bridge fills with doubt.
@Test(arguments: [AudioSource.others, .me])
func uncoveredInteriorRunBridgesWithinItsSegment(source: AudioSource) {
    // Words at 10.0, 10.4, 10.8 and 11.2 s; "we did" runs 10.4-11.12 s.
    let line = spoken(source, "so we did it", at: 10)
    let ranges = [
        DiarizationRange(speakerID: "remote-1", startOffset: 9.9, endOffset: 10.35, qualityScore: 0.9),
        DiarizationRange(speakerID: "remote-1", startOffset: 11.15, endOffset: 11.6, qualityScore: 0.9),
    ]

    let aligned = SpeakerAttributor.align([line], tracks: [source: ranges])

    #expect(aligned.map(\.text) == ["so we did it"])
    #expect(aligned.first?.speakerAssignment?.speakerID == "remote-1")
    #expect(aligned.first?.speakerAssignment?.confidence == .low)
    #expect(aligned.first?.speakerAssignment?.isUnknown == false)
}

/// Words spoken one every `step` seconds, starting at `start`, with Whisper's leading spaces.
private func spokenWords(_ text: String, from start: TimeInterval, step: TimeInterval = 0.4) -> [TranscriptWord] {
    text.split(separator: " ").enumerated().map { index, word in
        TranscriptWord(
            text: (index == 0 ? "" : " ") + word,
            startOffset: start + Double(index) * step,
            endOffset: start + Double(index) * step + step * 0.8,
            probability: 0.9
        )
    }
}

private func spoken(_ source: AudioSource, _ text: String, at start: TimeInterval) -> TranscriptSegment {
    let words = spokenWords(text, from: start)
    return TranscriptSegment(
        source: source,
        startOffset: words.first!.startOffset,
        endOffset: words.last!.endOffset,
        text: text,
        isFinal: true,
        words: words
    )
}

// Whisper's word edges spill into the silence the diarizer leaves uncovered. A
// long line from one speaker whose first and last words, and a word at a breath
// between two of that speaker's ranges, are only partly covered is not doubtful.
@Test(arguments: [AudioSource.others, .me])
func partlyCoveredWordsOfOneSpeakerAreNotDoubtful(source: AudioSource) {
    // Words at 10.0, 10.4, ... 15.2 s, each 0.32 s long.
    let line = spoken(source, "so the plan for next week is to finish the draft and send it", at: 10)
    let ranges = [
        // Covers 31% of the first word and 31% of the seventh.
        DiarizationRange(speakerID: "remote-1", startOffset: 10.22, endOffset: 12.5, qualityScore: 0.9),
        // Covers the seventh word's other 31%, and 41% of the last word.
        DiarizationRange(speakerID: "remote-1", startOffset: 12.62, endOffset: 15.33, qualityScore: 0.9),
    ]

    let aligned = SpeakerAttributor.align([line], tracks: [source: ranges])

    #expect(aligned.count == 1)
    #expect(aligned[0].words.count == 14)
    #expect(aligned[0].speakerAssignment?.speakerID == "remote-1")
    #expect(aligned[0].speakerAssignment?.confidence == .high)
    #expect(TranscriptFormatter.displayName(for: aligned[0], diarizationEnabled: true, diarizedSources: [source])
        == "Speaker 1")
}

// Doubt is another speaker competing for a word. A rival range that claims
// nearly as much of the last word as the line's own speaker flags the line; one
// that only grazes the word does not.
@Test func wordClaimedByTwoSpeakersIsDoubtfulButAGrazingRivalIsNot() {
    // Words at 20.0, 20.4, ... 21.6 s; the last runs 21.6-21.92 s.
    let line = spoken(.others, "we can start on monday", at: 20)
    let reply = spoken(.others, "sounds fine", at: 22.2)
    let own = DiarizationRange(speakerID: "remote-1", startOffset: 19.9, endOffset: 21.78, qualityScore: 0.9)

    func aligned(replyStartingAt start: TimeInterval) -> [TranscriptSegment] {
        let rival = DiarizationRange(speakerID: "remote-2", startOffset: start, endOffset: 23, qualityScore: 0.9)
        return SpeakerAttributor.align([line, reply], to: [own, rival], tentative: false)
    }

    // Speaker 1 covers 0.18 s of the last word and Speaker 2 0.17 s.
    let contested = aligned(replyStartingAt: 21.75)
    #expect(contested.map(\.speakerAssignment?.speakerID) == ["remote-1", "remote-2"])
    #expect(contested[0].speakerAssignment?.confidence == .low)
    #expect(contested[0].speakerAssignment?.isOverlapping == true)
    #expect(contested[1].speakerAssignment?.confidence == .high)
    #expect(TranscriptFormatter.format(contested)
        == "[00:20] Speaker 1?: we can start on monday\n[00:22] Speaker 2: sounds fine")

    // Speaker 2 covers only 0.04 s of it.
    let grazing = aligned(replyStartingAt: 21.88)
    #expect(grazing.map(\.speakerAssignment?.speakerID) == ["remote-1", "remote-2"])
    #expect(grazing[0].speakerAssignment?.confidence == .high)
    #expect(TranscriptFormatter.format(grazing)
        == "[00:20] Speaker 1: we can start on monday\n[00:22] Speaker 2: sounds fine")
}

// A room microphone's coverage gap can be real diarizer doubt, so a microphone
// word its speaker barely touches stays doubtful. The same timing on system
// audio, where uncovered time is silence, is not.
@Test func barelyCoveredMicrophoneWordStaysDoubtful() {
    // "okay" runs 30.0-30.32 s; the range covers its last 0.02 s (6%).
    let ranges = [DiarizationRange(speakerID: "remote-1", startOffset: 30.3, endOffset: 31.5, qualityScore: 0.9)]

    let aligned = SpeakerAttributor.align(
        [spoken(.me, "okay", at: 30), spoken(.others, "okay", at: 30)],
        tracks: [.me: ranges, .others: ranges]
    )

    let microphone = aligned.first { $0.source == .me }
    let system = aligned.first { $0.source == .others }
    #expect(microphone?.speakerAssignment?.speakerID == "remote-1")
    #expect(microphone?.speakerAssignment?.confidence == .low)
    #expect(system?.speakerAssignment?.speakerID == "remote-1")
    #expect(system?.speakerAssignment?.confidence == .high)
}

// Whisper often opens a segment a word before the diarizer's range. The
// uncovered first word joins the rest of its segment instead of standing alone
// as "Unknown Speaker?", and the line stays doubtful because no range covers it.
@Test(arguments: [AudioSource.others, .me])
func uncoveredFirstWordJoinsItsSegmentWithDoubt(source: AudioSource) {
    let answer = spoken(source, "sure", at: 10)
    // Words at 11.0, 11.4, 11.8 and 12.2 s; the first runs 11.0-11.32 s.
    let line = spoken(source, "then we ship friday", at: 11)
    let ranges = [
        DiarizationRange(speakerID: "remote-2", startOffset: 9.9, endOffset: 10.4, qualityScore: 0.9),
        DiarizationRange(speakerID: "remote-1", startOffset: 11.35, endOffset: 12.6, qualityScore: 0.9),
    ]

    let aligned = SpeakerAttributor.align([answer, line], tracks: [source: ranges])

    #expect(aligned.map(\.text) == ["sure", "then we ship friday"])
    #expect(aligned.map(\.speakerAssignment?.speakerID) == ["remote-2", "remote-1"])
    #expect(aligned.map(\.speakerAssignment?.confidence) == [.high, .low])
    #expect(aligned[1].speakerAssignment?.isUnknown == false)
}

// The same for a segment Whisper closes a word after the diarizer's range.
@Test(arguments: [AudioSource.others, .me])
func uncoveredLastWordJoinsItsSegmentWithDoubt(source: AudioSource) {
    // Words at 10.0, 10.4, 10.8 and 11.2 s; the last runs 11.2-11.52 s.
    let line = spoken(source, "we can ship it", at: 10)
    let reply = spoken(source, "great", at: 12)
    let ranges = [
        DiarizationRange(speakerID: "remote-1", startOffset: 9.9, endOffset: 11.15, qualityScore: 0.9),
        DiarizationRange(speakerID: "remote-2", startOffset: 11.9, endOffset: 12.5, qualityScore: 0.9),
    ]

    let aligned = SpeakerAttributor.align([line, reply], tracks: [source: ranges])

    #expect(aligned.map(\.text) == ["we can ship it", "great"])
    #expect(aligned.map(\.speakerAssignment?.speakerID) == ["remote-1", "remote-2"])
    #expect(aligned.map(\.speakerAssignment?.confidence) == [.low, .high])
    #expect(aligned[0].speakerAssignment?.isUnknown == false)
}

// Only an uncovered run at an edge joins its neighbour. One between two
// different speakers could belong to either and stays unknown.
@Test func uncoveredRunBetweenTwoSpeakersStaysUnknownWhileEdgesJoin() {
    // Words at 10.0, 10.4, ... 12.0 s, each 0.32 s long.
    let line = spoken(.others, "um sounds good but you decide", at: 10)
    let ranges = [
        // Covers "sounds good"; "um" before it and "but" after it are uncovered.
        DiarizationRange(speakerID: "remote-1", startOffset: 10.35, endOffset: 11.15, qualityScore: 0.9),
        // Covers "you"; "decide" after it is uncovered.
        DiarizationRange(speakerID: "remote-2", startOffset: 11.55, endOffset: 11.95, qualityScore: 0.9),
    ]

    let aligned = SpeakerAttributor.align([line], to: ranges, tentative: false)

    #expect(aligned.map(\.text) == ["um sounds good", "but", "you decide"])
    #expect(aligned.map(\.speakerAssignment?.speakerID) == ["remote-1", nil, "remote-2"])
    #expect(aligned.map(\.speakerAssignment?.isUnknown) == [false, true, false])
    #expect(aligned.map(\.speakerAssignment?.confidence) == [.low, .low, .low])
}

// An uncovered edge run longer than a second is not a word Whisper started early.
@Test func longUncoveredEdgeRunStaysUnknown() {
    // Words at 10.0, 10.4, ... 11.6 s; the first three run 10.0-11.12 s.
    let line = spoken(.others, "one two three four five", at: 10)
    let ranges = [DiarizationRange(speakerID: "remote-1", startOffset: 11.15, endOffset: 12, qualityScore: 0.9)]

    let aligned = SpeakerAttributor.align([line], to: ranges, tentative: false)

    #expect(aligned.map(\.text) == ["one two three", "four five"])
    #expect(aligned.map(\.speakerAssignment?.speakerID) == [nil, "remote-1"])
    #expect(aligned[0].speakerAssignment?.isUnknown == true)
    #expect(aligned[1].speakerAssignment?.confidence == .high)
}

// Nor is an edge word more than a second away from the rest of its segment.
@Test func uncoveredEdgeWordFarFromItsSegmentStaysUnknown() {
    let segment = TranscriptSegment(
        source: .others,
        startOffset: 10,
        endOffset: 12.6,
        text: "well we start",
        isFinal: true,
        words: [
            TranscriptWord(text: "well", startOffset: 10, endOffset: 10.3, probability: 0.9),
            TranscriptWord(text: " we", startOffset: 11.5, endOffset: 11.9, probability: 0.9),
            TranscriptWord(text: " start", startOffset: 12, endOffset: 12.6, probability: 0.9),
        ]
    )
    let ranges = [DiarizationRange(speakerID: "remote-1", startOffset: 11.4, endOffset: 12.7, qualityScore: 0.9)]

    let aligned = SpeakerAttributor.align([segment], to: ranges, tentative: false)

    #expect(aligned.map(\.text) == ["well", "we start"])
    #expect(aligned.map(\.speakerAssignment?.speakerID) == [nil, "remote-1"])
    #expect(aligned[0].speakerAssignment?.isUnknown == true)
}

// An edge word joins its segment only when its segment's speaker is also the
// clearly nearest range. A backchannel Whisper appended to another speaker's
// line, right before the backchannel speaker's range, stays unknown instead of
// joining that line, and so does an edge word another speaker's range is about
// as near. The covered words keep their confidence.
@Test(arguments: [AudioSource.others, .me])
func uncoveredEdgeWordNearAnotherSpeakerStaysUnknown(source: AudioSource) {
    // Words at 10.0, 10.4, ... 11.6 s; "yeah" runs 11.6-11.92 s.
    let backchannel = spoken(source, "we can ship it yeah", at: 10)
    let backchannelRanges = [
        // Ends 0.35 s before "yeah".
        DiarizationRange(speakerID: "remote-1", startOffset: 9.9, endOffset: 11.25, qualityScore: 0.9),
        // Starts 0.01 s after it.
        DiarizationRange(speakerID: "remote-2", startOffset: 11.93, endOffset: 12.4, qualityScore: 0.9),
    ]

    let appended = SpeakerAttributor.align([backchannel], tracks: [source: backchannelRanges])

    #expect(appended.map(\.text) == ["we can ship it", "yeah"])
    #expect(appended.map(\.speakerAssignment?.speakerID) == ["remote-1", nil])
    #expect(appended.map(\.speakerAssignment?.confidence) == [.high, .low])
    #expect(appended.map(\.speakerAssignment?.isUnknown) == [false, true])

    // Words at 20.0, 20.4 and 20.8 s; "so" runs 20.0-20.32 s.
    let opening = spoken(source, "so we go", at: 20)
    let openingRanges = [
        // Ends 0.1 s before "so".
        DiarizationRange(speakerID: "remote-2", startOffset: 19, endOffset: 19.9, qualityScore: 0.9),
        // Starts 0.08 s after it and covers the rest of the segment.
        DiarizationRange(speakerID: "remote-1", startOffset: 20.4, endOffset: 21.2, qualityScore: 0.9),
    ]

    let contested = SpeakerAttributor.align([opening], tracks: [source: openingRanges])

    #expect(contested.map(\.text) == ["so", "we go"])
    #expect(contested.map(\.speakerAssignment?.speakerID) == [nil, "remote-1"])
    #expect(contested.map(\.speakerAssignment?.isUnknown) == [true, false])
    #expect(contested[1].speakerAssignment?.confidence == .high)
}

// Absorption changes only uncovered words. An edge word another speaker covers
// keeps that speaker, and takes the uncovered word before it.
@Test func coveredEdgeWordKeepsItsSpeaker() {
    // Words at 10.0, 10.4, ... 11.6 s, each 0.32 s long.
    let line = spoken(.others, "um yes we can go", at: 10)
    let ranges = [
        DiarizationRange(speakerID: "remote-2", startOffset: 10.38, endOffset: 10.75, qualityScore: 0.9),
        DiarizationRange(speakerID: "remote-1", startOffset: 10.78, endOffset: 12, qualityScore: 0.9),
    ]

    let aligned = SpeakerAttributor.align([line], to: ranges, tentative: false)

    #expect(aligned.map(\.text) == ["um yes", "we can go"])
    #expect(aligned.map(\.speakerAssignment?.speakerID) == ["remote-2", "remote-1"])
    #expect(aligned.map(\.speakerAssignment?.confidence) == [.low, .high])
}

// A short Whisper segment that no range touches takes the speaker whose range
// is clearly nearest, with doubt.
@Test(arguments: [AudioSource.others, .me])
func untouchedSegmentTakesTheClearlyNearestSpeaker(source: AudioSource) {
    // Runs 20.0-20.32 s.
    let aside = spoken(source, "mhm", at: 20)
    let ranges = [
        // Ends 0.8 s before the segment.
        DiarizationRange(speakerID: "remote-1", startOffset: 17, endOffset: 19.2, qualityScore: 0.9),
        // Starts 0.18 s after it.
        DiarizationRange(speakerID: "remote-2", startOffset: 20.5, endOffset: 22, qualityScore: 0.9),
    ]

    let aligned = SpeakerAttributor.align([aside], tracks: [source: ranges])

    #expect(aligned.count == 1)
    #expect(aligned[0].speakerAssignment?.speakerID == "remote-2")
    #expect(aligned[0].speakerAssignment?.confidence == .low)
    #expect(aligned[0].speakerAssignment?.isUnknown == false)
}

// Two speakers' ranges about as near, or no range within a second, leave it unknown.
@Test func untouchedSegmentStaysUnknownWithoutAClearlyNearestSpeaker() {
    // Runs 20.0-20.32 s.
    let aside = spoken(.others, "mhm", at: 20)
    func assignment(_ ranges: [DiarizationRange]) -> SpeakerAssignment? {
        SpeakerAttributor.align([aside], to: ranges, tentative: false).first?.speakerAssignment
    }

    // 0.2 s and 0.3 s away.
    let contested = assignment([
        DiarizationRange(speakerID: "remote-1", startOffset: 18, endOffset: 19.8, qualityScore: 0.9),
        DiarizationRange(speakerID: "remote-2", startOffset: 20.62, endOffset: 22, qualityScore: 0.9),
    ])
    #expect(contested?.speakerID == nil)
    #expect(contested?.isUnknown == true)

    // 1.2 s away.
    let distant = assignment([
        DiarizationRange(speakerID: "remote-2", startOffset: 21.52, endOffset: 23, qualityScore: 0.9),
    ])
    #expect(distant?.speakerID == nil)
    #expect(distant?.isUnknown == true)
}

// Only a short segment takes the nearest speaker. A longer one the diarizer
// found no speech under stays unknown, with or without word timings, instead
// of joining the previous speaker's line.
@Test(arguments: [AudioSource.others, .me])
func longUntouchedSegmentStaysUnknown(source: AudioSource) {
    // Words at 17.0, 17.4, ... 19.0 s.
    let line = spoken(source, "that is all from me today", at: 17)
    // Words at 20.0, 20.4, ... 24.4 s; the segment runs 20.0-24.72 s.
    let long = spoken(source, "one two three four five six seven eight nine ten eleven twelve", at: 20)
    let ranges = [
        // Ends 0.5 s before the long segment.
        DiarizationRange(speakerID: "remote-1", startOffset: 16.9, endOffset: 19.5, qualityScore: 0.9),
        DiarizationRange(speakerID: "remote-2", startOffset: 30, endOffset: 32, qualityScore: 0.9),
    ]

    let timed = SpeakerAttributor.align([line, long], tracks: [source: ranges])

    #expect(timed.map(\.text) == [line.text, long.text])
    #expect(timed.map(\.speakerAssignment?.speakerID) == ["remote-1", nil])
    #expect(timed.map(\.speakerAssignment?.isUnknown) == [false, true])
    #expect(timed[0].speakerAssignment?.confidence == .high)

    // Without word timings the segment is one 8 s span.
    let untimed = TranscriptSegment(
        source: source,
        startOffset: 20,
        endOffset: 28,
        text: "and then a few more words",
        isFinal: true
    )

    let legacy = SpeakerAttributor.align([line, untimed], tracks: [source: ranges])

    #expect(legacy.map(\.text) == [line.text, untimed.text])
    #expect(legacy.map(\.speakerAssignment?.speakerID) == ["remote-1", nil])
    #expect(legacy.map(\.speakerAssignment?.isUnknown) == [false, true])
}

/// A Whisper segment of words with the given start and end times.
private func timed(_ source: AudioSource, _ words: [(text: String, start: TimeInterval, end: TimeInterval)]) -> TranscriptSegment {
    let timedWords = words.enumerated().map { index, word in
        TranscriptWord(
            text: (index == 0 ? "" : " ") + word.text,
            startOffset: word.start,
            endOffset: word.end,
            probability: 0.9
        )
    }
    return TranscriptSegment(
        source: source,
        startOffset: timedWords.first!.startOffset,
        endOffset: timedWords.last!.endOffset,
        text: words.map { $0.text }.joined(separator: " "),
        isFinal: true,
        words: timedWords
    )
}

// The limits of the rules for uncovered words hold on both sides: a case just
// under each one takes the speaker and a case just over it stays unknown.

// `edgeRunSpan`: an uncovered edge run of 0.9 s joins its segment; one of 1.1 s does not.
@Test(arguments: [AudioSource.others, .me])
func uncoveredEdgeRunJoinsItsSegmentUpToEdgeRunSpan(source: AudioSource) {
    // The run ends 0.2 s before "we", 0.15 s before the range.
    func aligned(runStart: TimeInterval) -> [TranscriptSegment] {
        let line = timed(source, [
            ("um", runStart, 10.5), ("well", 10.6, 11), ("we", 11.2, 11.6), ("go", 11.7, 12.4),
        ])
        let ranges = [DiarizationRange(speakerID: "remote-1", startOffset: 11.15, endOffset: 12.5, qualityScore: 0.9)]
        return SpeakerAttributor.align([line], tracks: [source: ranges])
    }

    let short = aligned(runStart: 10.1)
    #expect(short.map(\.text) == ["um well we go"])
    #expect(short.map(\.speakerAssignment?.speakerID) == ["remote-1"])
    #expect(short.map(\.speakerAssignment?.confidence) == [.low])

    let long = aligned(runStart: 9.9)
    #expect(long.map(\.text) == ["um well", "we go"])
    #expect(long.map(\.speakerAssignment?.speakerID) == [nil, "remote-1"])
    #expect(long.map(\.speakerAssignment?.isUnknown) == [true, false])
}

// `edgeRunGap`: an uncovered edge word 0.9 s before the rest of its segment
// joins it; one 1.1 s before does not.
@Test(arguments: [AudioSource.others, .me])
func uncoveredEdgeWordJoinsItsSegmentUpToEdgeRunGap(source: AudioSource) {
    func aligned(wordStart: TimeInterval) -> [TranscriptSegment] {
        let line = timed(source, [("well", wordStart, wordStart + 0.3), ("we", 11.2, 11.5), ("start", 11.6, 12.2)])
        let ranges = [DiarizationRange(speakerID: "remote-1", startOffset: 11.15, endOffset: 12.3, qualityScore: 0.9)]
        return SpeakerAttributor.align([line], tracks: [source: ranges])
    }

    let near = aligned(wordStart: 10)
    #expect(near.map(\.text) == ["well we start"])
    #expect(near.map(\.speakerAssignment?.speakerID) == ["remote-1"])
    #expect(near.map(\.speakerAssignment?.confidence) == [.low])

    let far = aligned(wordStart: 9.8)
    #expect(far.map(\.text) == ["well", "we start"])
    #expect(far.map(\.speakerAssignment?.speakerID) == [nil, "remote-1"])
    #expect(far.map(\.speakerAssignment?.isUnknown) == [true, false])
}

// `nearestRangeReach`: a segment no range touches takes the speaker of a range
// 0.9 s away, not of one 1.1 s away.
@Test(arguments: [AudioSource.others, .me])
func untouchedSegmentTakesTheNearestSpeakerUpToNearestRangeReach(source: AudioSource) {
    // Runs 20.0-20.32 s.
    let aside = spoken(source, "mhm", at: 20)
    func assignment(rangeEnd: TimeInterval) -> SpeakerAssignment? {
        let ranges = [DiarizationRange(speakerID: "remote-1", startOffset: 17, endOffset: rangeEnd, qualityScore: 0.9)]
        return SpeakerAttributor.align([aside], tracks: [source: ranges]).first?.speakerAssignment
    }

    let near = assignment(rangeEnd: 19.1)
    #expect(near?.speakerID == "remote-1")
    #expect(near?.confidence == .low)

    let far = assignment(rangeEnd: 18.9)
    #expect(far?.speakerID == nil)
    #expect(far?.isUnknown == true)
}

// `nearestRangeSpan`: a segment of 0.9 s that no range touches takes the
// nearest speaker; one of 1.1 s does not.
@Test(arguments: [AudioSource.others, .me])
func untouchedSegmentTakesTheNearestSpeakerUpToNearestRangeSpan(source: AudioSource) {
    // The range ends 0.2 s before the segment.
    let ranges = [DiarizationRange(speakerID: "remote-1", startOffset: 16, endOffset: 19.8, qualityScore: 0.9)]
    func assignment(secondWordEnd: TimeInterval) -> SpeakerAssignment? {
        let line = timed(source, [("not", 20, 20.4), ("yet", 20.5, secondWordEnd)])
        return SpeakerAttributor.align([line], tracks: [source: ranges]).first?.speakerAssignment
    }

    let short = assignment(secondWordEnd: 20.9)
    #expect(short?.speakerID == "remote-1")
    #expect(short?.confidence == .low)

    let long = assignment(secondWordEnd: 21.1)
    #expect(long?.speakerID == nil)
    #expect(long?.isUnknown == true)
}

// `nearestRangeMargin`: with another speaker's range 0.35 s farther the
// nearest speaker takes the segment; 0.25 s farther, it stays unknown.
@Test(arguments: [AudioSource.others, .me])
func untouchedSegmentNeedsTheNearestRangeCloserByNearestRangeMargin(source: AudioSource) {
    // Runs 20.0-20.32 s.
    let aside = spoken(source, "mhm", at: 20)
    func assignment(rivalStart: TimeInterval) -> SpeakerAssignment? {
        let ranges = [
            // Ends 0.1 s before the segment.
            DiarizationRange(speakerID: "remote-1", startOffset: 18, endOffset: 19.9, qualityScore: 0.9),
            DiarizationRange(speakerID: "remote-2", startOffset: rivalStart, endOffset: 22, qualityScore: 0.9),
        ]
        return SpeakerAttributor.align([aside], tracks: [source: ranges]).first?.speakerAssignment
    }

    // 0.45 s after the segment.
    let clear = assignment(rivalStart: 20.77)
    #expect(clear?.speakerID == "remote-1")
    #expect(clear?.confidence == .low)

    // 0.35 s after it.
    let close = assignment(rivalStart: 20.67)
    #expect(close?.speakerID == nil)
    #expect(close?.isUnknown == true)
}

/// A microphone line whose last word, "okay" (21.2-21.52 s), no range covers,
/// and a one-word segment, "mhm" (23.0-23.32 s), that no range touches. The
/// local voice's ranges end 0.15 s before "okay" and 0.2 s before "mhm".
private func microphoneLineAndAside(
    foreignSpeech: SpeakerAttributor.ForeignSpeech
) -> [TranscriptSegment] {
    let line = spoken(.me, "does that work okay", at: 20)
    let aside = spoken(.me, "mhm", at: 23)
    let ranges = [
        DiarizationRange(speakerID: "me", startOffset: 19.9, endOffset: 21.05, qualityScore: 0.9),
        DiarizationRange(speakerID: "me", startOffset: 22, endOffset: 22.8, qualityScore: 0.9),
    ]
    return SpeakerAttributor.align([line, aside], tracks: [.me: ranges], foreignSpeech: [.me: foreignSpeech])
}

// A microphone speaker dropped as echo still competes for the words beside
// its ranges. An uncovered word an echo range is nearer to than the local
// voice's range stays unknown, and a segment nearest an echo range never takes
// the echo speaker. Echo ranges far away change nothing.
@Test func uncoveredMicrophoneWordsNearAForeignRangeStayUnknown() {
    let near = microphoneLineAndAside(foreignSpeech: SpeakerAttributor.ForeignSpeech(ranges: [
        // Covers the start of "okay".
        DiarizationRange(speakerID: "echo", startOffset: 21.15, endOffset: 21.34, qualityScore: 0.9),
        // Starts 0.08 s after "mhm".
        DiarizationRange(speakerID: "echo", startOffset: 23.4, endOffset: 24, qualityScore: 0.9),
    ]))

    #expect(near.map(\.text) == ["does that work", "okay", "mhm"])
    #expect(near.map(\.speakerAssignment?.speakerID) == ["me", nil, nil])
    #expect(near.map(\.speakerAssignment?.isUnknown) == [false, true, true])
    #expect(near[0].speakerAssignment?.confidence == .high)

    let far = microphoneLineAndAside(foreignSpeech: SpeakerAttributor.ForeignSpeech(ranges: [
        DiarizationRange(speakerID: "echo", startOffset: 5, endOffset: 8, qualityScore: 0.9),
    ]))

    #expect(far.map(\.text) == ["does that work okay", "mhm"])
    #expect(far.map(\.speakerAssignment?.speakerID) == ["me", "me"])
    #expect(far.map(\.speakerAssignment?.confidence) == [.low, .low])
}

// On a call where the microphone picked up the speakers, an uncovered
// microphone word heard while the system track carried speech may be a remote
// reply, so it stays unknown however near the local voice's range is. A covered
// word at the same time keeps its speaker, and outside system speech the
// uncovered words join the local voice as before.
@Test func uncoveredMicrophoneWordsHeardDuringForeignSpeechStayUnknown() {
    let heard = microphoneLineAndAside(foreignSpeech: SpeakerAttributor.ForeignSpeech(spans: [
        // A remote "okay" 0.3 s earlier on system audio, shifted and padded.
        20.9...21.82,
        22.7...23.62,
    ]))

    #expect(heard.map(\.text) == ["does that work", "okay", "mhm"])
    #expect(heard.map(\.speakerAssignment?.speakerID) == ["me", nil, nil])
    #expect(heard.map(\.speakerAssignment?.isUnknown) == [false, true, true])
    // "work" (20.8-21.12 s) is covered and falls in the first span.
    #expect(heard[0].speakerAssignment?.confidence == .high)

    let silent = microphoneLineAndAside(foreignSpeech: SpeakerAttributor.ForeignSpeech(spans: [5...8]))

    #expect(silent.map(\.text) == ["does that work okay", "mhm"])
    #expect(silent.map(\.speakerAssignment?.speakerID) == ["me", "me"])
    #expect(silent.map(\.speakerAssignment?.confidence) == [.low, .low])
}

// An automatic session absorbs edge words on both tracks. The microphone's
// sole voice reads "Me?" instead of "Unknown Speaker?", and absorbed words on
// a track whose diarization was not authoritative stay tentative.
@Test func automaticAttributionAbsorbsEdgeWordsOnBothTracks() {
    // Words at 0.0 ... 1.2 s; "um" runs 0.0-0.32 s.
    let remote = spoken(.others, "um where are we", at: 0)
    // Words at 3.0, 3.4 and 3.8 s; "now" runs 3.8-4.12 s.
    let me = spoken(.me, "nearly done now", at: 3)

    let outcome = SessionSpeakerAttribution.attribute(
        [remote, me],
        tracks: [
            .others: TrackDiarization(
                ranges: [DiarizationRange(speakerID: "a", startOffset: 0.35, endOffset: 1.6, qualityScore: 0.9)],
                isAuthoritative: true
            ),
            .me: TrackDiarization(
                ranges: [DiarizationRange(speakerID: "b", startOffset: 2.9, endOffset: 3.75, qualityScore: 0.9)],
                isAuthoritative: false
            ),
        ],
        topology: .automatic
    )

    #expect(outcome.segments.map(\.text) == ["um where are we", "nearly done now"])
    #expect(outcome.segments.map(\.speakerAssignment?.speakerID) == ["remote-1", "me"])
    #expect(outcome.segments.map(\.speakerAssignment?.confidence) == [.low, .low])
    #expect(outcome.segments.map(\.speakerAssignment?.isUnknown) == [false, false])
    #expect(outcome.segments.map(\.speakerAssignment?.isTentative) == [false, true])
    #expect(TranscriptFormatter.format(outcome.segments, diarizedSources: [.others, .me]) == """
    [00:00] Speaker 1?: um where are we
    [00:03] Me?: nearly done now
    """)
}

// TS-55-25: Uncovered audio amid valid ranges is explicitly unknown, not generic Others.
@Test func uncoveredWordWithDisagreeingNeighborsIsUnknown() {
    let segment = TranscriptSegment(
        source: .others,
        startOffset: 0,
        endOffset: 3,
        text: "One mystery two",
        isFinal: true,
        words: [
            TranscriptWord(text: "One", startOffset: 0, endOffset: 0.8, probability: 0.9),
            TranscriptWord(text: " mystery", startOffset: 1.1, endOffset: 1.8, probability: 0.8),
            TranscriptWord(text: " two", startOffset: 2.1, endOffset: 3, probability: 0.9),
        ]
    )
    let ranges = [
        DiarizationRange(speakerID: "remote-1", startOffset: 0, endOffset: 0.9, qualityScore: 0.9),
        DiarizationRange(speakerID: "remote-2", startOffset: 2, endOffset: 3, qualityScore: 0.9),
    ]

    let aligned = SpeakerAttributor.align([segment], to: ranges, tentative: false)

    #expect(aligned[1].speakerAssignment?.isUnknown == true)
    #expect(TranscriptFormatter.displayName(for: aligned[1]) == "Unknown Speaker?")
}

// TS-55-26: Total diarization failure retains the channel-level Others fallback.
@Test func noDiarizationRangesUseOthersFallback() {
    let segment = TranscriptSegment(source: .others, startOffset: 0, endOffset: 1, text: "Fallback", isFinal: true)

    let aligned = SpeakerAttributor.align([segment], to: [], tentative: true)

    #expect(aligned[0].speakerAssignment?.isUnknown == false)
    #expect(TranscriptFormatter.displayName(for: aligned[0]) == "Others?")
}

// TS-55-30: Long uncovered spans are never treated as short inherited interjections.
@Test func longUncoveredWordDoesNotInheritSpeaker() {
    let segment = TranscriptSegment(
        source: .others,
        startOffset: 0,
        endOffset: 11,
        text: "Before long gap after",
        isFinal: true,
        words: [
            TranscriptWord(text: "Before", startOffset: 0, endOffset: 0.9, probability: 0.9),
            TranscriptWord(text: " long gap", startOffset: 1, endOffset: 10, probability: 0.5),
            TranscriptWord(text: " after", startOffset: 10.1, endOffset: 11, probability: 0.9),
        ]
    )
    let ranges = [
        DiarizationRange(speakerID: "remote-1", startOffset: 0, endOffset: 0.9, qualityScore: 0.9),
        DiarizationRange(speakerID: "remote-1", startOffset: 10.1, endOffset: 11, qualityScore: 0.9),
    ]

    let aligned = SpeakerAttributor.align([segment], to: ranges, tentative: false)

    #expect(aligned.count == 3)
    #expect(aligned[1].speakerAssignment?.isUnknown == true)
}

// TSK-207: Sessions saved before capture topology existed decode as remote calls, unchanged.
@Test func legacySessionsDecodeAsRemoteCalls() throws {
    let data = #"{"id":"00000000-0000-0000-0000-000000000001","startedAt":0,"status":"ready","segments":[{"id":"00000000-0000-0000-0000-000000000002","source":"others","startOffset":0,"endOffset":1,"text":"Legacy","isFinal":true,"speakerAssignment":{"speakerID":"remote-1","confidence":"high"}},{"id":"00000000-0000-0000-0000-000000000003","source":"me","startOffset":2,"endOffset":3,"text":"Mine","isFinal":true}]}"#.data(using: .utf8)!
    let decoder = JSONDecoder()
    decoder.dateDecodingStrategy = .secondsSince1970

    let session = try decoder.decode(TranscriptSession.self, from: data)

    #expect(session.captureTopology == .remoteCall)
    #expect(session.expectedSpeakerCount == nil)
    #expect(session.diarizationEnabled)
    #expect(TranscriptFormatter.format(session) == "[00:00] Speaker 1: Legacy\n[00:02] Me: Mine")
}

// TSK-207: Topology and speaker count survive a save/load round trip.
@Test func inPersonSessionRoundTripsTopologyAndSpeakerCount() throws {
    let session = TranscriptSession(
        status: .ready,
        captureTopology: .inPerson,
        expectedSpeakerCount: 5
    )
    let encoder = JSONEncoder()
    encoder.dateEncodingStrategy = .secondsSince1970
    let decoder = JSONDecoder()
    decoder.dateDecodingStrategy = .secondsSince1970

    let decoded = try decoder.decode(TranscriptSession.self, from: try encoder.encode(session))

    #expect(decoded.captureTopology == .inPerson)
    #expect(decoded.expectedSpeakerCount == 5)
    #expect(TranscriptSession(status: .ready).captureTopology == .remoteCall)
}

// TSK-207: An in-person session without the explicit flag infers speaker labels from its microphone segments.
@Test func inPersonDecodeInfersDiarizationEnabledFromMicrophoneSegments() throws {
    let data = #"{"id":"00000000-0000-0000-0000-000000000001","startedAt":0,"status":"ready","captureTopology":"inPerson","segments":[{"id":"00000000-0000-0000-0000-000000000002","source":"me","startOffset":0,"endOffset":1,"text":"Room","isFinal":true,"speakerAssignment":{"speakerID":"remote-1","confidence":"high"}}]}"#.data(using: .utf8)!
    let decoder = JSONDecoder()
    decoder.dateDecodingStrategy = .secondsSince1970

    let session = try decoder.decode(TranscriptSession.self, from: data)

    #expect(session.diarizationEnabled)
    #expect(TranscriptFormatter.format(session) == "[00:00] Speaker 1: Room")
}

// TSK-207: In-person alignment attributes the microphone and leaves the (silent) system track alone.
@Test func inPersonAlignmentAttributesMicrophoneSegments() {
    let room = TranscriptSegment(
        source: .me,
        startOffset: 0,
        endOffset: 2,
        text: "One two",
        isFinal: true,
        words: [
            TranscriptWord(text: "One", startOffset: 0, endOffset: 0.9, probability: 0.9),
            TranscriptWord(text: " two", startOffset: 1.1, endOffset: 2, probability: 0.9),
        ]
    )
    let strayBlip = TranscriptSegment(source: .others, startOffset: 3, endOffset: 4, text: "Blip", isFinal: true)
    let ranges = [
        DiarizationRange(speakerID: "a", startOffset: 0, endOffset: 1, qualityScore: 0.9),
        DiarizationRange(speakerID: "b", startOffset: 1, endOffset: 4, qualityScore: 0.9),
    ]

    let aligned = SpeakerAttributor.align([room, strayBlip], to: ranges, tentative: false, diarizedSource: .me)

    #expect(aligned.map(\.source) == [.me, .me, .others])
    #expect(aligned.map(\.speakerAssignment?.speakerID) == ["a", "b", nil])
    #expect(aligned.map(\.text) == ["One", "two", "Blip"])
}

// TSK-207: Bridging and coalescing follow the diarized track rather than assuming the system channel.
@Test func inPersonBridgeAndCoalesceUseMicrophoneSource() {
    let segments = [
        TranscriptSegment(source: .me, startOffset: 0, endOffset: 1, text: "First", isFinal: true),
        TranscriptSegment(source: .me, startOffset: 1.2, endOffset: 1.8, text: "gap", isFinal: true),
        TranscriptSegment(source: .me, startOffset: 2, endOffset: 3, text: "third", isFinal: true),
    ]
    let ranges = [
        DiarizationRange(speakerID: "a", startOffset: 0, endOffset: 1, qualityScore: 0.9),
        DiarizationRange(speakerID: "a", startOffset: 2, endOffset: 3, qualityScore: 0.9),
    ]

    let aligned = SpeakerAttributor.align(segments, to: ranges, tentative: false, diarizedSource: .me)

    #expect(aligned.count == 1)
    #expect(aligned[0].speakerAssignment?.speakerID == "a")
    #expect(aligned[0].text == "First gap third")
    #expect(aligned[0].startOffset == 0 && aligned[0].endOffset == 3)
}

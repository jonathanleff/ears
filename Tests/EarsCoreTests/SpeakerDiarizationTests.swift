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

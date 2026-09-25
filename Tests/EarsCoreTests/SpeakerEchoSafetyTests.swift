import Foundation
import Testing
@testable import EarsCore

// Regression tests for the PR #18 review: the echo filter must never delete a
// real person's speech, and labels and coaching must not call a shared
// microphone "Me".

private func words(_ text: String, from start: TimeInterval, step: TimeInterval = 0.4) -> [TranscriptWord] {
    text.split(separator: " ").enumerated().map { index, word in
        TranscriptWord(
            text: (index == 0 ? "" : " ") + word,
            startOffset: start + Double(index) * step,
            endOffset: start + Double(index) * step + step * 0.8,
            probability: 0.9
        )
    }
}

private func segment(_ source: AudioSource, _ words: [TranscriptWord]) -> TranscriptSegment {
    TranscriptSegment(
        source: source,
        startOffset: words.first!.startOffset,
        endOffset: words.last!.endOffset,
        text: words.map(\.text).joined(),
        isFinal: true,
        words: words
    )
}

private func spoken(_ source: AudioSource, _ text: String, at start: TimeInterval) -> TranscriptSegment {
    segment(source, words(text, from: start))
}

private let remoteSentence =
    "we should really finalize the release schedule before thursday because marketing needs lead time"

/// A speakers-on call whose first remote sentence echoes on the microphone
/// 0.3 s late, which establishes the delay for everything after it.
private func echoedOpening() -> [TranscriptSegment] {
    [spoken(.others, remoteSentence, at: 10), spoken(.me, remoteSentence, at: 10.3)]
}

// MARK: - Echo filter keeps real speech

// Whisper put the echo and a short reply into one microphone segment.
@Test func echoFilterKeepsAShortReplyInTheSameSegmentAsTheEcho() {
    let reply = "sounds good I will draft it tonight"
    let mixed = segment(.me, words(remoteSentence, from: 10.3) + words(reply, from: 18))

    let result = RemoteEchoFilter.filter([spoken(.others, remoteSentence, at: 10), mixed])

    #expect(result.segments.filter { $0.source == .me }.map(\.text) == [reply])
    #expect(result.echoIntervals.allSatisfy { $0.upperBound < 18 })
}

// Backchannels during remote speech repeat a word or two of it by coincidence.
@Test func echoFilterKeepsBackchannelsThatRepeatARemoteWord() {
    let segments = echoedOpening() + [
        spoken(.others, "okay so let me share the quarterly numbers with everyone", at: 20),
        spoken(.me, "Okay.", at: 20.3),
        spoken(.others, "yeah I agree with the plan overall", at: 30),
        spoken(.me, "Yeah, I agree", at: 30.3),
    ]

    let result = RemoteEchoFilter.filter(segments)

    #expect(result.trackOffset != nil)
    #expect(result.segments.filter { $0.source == .me }.map(\.text) == ["Okay.", "Yeah, I agree"])
}

// Double-talk: only function words line up, which is not evidence of echo.
@Test func echoFilterKeepsDoubleTalkThatSharesOnlyFunctionWords() {
    let segments = echoedOpening() + [
        spoken(.others, "yeah so the thing is that the vendor changed the contract terms", at: 40),
        spoken(.me, "and the budget is that fixed", at: 40.3),
    ]

    let result = RemoteEchoFilter.filter(segments)

    #expect(result.segments.filter { $0.source == .me }.map(\.text) == ["and the budget is that fixed"])
}

// Matching is one-to-one and in order: two echoed segments cannot both claim one remote word.
@Test func echoFilterMatchesEachRemoteWordOnce() {
    let remote = spoken(.others, remoteSentence, at: 10)
    let echo = spoken(.me, remoteSentence, at: 10.3)
    // A local repeat of a few distinctive words right on top of the echo.
    let overlapping = spoken(.me, "release schedule thursday", at: 12.3)

    let result = RemoteEchoFilter.filter([remote, echo, overlapping])

    #expect(result.segments.filter { $0.source == .me }.map(\.text) == ["release schedule thursday"])
}

// An untimed microphone segment is removed only when nearly all of it matches.
@Test func echoFilterKeepsAnUntimedSegmentThatOnlyPartlyMatches() {
    let untimed = TranscriptSegment(
        source: .me, startOffset: 20.3, endOffset: 26.3,
        text: "we should really finalize it but I think legal wants another careful look first",
        isFinal: true
    )

    let result = RemoteEchoFilter.filter(echoedOpening() + [spoken(.others, remoteSentence, at: 20), untimed])

    #expect(result.segments.contains(untimed))
}

// With the capture's start gap known, a microphone that LEADS the system track is the
// remote side playing the user's own voice back, not speaker echo.
@Test func knownStartDelayRejectsTheUserPlayedBackOnTheSystemTrack() {
    let user = spoken(.me, remoteSentence, at: 10)
    let playedBack = spoken(.others, remoteSentence, at: 10.5)

    let known = RemoteEchoFilter.filter([user, playedBack], microphoneStartDelay: 0.05)
    #expect(known.trackOffset == nil)
    #expect(known.segments.contains(user))

    // Without the start gap the direction cannot be told apart; older sessions keep the symmetric search.
    #expect(RemoteEchoFilter.filter([user, playedBack]).trackOffset != nil)
}

// The system tap starts before the microphone engine, so real echo can read as a negative delay.
@Test func knownStartDelayStillFindsEchoThatReadsAsANegativeDelay() {
    // Microphone started 0.4 s late; the echo arrives 0.05 s after playback.
    let remote = spoken(.others, remoteSentence, at: 10)
    let echo = spoken(.me, remoteSentence, at: 9.65)

    let result = RemoteEchoFilter.filter([remote, echo], microphoneStartDelay: 0.4)

    #expect(result.segments.map(\.source) == [.others])
    #expect(abs((result.trackOffset ?? 0) + 0.35) < 0.001)
    #expect(RemoteEchoFilter.offsetWindow(microphoneStartDelay: 0.4) == -0.55...0.6)
}

// MARK: - Echo speakers

// The only microphone cluster is the user, merged with any echo; it is never dropped.
@Test func theOnlyMicrophoneSpeakerIsNeverAnEchoSpeaker() {
    let ranges = [DiarizationRange(speakerID: "a", startOffset: 10, endOffset: 20, qualityScore: 0.9)]

    #expect(RemoteEchoFilter.echoSpeakerIDs(in: ranges, echoIntervals: [10...20]).isEmpty)
}

@Test func echoSpeakerPassJudgesUntimedSegmentsByTheirWholeSpan() {
    let remote = TranscriptSegment(source: .others, startOffset: 0, endOffset: 10, text: "remote talk", isFinal: true)
    let covered = TranscriptSegment(source: .me, startOffset: 5, endOffset: 8, text: "echo mush", isFinal: true)
    // Its midpoint (11) is outside system speech; only the start overlaps the echo range.
    let mostlyLocal = TranscriptSegment(source: .me, startOffset: 8, endOffset: 14, text: "my own point", isFinal: true)

    let kept = RemoteEchoFilter.removingEchoSpeakerSpeech(
        from: [remote, covered, mostlyLocal],
        echoRanges: [DiarizationRange(speakerID: "echo", startOffset: 0.3, endOffset: 9.5, qualityScore: 0.9)],
        keptRanges: [],
        trackOffset: 0.3
    )

    #expect(kept.map(\.text) == ["remote talk", "my own point"])
}

// Re-running the pipeline on an already filtered transcript uses the saved echo record,
// so the echo cluster is still dropped and the local voice stays Me.
@Test func savedEchoRecordLetsARerunDropTheEchoCluster() throws {
    let remote = spoken(.others, remoteSentence, at: 10)
    let local = spoken(.me, "I can own the schedule", at: 20)
    let tracks: [AudioSource: TrackDiarization] = [
        .others: TrackDiarization(
            ranges: [DiarizationRange(speakerID: "x", startOffset: 10, endOffset: 16, qualityScore: 0.9)],
            isAuthoritative: true
        ),
        .me: TrackDiarization(
            ranges: [
                DiarizationRange(speakerID: "echo", startOffset: 10.3, endOffset: 16.3, qualityScore: 0.9),
                DiarizationRange(speakerID: "local", startOffset: 20, endOffset: 22.5, qualityScore: 0.9),
            ],
            isAuthoritative: true
        ),
    ]
    let first = RemoteEchoFilter.filter([remote, spoken(.me, remoteSentence, at: 10.3), local])
    let firstPass = SessionSpeakerAttribution.attribute(first.segments, tracks: tracks, topology: .automatic, echo: first)
    let record = try #require(first.record)

    let again = RemoteEchoFilter.filter(firstPass.segments).including(record)
    #expect(RemoteEchoFilter.filter(firstPass.segments).trackOffset == nil)
    let secondPass = SessionSpeakerAttribution.attribute(firstPass.segments, tracks: tracks, topology: .automatic, echo: again)

    #expect(secondPass.echoSpeakerCount == 1)
    #expect(secondPass.segments.map(\.speakerAssignment?.speakerID) == firstPass.segments.map(\.speakerAssignment?.speakerID))
    #expect(secondPass.segments.last?.speakerAssignment?.speakerID == "me")
}

@Test func echoRecordAndStartDelayRoundTripWithTheSession() throws {
    let session = TranscriptSession(
        status: .ready,
        captureTopology: .automatic,
        microphoneStartDelay: 0.12,
        speakerEcho: SpeakerEchoRecord(trackOffset: -0.1, intervals: [1...2, 5...7.5], removedWordCount: 9)
    )
    let encoder = JSONEncoder()
    encoder.dateEncodingStrategy = .secondsSince1970
    let decoder = JSONDecoder()
    decoder.dateDecodingStrategy = .secondsSince1970

    let decoded = try decoder.decode(TranscriptSession.self, from: try encoder.encode(session))

    #expect(decoded.microphoneStartDelay == 0.12)
    #expect(decoded.speakerEcho == session.speakerEcho)
    #expect(TranscriptSession(status: .ready).speakerEcho == nil)
}

// MARK: - Which tracks are analysed

@Test func automaticSessionsSkipATrackWithOnlyAStraySegment() {
    let chime = TranscriptSegment(source: .others, startOffset: 3, endOffset: 3.8, text: "Ding", isFinal: true)
    let room = TranscriptSegment(source: .me, startOffset: 0, endOffset: 12, text: "A long room discussion", isFinal: true)

    #expect(SessionSpeakerAttribution.diarizedSources(for: .automatic, segments: [chime, room]) == [.me])
    #expect(SessionSpeakerAttribution.diarizedSources(for: .remoteCall, segments: [room]) == [.others])
}

// MARK: - Labels

@Test func failedMicrophoneAnalysisLabelsLinesSpeakerNotMe() {
    let session = TranscriptSession(
        status: .ready,
        segments: [
            TranscriptSegment(
                source: .me, startOffset: 0, endOffset: 1, text: "Room talk", isFinal: true,
                speakerAssignment: SpeakerAssignment(speakerID: nil, confidence: .low, isTentative: true)
            ),
        ],
        captureTopology: .automatic
    )

    #expect(TranscriptFormatter.format(session) == "[00:00] Speaker?: Room talk")
}

@Test func singleVoiceMicrophoneKeepsMeWhenLabelsAreHidden() {
    let session = TranscriptSession(
        status: .ready,
        segments: [
            TranscriptSegment(
                source: .me, startOffset: 0, endOffset: 1, text: "Mine", isFinal: true,
                speakerAssignment: SpeakerAssignment(speakerID: "me", confidence: .high)
            ),
        ],
        speakerNames: ["me": "Me"],
        captureTopology: .automatic
    )

    #expect(TranscriptFormatter.settingDiarizationEnabled(false, in: TranscriptFormatter.format(session), for: session)
        == "[00:00] Me: Mine")
}

// Renaming the sole microphone voice rewrites its own lines only, never unassigned or
// unknown lines that also read "Me", and nothing while labels are hidden.
@Test func renamingTheMicrophoneVoiceTouchesOnlyItsOwnLines() {
    var session = TranscriptSession(
        status: .ready,
        segments: [
            TranscriptSegment(
                source: .me, startOffset: 0, endOffset: 1, text: "Mine", isFinal: true,
                speakerAssignment: SpeakerAssignment(speakerID: "me", confidence: .high)
            ),
            TranscriptSegment(
                source: .me, startOffset: 2, endOffset: 3, text: "Unsure", isFinal: true,
                speakerAssignment: SpeakerAssignment(speakerID: "me", confidence: .low)
            ),
            TranscriptSegment(source: .me, startOffset: 4, endOffset: 5, text: "Unassigned", isFinal: true),
        ],
        speakerNames: ["me": "Me"],
        captureTopology: .automatic
    )
    let transcript = TranscriptFormatter.format(session)
    #expect(transcript == "[00:00] Me: Mine\n[00:02] Me?: Unsure\n[00:04] Me: Unassigned")

    #expect(TranscriptFormatter.renamingSpeaker("me", to: "Jon", in: transcript, for: session)
        == "[00:00] Jon: Mine\n[00:02] Jon?: Unsure\n[00:04] Me: Unassigned")

    session.diarizationEnabled = false
    let hidden = "[00:00] Me: Mine\n[00:02] Me: Unsure\n[00:04] Me: Unassigned"
    #expect(TranscriptFormatter.renamingSpeaker("me", to: "Jon", in: hidden, for: session) == hidden)
}

// MARK: - Coaching

@Test func coachingNeedsToKnowWhichMicrophoneSpeakerIsTheUser() {
    func assigned(_ id: String, at start: TimeInterval) -> TranscriptSegment {
        TranscriptSegment(
            source: .me, startOffset: start, endOffset: start + 1, text: "Words", isFinal: true,
            speakerAssignment: SpeakerAssignment(speakerID: id, confidence: .high)
        )
    }
    var shared = TranscriptSession(
        status: .ready,
        segments: [assigned("room-1", at: 0), assigned("room-2", at: 2)],
        speakerNames: ["room-1": "Speaker 1", "room-2": "Speaker 2"],
        captureTopology: .automatic
    )

    #expect(TranscriptSession(status: .ready).coachingUnavailableReason == nil)
    #expect(TranscriptSession(status: .ready, captureTopology: .inPerson).coachingUnavailableReason
        == TranscriptSession.inPersonCoachingUnavailableReason)
    #expect(TranscriptSession(status: .recording, captureTopology: .automatic).coachingUnavailableReason == nil)
    #expect(TranscriptSession(status: .ready, segments: [assigned("me", at: 0)], captureTopology: .automatic)
        .coachingUnavailableReason == nil)
    #expect(shared.coachingUnavailableReason == TranscriptSession.sharedMicrophoneCoachingUnavailableReason)

    shared.speakerNames["room-2"] = "Me"
    #expect(shared.coachingUnavailableReason == nil)

    // A failed microphone analysis leaves nobody labeled Me.
    let unanalysed = TranscriptSession(
        status: .ready,
        segments: [
            TranscriptSegment(
                source: .me, startOffset: 0, endOffset: 1, text: "Words", isFinal: true,
                speakerAssignment: SpeakerAssignment(speakerID: nil, confidence: .low, isTentative: true)
            ),
        ],
        captureTopology: .automatic
    )
    #expect(unanalysed.coachingUnavailableReason == TranscriptSession.unanalysedMicrophoneCoachingUnavailableReason)
}

// A saved record stands in only when the transcript was already filtered; a pass that
// finds echo itself is not counted twice.
@Test func savedEchoRecordIsIgnoredWhenThisPassFoundEcho() {
    let earlier = SpeakerEchoRecord(trackOffset: 0.3, intervals: [10...16], removedWordCount: 14)
    let fresh = RemoteEchoFilter.filter(echoedOpening())

    let combined = fresh.including(earlier)

    #expect(combined == fresh)
    #expect(combined.removedWordCount == 14)
    #expect(RemoteEchoFilter.Result(segments: []).including(earlier).record == earlier)
}

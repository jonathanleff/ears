import Foundation
import Testing
@testable import EarsCore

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

private func spoken(
    _ source: AudioSource,
    _ text: String,
    at start: TimeInterval,
    step: TimeInterval = 0.4
) -> TranscriptSegment {
    let words = spokenWords(text, from: start, step: step)
    return TranscriptSegment(
        source: source,
        startOffset: words.first!.startOffset,
        endOffset: words.last!.endOffset,
        text: text,
        isFinal: true,
        words: words
    )
}

private let remoteSentence =
    "we should really finalize the release schedule before thursday because marketing needs lead time"

// MARK: - Speaker IDs

@Test func trackCanonicalizationSharesOneNumberingAcrossTracks() {
    let tracks: [AudioSource: [DiarizationRange]] = [
        .others: [
            DiarizationRange(speakerID: "remote-1", startOffset: 0, endOffset: 2, qualityScore: 0.9),
            DiarizationRange(speakerID: "remote-2", startOffset: 6, endOffset: 7, qualityScore: 0.9),
        ],
        // Both services number from remote-1; the tracks must not merge on that.
        .me: [
            DiarizationRange(speakerID: "remote-1", startOffset: 3, endOffset: 4, qualityScore: 0.9),
            DiarizationRange(speakerID: "remote-2", startOffset: 4, endOffset: 5, qualityScore: 0.9),
        ],
    ]

    let canonical = SpeakerIDRegistry.canonicalizeTracks(
        tracks,
        microphonePrefix: SpeakerIDRegistry.roomPrefix,
        soleMicrophoneSpeakerIsMe: true
    )

    #expect(canonical[.others]?.map(\.speakerID) == ["remote-1", "remote-4"])
    #expect(canonical[.me]?.map(\.speakerID) == ["room-2", "room-3"])
}

@Test func soleMicrophoneSpeakerIsMeAndTakesNoNumber() {
    let tracks: [AudioSource: [DiarizationRange]] = [
        .me: [
            DiarizationRange(speakerID: "remote-1", startOffset: 0, endOffset: 1, qualityScore: 0.9),
            DiarizationRange(speakerID: "remote-1", startOffset: 5, endOffset: 6, qualityScore: 0.9),
        ],
        .others: [DiarizationRange(speakerID: "remote-1", startOffset: 2, endOffset: 3, qualityScore: 0.9)],
    ]

    let canonical = SpeakerIDRegistry.canonicalizeTracks(
        tracks,
        microphonePrefix: SpeakerIDRegistry.roomPrefix,
        soleMicrophoneSpeakerIsMe: true
    )

    #expect(canonical[.me]?.map(\.speakerID) == ["me", "me"])
    #expect(canonical[.others]?.map(\.speakerID) == ["remote-1"])
    #expect(TranscriptFormatter.defaultSpeakerName(for: "me") == "Me")
    #expect(TranscriptFormatter.defaultSpeakerName(for: "room-3") == "Speaker 3")
    #expect(TranscriptFormatter.defaultSpeakerName(for: "remote-2") == "Speaker 2")
}

// Legacy single-track sessions keep the IDs they always produced.
@Test func legacyTrackCanonicalizationMatchesTheSingleTrackRegistry() {
    let ranges = [
        DiarizationRange(speakerID: "b", startOffset: 0, endOffset: 1, qualityScore: 0.9),
        DiarizationRange(speakerID: "a", startOffset: 1, endOffset: 2, qualityScore: 0.9),
    ]
    var registry = SpeakerIDRegistry()

    let canonical = SpeakerIDRegistry.canonicalizeTracks([.me: ranges])

    #expect(canonical[.me] == registry.canonicalize(ranges))
    #expect(canonical[.me]?.map(\.speakerID) == ["remote-1", "remote-2"])
}

// MARK: - Formatting

@Test func automaticSessionLabelsSpeakersOnBothTracks() {
    let session = TranscriptSession(
        status: .ready,
        segments: [
            TranscriptSegment(
                source: .others, startOffset: 0, endOffset: 1, text: "Remote", isFinal: true,
                speakerAssignment: SpeakerAssignment(speakerID: "remote-1", confidence: .high)
            ),
            TranscriptSegment(
                source: .me, startOffset: 2, endOffset: 3, text: "Colleague", isFinal: true,
                speakerAssignment: SpeakerAssignment(speakerID: "room-2", confidence: .high)
            ),
            TranscriptSegment(
                source: .me, startOffset: 4, endOffset: 5, text: "Unsure", isFinal: true,
                speakerAssignment: SpeakerAssignment(speakerID: "room-3", confidence: .low)
            ),
            TranscriptSegment(source: .me, startOffset: 6, endOffset: 7, text: "Unanalysed", isFinal: true),
        ],
        speakerNames: ["remote-1": "Dana", "room-2": "Priya", "room-3": "Speaker 3"],
        captureTopology: .automatic
    )

    // Several people shared the microphone, so an unassigned line is not "Me".
    #expect(TranscriptFormatter.format(session) == """
    [00:00] Dana: Remote
    [00:02] Priya: Colleague
    [00:04] Speaker 3?: Unsure
    [00:06] Speaker: Unanalysed
    """)

    // Hiding labels falls back to the track labels on both tracks; the shared
    // microphone stays anonymous instead of relabeling the room as "Me".
    let hidden = TranscriptFormatter.settingDiarizationEnabled(false, in: TranscriptFormatter.format(session), for: session)
    #expect(hidden == """
    [00:00] Others: Remote
    [00:02] Speaker: Colleague
    [00:04] Speaker: Unsure
    [00:06] Speaker: Unanalysed
    """)
    #expect(TranscriptFormatter.undiarizedLabel(for: .me, diarizedSources: [.me, .others]) == "Me")
    #expect(TranscriptFormatter.undiarizedLabel(for: .me, diarizedSources: [.me]) == "Speaker")
}

@Test func automaticSessionRoundTripsAndInfersLabelsFromEitherTrack() throws {
    let data = #"{"id":"00000000-0000-0000-0000-000000000001","startedAt":0,"status":"ready","captureTopology":"automatic","segments":[{"id":"00000000-0000-0000-0000-000000000002","source":"me","startOffset":0,"endOffset":1,"text":"Room","isFinal":true,"speakerAssignment":{"speakerID":"me","confidence":"high"}}]}"#.data(using: .utf8)!
    let decoder = JSONDecoder()
    decoder.dateDecodingStrategy = .secondsSince1970

    let session = try decoder.decode(TranscriptSession.self, from: data)

    #expect(session.captureTopology == .automatic)
    #expect(session.diarizationEnabled)
    #expect(TranscriptFormatter.format(session) == "[00:00] Me: Room")
}

// MARK: - Echo filter

// Laptop speakers: the microphone repeats the remote sentence 0.35 s late.
@Test func echoFilterRemovesRemoteSpeechHeardThroughTheSpeakers() {
    let remote = spoken(.others, remoteSentence, at: 10)
    let echo = spoken(.me, remoteSentence, at: 10.35)
    let reply = spoken(.me, "sounds good I will draft it tonight", at: 17)

    let result = RemoteEchoFilter.filter([remote, echo, reply])

    #expect(result.segments.map(\.text) == [remoteSentence, "sounds good I will draft it tonight"])
    #expect(result.segments.map(\.source) == [.others, .me])
    #expect(abs((result.trackOffset ?? 0) - 0.35) < 0.001)
    #expect(result.removedWordCount == 14)
    #expect(result.echoIntervals.count == 1)
    #expect(abs(result.echoIntervals[0].lowerBound - 10.35) < 0.001)
}

// The echo is quieter, so Whisper mishears some of it; local speech in the same segment survives.
@Test func echoFilterBridgesMisheardWordsAndKeepsLocalSpeechInTheSameSegment() {
    let remote = spoken(.others, remoteSentence, at: 10)
    let echoedText = "we should really finalise the release schedule before thirsty because marketing needs lead time"
    let localText = "right and I think legal wants another pass over the contract first"
    // One Whisper segment: echoed words, then the person at the laptop keeps talking.
    let words = spokenWords(echoedText, from: 10.3) + spokenWords(localText, from: 18)
    let mixed = TranscriptSegment(
        source: .me,
        startOffset: words.first!.startOffset,
        endOffset: words.last!.endOffset,
        text: "\(echoedText) \(localText)",
        isFinal: true,
        words: words
    )
    let other = spoken(.me, "agreed let us move on", at: 30)
    let extra = spoken(.others, "perfect thanks everyone for joining today", at: 35)

    let result = RemoteEchoFilter.filter([remote, mixed, other, extra])

    let microphone = result.segments.filter { $0.source == .me }
    #expect(microphone.map(\.text) == [localText, "agreed let us move on"])
    #expect(microphone.first?.id == mixed.id)
    #expect(microphone.first?.startOffset == 18)
    #expect(result.removedWordCount == 14)
}

@Test func echoFilterDropsAWholeSegmentWithoutWordTimings() {
    let remote = spoken(.others, remoteSentence, at: 10)
    let echo = TranscriptSegment(
        source: .me,
        startOffset: remote.startOffset + 0.3,
        endOffset: remote.endOffset + 0.3,
        text: remoteSentence,
        isFinal: true
    )

    let result = RemoteEchoFilter.filter([remote, echo])

    #expect(result.segments.map(\.source) == [.others])
    #expect(result.echoIntervals == [echo.startOffset...echo.endOffset])
}

// Headphones, or a conference speaker that cancels its own echo: nothing is removed.
@Test func echoFilterLeavesSeparateConversationsAlone() {
    let segments = [
        spoken(.others, remoteSentence, at: 10),
        spoken(.me, "should we really finalize the release before marketing signs off", at: 17),
        spoken(.others, "the release schedule depends on marketing and thursday", at: 24),
        spoken(.me, "thursday works because the release notes are ready", at: 31),
    ]

    let result = RemoteEchoFilter.filter(segments)

    #expect(result.trackOffset == nil)
    #expect(result.segments == segments)
    #expect(result.removedWordCount == 0)
}

@Test func echoFilterNeedsBothTracks() {
    let room = [spoken(.me, remoteSentence, at: 0)]
    let remoteOnly = [spoken(.others, remoteSentence, at: 0)]

    #expect(RemoteEchoFilter.filter(room).segments == room)
    #expect(RemoteEchoFilter.filter(remoteOnly).segments == remoteOnly)
}

@Test func echoWordComparisonToleratesOneEditOnLongWords() {
    #expect(RemoteEchoFilter.isSameWord("finalize", "finalise"))
    #expect(RemoteEchoFilter.isSameWord("release", "releases"))
    #expect(!RemoteEchoFilter.isSameWord("thursday", "thirsty"))
    #expect(!RemoteEchoFilter.isSameWord("cat", "car"))
    #expect(RemoteEchoFilter.normalize(" Thursday,") == "thursday")
}

@Test func echoSpeakersAreMicrophoneClustersThatMostlyOverlapEcho() {
    let ranges = [
        DiarizationRange(speakerID: "echo", startOffset: 10, endOffset: 16, qualityScore: 0.9),
        DiarizationRange(speakerID: "echo", startOffset: 30, endOffset: 31, qualityScore: 0.9),
        DiarizationRange(speakerID: "local", startOffset: 16, endOffset: 22, qualityScore: 0.9),
    ]

    let ids = RemoteEchoFilter.echoSpeakerIDs(in: ranges, echoIntervals: [10...16, 30...31, 21.5...22])

    #expect(ids == ["echo"])
    #expect(RemoteEchoFilter.echoSpeakerIDs(in: ranges, echoIntervals: []).isEmpty)
    // Half echo is a local voice the diarizer merged with some echo, not a remote participant.
    #expect(RemoteEchoFilter.echoSpeakerIDs(in: ranges, echoIntervals: [10...14]).isEmpty)
}

// MARK: - Session attribution

// A hybrid meeting on laptop speakers: one remote participant, two people in the room.
@Test func automaticAttributionSeparatesRemoteAndRoomSpeakersAndDropsTheEchoCluster() {
    let remote = spoken(.others, remoteSentence, at: 10)
    let echo = spoken(.me, remoteSentence, at: 10.3)
    // Echo Whisper garbled beyond a text match, inside the echo cluster while the remote spoke.
    let garbled = spoken(.me, "mumble grumble", at: 12)
    let me = spoken(.me, "I can own the schedule", at: 20)
    let colleague = spoken(.me, "and I will brief marketing", at: 25)
    let transcript = [remote, echo, garbled, me, colleague]
    let filtered = RemoteEchoFilter.filter(transcript)

    let outcome = SessionSpeakerAttribution.attribute(
        filtered.segments,
        tracks: [
            .others: TrackDiarization(
                ranges: [DiarizationRange(speakerID: "remote-1", startOffset: 10, endOffset: 16.5, qualityScore: 0.9)],
                isAuthoritative: true
            ),
            .me: TrackDiarization(
                ranges: [
                    DiarizationRange(speakerID: "remote-1", startOffset: 10.3, endOffset: 16.8, qualityScore: 0.9),
                    DiarizationRange(speakerID: "remote-2", startOffset: 20, endOffset: 22.5, qualityScore: 0.9),
                    DiarizationRange(speakerID: "remote-3", startOffset: 25, endOffset: 27.5, qualityScore: 0.9),
                ],
                isAuthoritative: true
            ),
        ],
        topology: .automatic,
        echo: filtered
    )

    #expect(outcome.echoSpeakerCount == 1)
    #expect(outcome.segments.map(\.text) == [remoteSentence, "I can own the schedule", "and I will brief marketing"])
    #expect(outcome.segments.map(\.speakerAssignment?.speakerID) == ["remote-1", "room-2", "room-3"])
    #expect(Set(outcome.ranges.map(\.speakerID)) == ["remote-1", "room-2", "room-3"])
}

// A headphones call: the one voice on the microphone is Me.
@Test func automaticAttributionLabelsASingleMicrophoneVoiceMe() {
    let remote = spoken(.others, "can you hear me okay", at: 0)
    let me = spoken(.me, "yes loud and clear", at: 3)
    let second = spoken(.others, "great let us begin", at: 6)

    let outcome = SessionSpeakerAttribution.attribute(
        [remote, me, second],
        tracks: [
            .others: TrackDiarization(
                ranges: [
                    DiarizationRange(speakerID: "remote-1", startOffset: 0, endOffset: 2, qualityScore: 0.9),
                    DiarizationRange(speakerID: "remote-2", startOffset: 6, endOffset: 8, qualityScore: 0.9),
                ],
                isAuthoritative: true
            ),
            .me: TrackDiarization(
                ranges: [DiarizationRange(speakerID: "remote-1", startOffset: 3, endOffset: 5, qualityScore: 0.9)],
                isAuthoritative: true
            ),
        ],
        topology: .automatic
    )

    #expect(outcome.segments.map(\.speakerAssignment?.speakerID) == ["remote-1", "me", "remote-2"])
    var session = TranscriptSession(status: .ready, segments: outcome.segments, captureTopology: .automatic)
    for id in outcome.ranges.map(\.speakerID) {
        session.speakerNames[id] = TranscriptFormatter.defaultSpeakerName(for: id)
    }
    #expect(TranscriptFormatter.format(session) == """
    [00:00] Speaker 1: can you hear me okay
    [00:03] Me: yes loud and clear
    [00:06] Speaker 2: great let us begin
    """)
}

// One track failing does not make the other track's labels tentative.
@Test func automaticAttributionMarksOnlyTheFailedTrackTentative() {
    let remote = spoken(.others, "status update please", at: 0)
    let me = spoken(.me, "all on track", at: 3)

    let outcome = SessionSpeakerAttribution.attribute(
        [remote, me],
        tracks: [
            .others: TrackDiarization(ranges: [], isAuthoritative: false),
            .me: TrackDiarization(
                ranges: [DiarizationRange(speakerID: "x", startOffset: 3, endOffset: 5, qualityScore: 0.9)],
                isAuthoritative: true
            ),
        ],
        topology: .automatic
    )

    #expect(outcome.segments[0].speakerAssignment?.isTentative == true)
    #expect(outcome.segments[0].speakerAssignment?.confidence == .low)
    #expect(outcome.segments[1].speakerAssignment == SpeakerAssignment(speakerID: "me", confidence: .high))
}

// A track that was never analysed passes through unlabeled.
@Test func automaticAttributionLeavesUnanalysedTracksAlone() {
    let room = spoken(.me, "just us today", at: 0)

    let outcome = SessionSpeakerAttribution.attribute([room], tracks: [:], topology: .automatic)

    #expect(outcome.segments == [room])
    #expect(outcome.ranges.isEmpty)
}

// A remote reply the microphone heard through the speakers at the end of my
// Whisper segment. One word is too short a phrase for the echo filter, and the
// diarizer put only its start in the echo cluster, so the echo-speaker pass
// keeps it too. With the echo cluster dropped, my range is the only one left
// on the microphone near it, but the reply stays unknown instead of joining
// my line as "Me?".
@Test func echoedReplyAtTheEndOfMyLineStaysUnknownWhenTheEchoClusterIsDropped() {
    let remote = spoken(.others, remoteSentence, at: 10)
    let echo = spoken(.me, remoteSentence, at: 10.3)
    // Words at 20.0, 20.4, 20.8 and 21.2 s; the echoed "okay" runs 21.2-21.52 s.
    let mine = spoken(.me, "does that work okay", at: 20)
    // 20.9-21.22 s on system audio, 0.3 s before its echo.
    let reply = spoken(.others, "okay", at: 20.9)
    let filtered = RemoteEchoFilter.filter([remote, echo, mine, reply])

    let outcome = SessionSpeakerAttribution.attribute(
        filtered.segments,
        tracks: [
            .others: TrackDiarization(
                ranges: [
                    DiarizationRange(speakerID: "x", startOffset: 9.9, endOffset: 16, qualityScore: 0.9),
                    DiarizationRange(speakerID: "x", startOffset: 20.85, endOffset: 21.25, qualityScore: 0.9),
                ],
                isAuthoritative: true
            ),
            .me: TrackDiarization(
                ranges: [
                    DiarizationRange(speakerID: "echo", startOffset: 10.3, endOffset: 16.3, qualityScore: 0.9),
                    DiarizationRange(speakerID: "local", startOffset: 19.9, endOffset: 21.05, qualityScore: 0.9),
                    // Covers the start of the echoed "okay"; its midpoint is 21.36 s.
                    DiarizationRange(speakerID: "echo", startOffset: 21.15, endOffset: 21.34, qualityScore: 0.9),
                ],
                isAuthoritative: true
            ),
        ],
        topology: .automatic,
        echo: filtered
    )

    #expect(filtered.trackOffset != nil)
    #expect(outcome.echoSpeakerCount == 1)
    #expect(TranscriptFormatter.format(outcome.segments, diarizedSources: [.others, .me]) == """
    [00:10] Speaker 1: \(remoteSentence)
    [00:20] Me: does that work
    [00:20] Speaker 1: okay
    [00:21] Unknown Speaker?: okay
    """)
}

// When the diarizer merged the echo with my voice into one cluster, there is
// no echo range to compete. Short remote replies the microphone heard while the
// system track carried them, at the end of my segment or as a segment of
// their own, still stay unknown. My own uncovered first word, while the system
// track is silent, joins my line as before.
@Test func echoedRepliesStayUnknownWhileMyOwnEdgeWordsJoinMyLine() {
    let remote = spoken(.others, remoteSentence, at: 10)
    let echo = spoken(.me, remoteSentence, at: 10.3)
    // The echoed "okay" runs 21.2-21.52 s.
    let mine = spoken(.me, "does that work okay", at: 20)
    let reply = spoken(.others, "okay", at: 20.9)
    // Runs 24.0-25.52 s.
    let request = spoken(.me, "can you send it", at: 24)
    // 25.8-26.52 s on system audio; its echo runs 26.1-26.82 s, 0.5 s after my range.
    let answer = spoken(.others, "sounds good", at: 25.8)
    let echoedAnswer = spoken(.me, "sounds good", at: 26.1)
    // "so" runs 30.0-30.32 s, before my range.
    let plan = spoken(.me, "so then we ship it", at: 30)
    let filtered = RemoteEchoFilter.filter([remote, echo, mine, reply, request, answer, echoedAnswer, plan])

    let outcome = SessionSpeakerAttribution.attribute(
        filtered.segments,
        tracks: [
            .others: TrackDiarization(
                ranges: [
                    DiarizationRange(speakerID: "x", startOffset: 9.9, endOffset: 16, qualityScore: 0.9),
                    DiarizationRange(speakerID: "x", startOffset: 20.85, endOffset: 21.25, qualityScore: 0.9),
                    DiarizationRange(speakerID: "x", startOffset: 25.75, endOffset: 26.6, qualityScore: 0.9),
                ],
                isAuthoritative: true
            ),
            .me: TrackDiarization(
                ranges: [
                    DiarizationRange(speakerID: "a", startOffset: 10.3, endOffset: 16.3, qualityScore: 0.9),
                    DiarizationRange(speakerID: "a", startOffset: 19.9, endOffset: 21.05, qualityScore: 0.9),
                    DiarizationRange(speakerID: "a", startOffset: 23.9, endOffset: 25.6, qualityScore: 0.9),
                    DiarizationRange(speakerID: "a", startOffset: 30.35, endOffset: 32, qualityScore: 0.9),
                ],
                isAuthoritative: true
            ),
        ],
        topology: .automatic,
        echo: filtered
    )

    #expect(filtered.trackOffset != nil)
    #expect(outcome.echoSpeakerCount == 0)
    #expect(TranscriptFormatter.format(outcome.segments, diarizedSources: [.others, .me]) == """
    [00:10] Speaker 1: \(remoteSentence)
    [00:20] Me: does that work
    [00:20] Speaker 1: okay
    [00:21] Unknown Speaker?: okay
    [00:24] Me: can you send it
    [00:25] Speaker 1: sounds good
    [00:26] Unknown Speaker?: sounds good
    [00:30] Me?: so then we ship it
    """)
}

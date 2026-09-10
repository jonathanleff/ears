import Testing
@testable import EarsCore

@Test func timestampFormatting() {
    #expect(TranscriptFormatter.timestamp(0) == "00:00")
    #expect(TranscriptFormatter.timestamp(65.9) == "01:05")
    #expect(TranscriptFormatter.timestamp(3_661) == "01:01:01")
}

@Test func formattingOrdersChannelsChronologically() {
    let segments = [
        TranscriptSegment(source: .others, startOffset: 5, endOffset: 6, text: "Second", isFinal: true),
        TranscriptSegment(source: .me, startOffset: 1, endOffset: 2, text: "First", isFinal: true),
    ]
    #expect(TranscriptFormatter.format(segments) == "[00:01] Me: First\n[00:05] Others: Second")
}

// TS-B2: Turning speaker labels off and back on changes only generated prefixes.
@Test func diarizationLabelTogglePreservesTranscriptBodyEdits() {
    let assignment = SpeakerAssignment(speakerID: "remote-1", confidence: .high)
    var session = TranscriptSession(
        status: .ready,
        segments: [
            TranscriptSegment(source: .me, startOffset: 0, endOffset: 1, text: "Mine", isFinal: true),
            TranscriptSegment(
                source: .others,
                startOffset: 2,
                endOffset: 3,
                text: "Original remote text",
                isFinal: true,
                speakerAssignment: assignment
            ),
        ],
        userEdits: "[00:00] Me: Manually edited mine\n[00:02] Casey: Manually edited remote",
        speakerNames: ["remote-1": "Casey"],
        diarizationEnabled: true
    )

    let disabled = TranscriptFormatter.settingDiarizationEnabled(
        false,
        in: session.userEdits!,
        for: session
    )
    #expect(disabled == "[00:00] Me: Manually edited mine\n[00:02] Others: Manually edited remote")

    session.diarizationEnabled = false
    session.userEdits = disabled
    let enabled = TranscriptFormatter.settingDiarizationEnabled(true, in: disabled, for: session)
    #expect(enabled == "[00:00] Me: Manually edited mine\n[00:02] Casey: Manually edited remote")
}

@Test func whisperControlTokensAreRemoved() {
    let raw = "<|startoftranscript|><|en|><|transcribe|><|0.00|> Hello.<|7.66|><|endoftext|>"
    #expect(TranscriptSanitizer.clean(raw) == "Hello.")

    let segment = TranscriptSegment(source: .me, startOffset: 7, endOffset: 8, text: raw, isFinal: true)
    #expect(segment.text == "Hello.")
    #expect(TranscriptFormatter.format([segment]) == "[00:07] Me: Hello.")
}

// TSK-51: punctuation-only Whisper artifacts must never become transcript segments.
@Test func punctuationOnlyWhisperArtifactsAreRemoved() {
    #expect(TranscriptSanitizer.clean(#" \" "#).isEmpty)
    #expect(TranscriptSanitizer.clean("... — …").isEmpty)
    #expect(TranscriptSanitizer.clean("Wait—really?") == "Wait—really?")
}

@Test func nearSilentAudioIsRejectedBeforeTranscription() {
    #expect(!AudioActivityDetector.hasAudibleSignal(Array(repeating: 0, count: 16_000)))
    #expect(!AudioActivityDetector.hasAudibleSignal(Array(repeating: 0.0001, count: 16_000)))
    #expect(AudioActivityDetector.hasAudibleSignal(Array(repeating: 0.01, count: 16_000)))
}

@Test func stabilizerCommitsUnchangedCandidateOnSecondPass() {
    var stabilizer = SegmentStabilizer()
    let segment = TranscriptSegment(source: .me, startOffset: 8, endOffset: 10, text: "Hello there", isFinal: false)
    let first = stabilizer.update(source: .me, candidates: [segment], latestAudioTime: 10)
    #expect(!first[0].isFinal)

    let second = stabilizer.update(source: .me, candidates: [segment], latestAudioTime: 11)
    #expect(second[0].isFinal)
    #expect(stabilizer.finalSegments.count == 1)
}

@Test func stabilizerDeduplicatesRollingOverlap() {
    var stabilizer = SegmentStabilizer()
    let a = TranscriptSegment(source: .others, startOffset: 2, endOffset: 4, text: "Repeated phrase", isFinal: false)
    _ = stabilizer.update(source: .others, candidates: [a], latestAudioTime: 10)
    _ = stabilizer.update(source: .others, candidates: [a], latestAudioTime: 11)
    _ = stabilizer.update(source: .others, candidates: [a], latestAudioTime: 12, forceFinal: true)
    #expect(stabilizer.finalSegments.count == 1)
}

@Test func noOpPostProcessorPreservesVerbatimTranscript() async throws {
    let result = try await NoOpTranscriptPostProcessor().process("  exact text  ")
    #expect(result == "  exact text  ")
}

@Test func twoHourAudioWindowRemainsBounded() {
    var window = RollingAudioWindow(sampleRate: 10)
    for second in stride(from: 0, to: 7_200, by: 8) {
        window.append(Array(repeating: 0.1, count: 80), at: Double(second))
        window.trim(keeping: 2)
    }
    #expect(window.samples.count == 20)
    #expect(window.startTime == 7_198)
}

@Test func timeBasedWindowTrimPreservesSamplesThatArrivedDuringDecode() {
    var window = RollingAudioWindow(sampleRate: 10)
    window.append(Array(repeating: 0.1, count: 100), at: 0)
    let decodedThrough = 10.0
    window.append(Array(repeating: 0.2, count: 20), at: 10)

    window.trim(before: decodedThrough - 2)

    #expect(window.startTime == 8)
    #expect(window.samples.count == 40)
    #expect(window.samples.suffix(20).allSatisfy { $0 == 0.2 })
}

// TSK-207: In an in-person session the microphone is the room, never "Me".
@Test func inPersonFormatterLabelsMicrophoneAsSpeakers() {
    let session = TranscriptSession(
        status: .ready,
        segments: [
            TranscriptSegment(source: .me, startOffset: 0, endOffset: 1, text: "Unassigned", isFinal: true),
            TranscriptSegment(
                source: .me, startOffset: 2, endOffset: 3, text: "Assigned", isFinal: true,
                speakerAssignment: SpeakerAssignment(speakerID: "remote-1", confidence: .high)
            ),
            TranscriptSegment(
                source: .me, startOffset: 4, endOffset: 5, text: "Renamed", isFinal: true,
                speakerAssignment: SpeakerAssignment(speakerID: "remote-2", confidence: .low)
            ),
            TranscriptSegment(
                source: .me, startOffset: 6, endOffset: 7, text: "Unknown", isFinal: true,
                speakerAssignment: SpeakerAssignment(speakerID: nil, confidence: .low, isUnknown: true)
            ),
            TranscriptSegment(source: .others, startOffset: 8, endOffset: 9, text: "Blip", isFinal: true),
        ],
        speakerNames: ["remote-2": "Casey"],
        captureTopology: .inPerson,
        expectedSpeakerCount: 3
    )

    #expect(TranscriptFormatter.format(session) == """
    [00:00] Speaker: Unassigned
    [00:02] Speaker 1: Assigned
    [00:04] Casey?: Renamed
    [00:06] Unknown Speaker?: Unknown
    [00:08] Others: Blip
    """)
}

// TSK-207: Hiding speaker labels on an in-person transcript collapses names to "Speaker" and keeps edits.
@Test func inPersonLabelToggleRewritesMicrophonePrefixes() {
    var session = TranscriptSession(
        status: .ready,
        segments: [
            TranscriptSegment(
                source: .me, startOffset: 0, endOffset: 1, text: "Original", isFinal: true,
                speakerAssignment: SpeakerAssignment(speakerID: "remote-1", confidence: .high)
            ),
            TranscriptSegment(
                source: .me, startOffset: 2, endOffset: 3, text: "Original", isFinal: true,
                speakerAssignment: SpeakerAssignment(speakerID: "remote-2", confidence: .high)
            ),
        ],
        userEdits: "[00:00] Casey: Edited one\n[00:02] Speaker 2: Edited two",
        speakerNames: ["remote-1": "Casey"],
        diarizationEnabled: true,
        captureTopology: .inPerson
    )

    let disabled = TranscriptFormatter.settingDiarizationEnabled(false, in: session.userEdits!, for: session)
    #expect(disabled == "[00:00] Speaker: Edited one\n[00:02] Speaker: Edited two")

    session.diarizationEnabled = false
    session.userEdits = disabled
    let enabled = TranscriptFormatter.settingDiarizationEnabled(true, in: disabled, for: session)
    #expect(enabled == "[00:00] Casey: Edited one\n[00:02] Speaker 2: Edited two")
}

// TSK-207: Remote-call rendering is unchanged by the diarized-source parameter's default.
@Test func remoteCallFormattingIsUnchangedByDefaultDiarizedSource() {
    let segments = [
        TranscriptSegment(
            source: .me, startOffset: 0, endOffset: 1, text: "Mine", isFinal: true,
            speakerAssignment: SpeakerAssignment(speakerID: "remote-9", confidence: .high)
        ),
        TranscriptSegment(
            source: .others, startOffset: 2, endOffset: 3, text: "Theirs", isFinal: true,
            speakerAssignment: SpeakerAssignment(speakerID: "remote-1", confidence: .high)
        ),
    ]

    #expect(TranscriptFormatter.format(segments) == "[00:00] Me: Mine\n[00:02] Speaker 1: Theirs")
    #expect(TranscriptFormatter.undiarizedLabel(for: .me, diarizedSource: .others) == "Me")
    #expect(TranscriptFormatter.undiarizedLabel(for: .me, diarizedSource: .me) == "Speaker")
    #expect(TranscriptFormatter.undiarizedLabel(for: .others, diarizedSource: .me) == "Others")
}

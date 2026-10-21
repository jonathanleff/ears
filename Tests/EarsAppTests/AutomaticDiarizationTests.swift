import AVFoundation
import EarsCore
import Foundation
import Testing
@testable import Ears
@testable import EarsDiarization

/// Returns ranges per track, keyed by the recovery file name, and records every
/// file it was asked to analyse. Files in `failingFiles` throw.
private actor PerTrackDiarizationBackend: SpeakerDiarizationBackend {
    enum Failure: Error { case requested }

    private(set) var processed: [(file: String, options: DiarizationOptions)] = []
    var results: [String: [DiarizationRange]] = [:]
    var failingFiles: Set<String> = []

    func prepareModels(allowDownload: Bool) async throws {}

    func diarize(fileURL: URL, options: DiarizationOptions) async throws -> [DiarizationRange] {
        processed.append((fileURL.lastPathComponent, options))
        if failingFiles.contains(fileURL.lastPathComponent) { throw Failure.requested }
        return results[fileURL.lastPathComponent] ?? []
    }

    func resetSession() async {}

    func setResults(_ results: [String: [DiarizationRange]]) { self.results = results }
    func setFailingFiles(_ files: Set<String>) { failingFiles = files }
    func processedFiles() -> [String] { processed.map(\.file) }
    func processedOptions() -> [DiarizationOptions] { processed.map(\.options) }
}

private struct AutomaticNoOpCoachingProvider: CoachingProviding {
    func live(_ request: LiveCoachingRequest) async throws -> LiveCoachingResponse {
        LiveCoachingResponse(suggestions: [], stateSummary: "", actualModel: "test")
    }

    func postCall(_ request: PostCallCoachingRequest) async throws -> PostCallCoachingResponse {
        PostCallCoachingResponse(analysis: PostCallAnalysis(), actualModel: "test")
    }
}

private let preferenceKey = "EarsPreferredDiarizationEngine"

private func writeAudio(samples: [Float], to url: URL) throws {
    let format = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16_000, channels: 1, interleaved: false)!
    let file = try AVAudioFile(forWriting: url, settings: format.settings, commonFormat: .pcmFormatInt16, interleaved: false)
    let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(samples.count))!
    buffer.frameLength = AVAudioFrameCount(samples.count)
    for index in samples.indices {
        buffer.int16ChannelData![0][index] = Int16(clamping: Int(samples[index] * Float(Int16.max)))
    }
    try file.write(from: buffer)
}

private func writeRecovery(
    _ session: TranscriptSession,
    to store: SessionStore,
    systemAudible: Bool
) async throws -> RecoveryRecord {
    let urls = try await store.audioURLs(for: session.id)
    let seconds = 40 * 16_000
    try writeAudio(samples: Array(repeating: 0.25, count: seconds), to: urls.microphone)
    try writeAudio(samples: Array(repeating: systemAudible ? 0.25 : 0, count: seconds), to: urls.system)
    let record = RecoveryRecord(
        session: session,
        microphoneAudioPath: urls.microphone.path,
        systemAudioPath: urls.system.path,
        audioActivityState: .meaningful
    )
    try await store.writeRecovery(record)
    return record
}

/// Words 0.4 s apart, so an eight-word line carries a bit over three seconds of
/// speech: enough for an automatic session to analyse its track.
private func spoken(_ source: AudioSource, _ text: String, at start: TimeInterval) -> TranscriptSegment {
    let words = text.split(separator: " ").enumerated().map { index, word in
        TranscriptWord(
            text: (index == 0 ? "" : " ") + word,
            startOffset: start + Double(index) * 0.4,
            endOffset: start + Double(index) * 0.4 + 0.32,
            probability: 0.9
        )
    }
    return TranscriptSegment(
        source: source,
        startOffset: words.first!.startOffset,
        endOffset: words.last!.endOffset,
        text: text,
        isFinal: true,
        words: words
    )
}

@MainActor
private func makeModel(
    store: SessionStore,
    backend: PerTrackDiarizationBackend,
    sortformer: PerTrackDiarizationBackend? = nil,
    segments: [TranscriptSegment]
) -> AppModel {
    let sortformerBackend = sortformer ?? backend
    return AppModel(
        sessionStore: store,
        automaticallyBootstrap: false,
        coachingFeatureEnabled: true,
        coachingProviderFactory: { _ in AutomaticNoOpCoachingProvider() },
        finalizeTranscript: { _, _, _ in
            TranscriptionFinalization(segments: segments, usedAuthoritativePass: true, warning: nil, latencies: [:])
        },
        diarizationBackend: { backend },
        sortformerDiarizationBackend: { sortformerBackend }
    )
}

@MainActor
private func finalize(_ model: AppModel, _ session: TranscriptSession, recovery: RecoveryRecord) async throws {
    model.currentSession = session
    model.state = .finalizing
    await model.finalizeStoppedRecording(session, recovery: recovery).value
    let deadline = ContinuousClock.now.advanced(by: .seconds(5))
    while !model.finalizingSessions.isEmpty, ContinuousClock.now < deadline {
        try await Task.sleep(for: .milliseconds(10))
    }
}

// A headphones call recorded automatically: remote speakers are separated on system
// audio and the one microphone voice is Me, with no mode chosen up front.
@MainActor
@Test func automaticFinalizationDiarizesBothTracksAndLabelsTheSoleMicrophoneVoiceMe() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let store = SessionStore(baseURL: root)
    let backend = PerTrackDiarizationBackend()
    await backend.setResults([
        "microphone.caf": [DiarizationRange(speakerID: "a", startOffset: 0, endOffset: 3.5, qualityScore: 0.9)],
        "system.caf": [
            DiarizationRange(speakerID: "x", startOffset: 4, endOffset: 6.5, qualityScore: 0.9),
            DiarizationRange(speakerID: "y", startOffset: 8, endOffset: 11.2, qualityScore: 0.9),
        ],
    ])
    let segments = [
        spoken(.me, "Morning all thanks for joining so early today", at: 0),
        spoken(.others, "Hi there good to see everyone", at: 4),
        spoken(.others, "Hello everyone sorry I am a bit late", at: 8),
    ]
    let model = makeModel(store: store, backend: backend, segments: segments)
    let session = TranscriptSession(status: .recording, captureTopology: .automatic)
    let recovery = try await writeRecovery(session, to: store, systemAudible: true)

    try await finalize(model, session, recovery: recovery)

    #expect(await backend.processedFiles() == ["system.caf", "microphone.caf"])
    #expect(await backend.processedOptions() == [DiarizationOptions(), DiarizationOptions()])
    let saved = try #require(try await store.session(id: session.id))
    #expect(saved.captureTopology == .automatic)
    #expect(saved.speakerNames == ["me": "Me", "remote-1": "Speaker 1", "remote-2": "Speaker 2"])
    #expect(saved.userEdits == """
    [00:00] Me: Morning all thanks for joining so early today
    [00:04] Speaker 1: Hi there good to see everyone
    [00:08] Speaker 2: Hello everyone sorry I am a bit late
    """)
    #expect(saved.speakerEcho == nil)
    #expect(model.finalizationWarnings[session.id] == nil)
    let retainedMicrophone = await store.retainedMicrophoneAudioURL(for: session.id)
    let retainedSystem = await store.retainedSystemAudioURL(for: session.id)
    #expect(!FileManager.default.fileExists(atPath: retainedMicrophone.path))
    #expect(!FileManager.default.fileExists(atPath: retainedSystem.path))
    #expect(model.canToggleDiarization)
}

// A room meeting recorded automatically: the system track, silent apart from one stray
// chime, is not analysed and does not warn, and the microphone separates the room.
@MainActor
@Test func automaticFinalizationSkipsASystemTrackWithoutRealSpeech() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let store = SessionStore(baseURL: root)
    let backend = PerTrackDiarizationBackend()
    await backend.setResults([
        "microphone.caf": [
            DiarizationRange(speakerID: "a", startOffset: 0, endOffset: 3.5, qualityScore: 0.9),
            DiarizationRange(speakerID: "b", startOffset: 5, endOffset: 8, qualityScore: 0.9),
        ],
    ])
    let segments = [
        spoken(.me, "Shall we get started with the budget review", at: 0),
        spoken(.me, "Yes please I have the numbers ready", at: 5),
        spoken(.others, "Ding", at: 20),
    ]
    let model = makeModel(store: store, backend: backend, segments: segments)
    let session = TranscriptSession(status: .recording, captureTopology: .automatic)
    let recovery = try await writeRecovery(session, to: store, systemAudible: false)

    try await finalize(model, session, recovery: recovery)

    #expect(await backend.processedFiles() == ["microphone.caf"])
    let saved = try #require(try await store.session(id: session.id))
    #expect(saved.userEdits == """
    [00:00] Speaker 1: Shall we get started with the budget review
    [00:05] Speaker 2: Yes please I have the numbers ready
    [00:20] Others: Ding
    """)
    #expect(saved.diarizationEngine == .fluidAudioVBx)
    #expect(model.finalizationWarnings[session.id] == nil)
}

// Laptop speakers: the remote sentence echoes on the microphone. The echo is removed
// from the transcript, its microphone cluster is dropped, the person at the laptop
// stays Me, and the echo record is saved for a later re-run.
@MainActor
@Test func automaticFinalizationRemovesSpeakerEchoFromTheMicrophone() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let store = SessionStore(baseURL: root)
    let backend = PerTrackDiarizationBackend()
    let sentence = "we should really finalize the release schedule before thursday because marketing needs lead time"
    let reply = "sounds good I will draft it tonight and send it round"
    await backend.setResults([
        "system.caf": [DiarizationRange(speakerID: "x", startOffset: 10, endOffset: 16, qualityScore: 0.9)],
        "microphone.caf": [
            DiarizationRange(speakerID: "echo", startOffset: 10.3, endOffset: 16.3, qualityScore: 0.9),
            DiarizationRange(speakerID: "local", startOffset: 20, endOffset: 25, qualityScore: 0.9),
        ],
    ])
    let segments = [
        spoken(.others, sentence, at: 10),
        spoken(.me, sentence, at: 10.3),
        spoken(.me, reply, at: 20),
    ]
    let model = makeModel(store: store, backend: backend, segments: segments)
    let session = TranscriptSession(status: .recording, captureTopology: .automatic)
    let recovery = try await writeRecovery(session, to: store, systemAudible: true)

    try await finalize(model, session, recovery: recovery)

    let saved = try #require(try await store.session(id: session.id))
    #expect(saved.userEdits == "[00:10] Speaker 1: \(sentence)\n[00:20] Me: \(reply)")
    #expect(saved.speakerNames == ["me": "Me", "remote-1": "Speaker 1"])
    let echo = try #require(saved.speakerEcho)
    #expect(abs(echo.trackOffset - 0.3) < 0.001)
    #expect(echo.removedWordCount == 14)
    #expect(model.finalizationWarnings[session.id] == nil)
}

// The default engine on two tracks: Sortformer runs on both, the microphone fails and
// falls back to VBx. The warning names the track, the session reports VBx, and both
// tracks are kept because re-running an automatic session needs both.
@MainActor
@Test func automaticSortformerFailureOnOneTrackKeepsBothTracksAndNamesTheTrack() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    defer { UserDefaults.standard.removeObject(forKey: preferenceKey) }
    let store = SessionStore(baseURL: root)
    let vbx = PerTrackDiarizationBackend()
    await vbx.setResults([
        "microphone.caf": [DiarizationRange(speakerID: "a", startOffset: 0, endOffset: 3.5, qualityScore: 0.9)],
    ])
    let sortformer = PerTrackDiarizationBackend()
    await sortformer.setResults([
        "system.caf": [DiarizationRange(speakerID: "hybrid-0", startOffset: 4, endOffset: 7.5, qualityScore: 0.9)],
    ])
    await sortformer.setFailingFiles(["microphone.caf"])
    let segments = [
        spoken(.me, "Morning all thanks for joining so early today", at: 0),
        spoken(.others, "Hi there good to see everyone this morning", at: 4),
    ]
    let model = makeModel(store: store, backend: vbx, sortformer: sortformer, segments: segments)
    model.preferredDiarizationEngine = .sortformerHybrid
    let session = TranscriptSession(status: .recording, captureTopology: .automatic)
    let recovery = try await writeRecovery(session, to: store, systemAudible: true)

    #expect(await model.prepareDiarizersForSession() == nil)
    try await finalize(model, session, recovery: recovery)

    #expect(await sortformer.processedFiles() == ["system.caf", "microphone.caf"])
    #expect(await vbx.processedFiles() == ["microphone.caf"])
    let saved = try #require(try await store.session(id: session.id))
    #expect(saved.diarizationEngine == .fluidAudioVBx)
    #expect(saved.userEdits == """
    [00:00] Me: Morning all thanks for joining so early today
    [00:04] Speaker 1: Hi there good to see everyone this morning
    """)
    let warning = try #require(model.finalizationWarnings[session.id])
    #expect(warning.contains("Microphone: Sortformer speaker analysis failed; standard VBx analysis was used."))
    #expect(!warning.contains("System audio:"))
    let retainedMicrophone = await store.retainedMicrophoneAudioURL(for: session.id)
    let retainedSystem = await store.retainedSystemAudioURL(for: session.id)
    #expect(FileManager.default.fileExists(atPath: retainedMicrophone.path))
    #expect(FileManager.default.fileExists(atPath: retainedSystem.path))
}

// Several people shared the microphone: coaching cannot tell which one is the user
// until one of them is named Me.
@MainActor
@Test func coachingWaitsForTheUserOnASharedMicrophone() {
    let model = AppModel(
        automaticallyBootstrap: false,
        coachingFeatureEnabled: true,
        coachingProviderFactory: { _ in AutomaticNoOpCoachingProvider() }
    )
    func room(_ id: String, at start: TimeInterval) -> TranscriptSegment {
        TranscriptSegment(
            source: .me, startOffset: start, endOffset: start + 1, text: "Words", isFinal: true,
            speakerAssignment: SpeakerAssignment(speakerID: id, confidence: .high)
        )
    }
    model.currentSession = TranscriptSession(
        status: .ready,
        segments: [room("room-1", at: 0), room("room-2", at: 2)],
        speakerNames: ["room-1": "Speaker 1", "room-2": "Speaker 2"],
        captureTopology: .automatic
    )
    model.state = .ready

    model.enableCoaching()

    #expect(!model.canEnableCoaching)
    #expect(model.coachingMode == .disabled)
    #expect(model.statusMessage == TranscriptSession.sharedMicrophoneCoachingUnavailableReason)

    model.currentSession?.speakerNames["room-1"] = "Me"
    #expect(model.canEnableCoaching)
}

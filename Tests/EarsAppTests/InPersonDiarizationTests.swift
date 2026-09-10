import AVFoundation
import EarsCore
import Foundation
import Testing
@testable import Ears

private actor RecordingDiarizationBackend: SpeakerDiarizationBackend {
    enum Failure: Error { case requested }

    private(set) var processedFile: URL?
    private(set) var processedOptions: DiarizationOptions?
    private(set) var prepared = false
    var results: [DiarizationRange] = []
    var failDiarization = false

    func prepareModels(allowDownload: Bool) async throws { prepared = true }

    func diarize(fileURL: URL, options: DiarizationOptions) async throws -> [DiarizationRange] {
        processedFile = fileURL
        processedOptions = options
        if failDiarization { throw Failure.requested }
        return results
    }

    func resetSession() async {}

    func setResults(_ results: [DiarizationRange]) { self.results = results }
    func setFailDiarization(_ fail: Bool) { failDiarization = fail }
}

private struct InPersonNoOpCoachingProvider: CoachingProviding {
    func live(_ request: LiveCoachingRequest) async throws -> LiveCoachingResponse {
        LiveCoachingResponse(suggestions: [], stateSummary: "", actualModel: "test")
    }

    func postCall(_ request: PostCallCoachingRequest) async throws -> PostCallCoachingResponse {
        PostCallCoachingResponse(analysis: PostCallAnalysis(), actualModel: "test")
    }
}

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

private let meetingSeconds = 30
private func audible(seconds: Int) -> [Float] { Array(repeating: 0.25, count: seconds * 16_000) }
private func silence(seconds: Int) -> [Float] { Array(repeating: 0, count: seconds * 16_000) }

/// Writes a recovery record whose microphone track is audible and whose system
/// track is digital silence: what every in-person meeting looks like on disk.
private func writeRoomRecovery(
    _ session: TranscriptSession,
    to store: SessionStore,
    systemAudibleSeconds: Int = 0
) async throws -> RecoveryRecord {
    let urls = try await store.audioURLs(for: session.id)
    try writeAudio(samples: audible(seconds: meetingSeconds), to: urls.microphone)
    try writeAudio(
        samples: audible(seconds: systemAudibleSeconds) + silence(seconds: meetingSeconds - systemAudibleSeconds),
        to: urls.system
    )
    let record = RecoveryRecord(
        session: session,
        microphoneAudioPath: urls.microphone.path,
        systemAudioPath: urls.system.path,
        audioActivityState: .meaningful
    )
    try await store.writeRecovery(record)
    return record
}

private func roomSegments() -> [TranscriptSegment] {
    [
        TranscriptSegment(
            source: .me, startOffset: 0, endOffset: 2, text: "One two", isFinal: true,
            words: [
                TranscriptWord(text: "One", startOffset: 0, endOffset: 0.9, probability: 0.9),
                TranscriptWord(text: " two", startOffset: 1.1, endOffset: 2, probability: 0.9),
            ]
        ),
    ]
}

@MainActor
private func makeModel(
    store: SessionStore,
    backend: RecordingDiarizationBackend,
    segments: [TranscriptSegment]
) -> AppModel {
    AppModel(
        sessionStore: store,
        automaticallyBootstrap: false,
        coachingProviderFactory: { _ in InPersonNoOpCoachingProvider() },
        finalizeTranscript: { _, _, _ in
            TranscriptionFinalization(segments: segments, usedAuthoritativePass: true, warning: nil, latencies: [:])
        },
        diarizationBackend: { backend }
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

// TSK-207: In-person finalization diarizes the microphone track with the room's speaker count.
@MainActor
@Test func inPersonFinalizationDiarizesMicrophoneTrackWithExpectedSpeakerCount() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let store = SessionStore(baseURL: root)
    let backend = RecordingDiarizationBackend()
    await backend.setResults([
        DiarizationRange(speakerID: "a", startOffset: 0, endOffset: 1, qualityScore: 0.9),
        DiarizationRange(speakerID: "b", startOffset: 1, endOffset: 2, qualityScore: 0.9),
    ])
    let model = makeModel(store: store, backend: backend, segments: roomSegments())
    let session = TranscriptSession(
        startedAt: Date(timeIntervalSince1970: 100), endedAt: Date(timeIntervalSince1970: 160),
        status: .recording, captureTopology: .inPerson, expectedSpeakerCount: 4
    )
    let recovery = try await writeRoomRecovery(session, to: store)

    try await finalize(model, session, recovery: recovery)

    #expect(await backend.processedFile?.path == recovery.microphoneAudioPath)
    #expect(await backend.processedOptions?.expectedSpeakerCount == 4)
    let saved = try #require(try await store.session(id: session.id))
    #expect(saved.captureTopology == .inPerson)
    #expect(saved.segments.map(\.source) == [.me, .me])
    #expect(saved.segments.map(\.speakerAssignment?.speakerID) == ["remote-1", "remote-2"])
    #expect(saved.speakerNames == ["remote-1": "Speaker 1", "remote-2": "Speaker 2"])
    #expect(saved.userEdits == "[00:00] Speaker 1: One\n[00:01] Speaker 2: two")
    #expect(model.finalizationWarnings[session.id] == nil)
    let retainedMicrophone = await store.retainedMicrophoneAudioURL(for: session.id)
    let retainedSystem = await store.retainedSystemAudioURL(for: session.id)
    #expect(!FileManager.default.fileExists(atPath: retainedMicrophone.path))
    #expect(!FileManager.default.fileExists(atPath: retainedSystem.path))
    #expect(model.canToggleDiarization)
}

// TSK-207: Remote calls keep diarizing the system track without a speaker-count constraint.
@MainActor
@Test func callFinalizationDiarizesSystemTrackWithoutSpeakerCount() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let store = SessionStore(baseURL: root)
    let backend = RecordingDiarizationBackend()
    await backend.setResults([DiarizationRange(speakerID: "a", startOffset: 0, endOffset: 2, qualityScore: 0.9)])
    let model = makeModel(store: store, backend: backend, segments: roomSegments())
    let session = TranscriptSession(status: .recording)
    let recovery = try await writeRoomRecovery(session, to: store, systemAudibleSeconds: meetingSeconds)

    try await finalize(model, session, recovery: recovery)

    #expect(await backend.processedFile?.path == recovery.systemAudioPath)
    #expect(await backend.processedOptions == DiarizationOptions())
    let saved = try #require(try await store.session(id: session.id))
    #expect(saved.userEdits == "[00:00] Me: One two")
    #expect(model.finalizationWarnings[session.id] == nil)
}

// TSK-207: A call whose system track was silent warns and keeps both tracks for a later re-run.
@MainActor
@Test func callModeWithSilentSystemTrackWarnsAndRetainsBothTracks() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let store = SessionStore(baseURL: root)
    let backend = RecordingDiarizationBackend()
    let model = makeModel(store: store, backend: backend, segments: roomSegments())
    let session = TranscriptSession(status: .recording)
    let recovery = try await writeRoomRecovery(session, to: store)

    try await finalize(model, session, recovery: recovery)

    #expect(model.finalizationWarnings[session.id]?.contains(CaptureTopologyAdvisor.callModeMismatchWarning) == true)
    let retainedMicrophone = await store.retainedMicrophoneAudioURL(for: session.id)
    let retainedSystem = await store.retainedSystemAudioURL(for: session.id)
    #expect(FileManager.default.fileExists(atPath: retainedMicrophone.path))
    #expect(FileManager.default.fileExists(atPath: retainedSystem.path))
}

// TSK-207: An in-person session whose system track carried sound is flagged.
@MainActor
@Test func inPersonWithAudibleSystemTrackWarns() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let store = SessionStore(baseURL: root)
    let backend = RecordingDiarizationBackend()
    let model = makeModel(store: store, backend: backend, segments: roomSegments())
    let session = TranscriptSession(status: .recording, captureTopology: .inPerson, expectedSpeakerCount: 2)
    let recovery = try await writeRoomRecovery(session, to: store, systemAudibleSeconds: meetingSeconds)

    try await finalize(model, session, recovery: recovery)

    #expect(model.finalizationWarnings[session.id]?.contains(CaptureTopologyAdvisor.inPersonMismatchWarning) == true)
}

// TSK-207: A two-second chime on the system track during a room meeting is not a mismatch and retains nothing.
@MainActor
@Test func inPersonIgnoresBriefSystemSoundsAndRetainsNothing() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let store = SessionStore(baseURL: root)
    let backend = RecordingDiarizationBackend()
    await backend.setResults([DiarizationRange(speakerID: "a", startOffset: 0, endOffset: 2, qualityScore: 0.9)])
    let model = makeModel(store: store, backend: backend, segments: roomSegments())
    let session = TranscriptSession(status: .recording, captureTopology: .inPerson, expectedSpeakerCount: 2)
    let recovery = try await writeRoomRecovery(session, to: store, systemAudibleSeconds: 2)

    try await finalize(model, session, recovery: recovery)

    #expect(model.finalizationWarnings[session.id] == nil)
    let retainedMicrophone = await store.retainedMicrophoneAudioURL(for: session.id)
    let retainedSystem = await store.retainedSystemAudioURL(for: session.id)
    #expect(!FileManager.default.fileExists(atPath: retainedMicrophone.path))
    #expect(!FileManager.default.fileExists(atPath: retainedSystem.path))
}

// TSK-207: Coaching hard-codes the microphone as "Me", so it stays off for rooms rather than being wrong.
@MainActor
@Test func coachingCannotBeEnabledForInPersonSessions() {
    let model = AppModel(
        automaticallyBootstrap: false,
        coachingProviderFactory: { _ in InPersonNoOpCoachingProvider() }
    )
    model.currentSession = TranscriptSession(status: .recording, captureTopology: .inPerson, expectedSpeakerCount: 3)
    model.state = .recording

    model.enableCoaching()

    #expect(model.isInPersonSession)
    #expect(!model.canEnableCoaching)
    #expect(model.coachingMode == .disabled)
    #expect(model.currentSession?.coaching == nil)
    #expect(model.statusMessage == "Coaching is unavailable for in-person meetings.")
}

@Test func diarizationOptionsCarrySpeakerCountOnlyForInPersonSessions() {
    let room = TranscriptSession(status: .ready, captureTopology: .inPerson, expectedSpeakerCount: 5)
    let call = TranscriptSession(status: .ready, expectedSpeakerCount: 5)

    #expect(AppModel.diarizationOptions(for: room).expectedSpeakerCount == 5)
    #expect(AppModel.diarizationOptions(for: call).expectedSpeakerCount == nil)
    #expect(AppModel.clampedSpeakerCount(1) == 2)
    #expect(AppModel.clampedSpeakerCount(7) == 7)
    #expect(AppModel.clampedSpeakerCount(40) == 12)
}

@MainActor
@Test func diarizedAudioURLFollowsTopologyAndSpeakerCountIsClampedOnAssignment() {
    let model = AppModel(
        automaticallyBootstrap: false,
        coachingProviderFactory: { _ in InPersonNoOpCoachingProvider() }
    )
    let microphone = URL(fileURLWithPath: "/tmp/microphone.caf")
    let system = URL(fileURLWithPath: "/tmp/system.caf")

    #expect(AppModel.diarizedAudioURL(for: .inPerson, microphone: microphone, system: system) == microphone)
    #expect(AppModel.diarizedAudioURL(for: .remoteCall, microphone: microphone, system: system) == system)
    model.inPersonSpeakerCount = 99
    #expect(model.inPersonSpeakerCount == 12)
}

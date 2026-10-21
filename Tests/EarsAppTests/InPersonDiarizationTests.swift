import AVFoundation
import EarsCore
import Foundation
import Testing
@testable import Ears
@testable import EarsDiarization

private actor RecordingDiarizationBackend: SpeakerDiarizationBackend {
    enum Failure: Error { case requested }

    private(set) var processedFile: URL?
    private(set) var processedOptions: DiarizationOptions?
    private(set) var prepared = false
    var results: [DiarizationRange] = []
    var failDiarization = false
    var failPreparation = false

    func prepareModels(allowDownload: Bool) async throws {
        if failPreparation { throw Failure.requested }
        prepared = true
    }

    func diarize(fileURL: URL, options: DiarizationOptions) async throws -> [DiarizationRange] {
        processedFile = fileURL
        processedOptions = options
        if failDiarization { throw Failure.requested }
        return results
    }

    func resetSession() async {}

    func setResults(_ results: [DiarizationRange]) { self.results = results }
    func setFailDiarization(_ fail: Bool) { failDiarization = fail }
    func setFailPreparation(_ fail: Bool) { failPreparation = fail }
}

private let preferenceKey = "EarsPreferredDiarizationEngine"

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
    sortformer: RecordingDiarizationBackend? = nil,
    segments: [TranscriptSegment]
) -> AppModel {
    var sortformerFactory: (@Sendable () -> any SpeakerDiarizationBackend)?
    if let sortformer {
        sortformerFactory = { sortformer }
    }
    return AppModel(
        sessionStore: store,
        automaticallyBootstrap: false,
        coachingFeatureEnabled: true,
        coachingProviderFactory: { _ in InPersonNoOpCoachingProvider() },
        finalizeTranscript: { _, _, _ in
            TranscriptionFinalization(segments: segments, usedAuthoritativePass: true, warning: nil, latencies: [:])
        },
        diarizationBackend: { backend },
        sortformerDiarizationBackend: sortformerFactory
    )
}

private func twoSpeakerRanges() -> [DiarizationRange] {
    [
        DiarizationRange(speakerID: "hybrid-0", startOffset: 0, endOffset: 1, qualityScore: 0.9),
        DiarizationRange(speakerID: "hybrid-1", startOffset: 1, endOffset: 2, qualityScore: 0.9),
    ]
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
    #expect(saved.diarizationEngine == .fluidAudioVBx)
    #expect(model.finalizationWarnings[session.id] == nil)
    let retainedMicrophone = await store.retainedMicrophoneAudioURL(for: session.id)
    let retainedSystem = await store.retainedSystemAudioURL(for: session.id)
    #expect(!FileManager.default.fileExists(atPath: retainedMicrophone.path))
    #expect(!FileManager.default.fileExists(atPath: retainedSystem.path))
    #expect(model.canToggleDiarization)
}

// TSK-71: With Sortformer as the default, an in-person session runs it on the microphone with the count as a cap.
@MainActor
@Test func inPersonFinalizationRunsSortformerOnMicrophoneWithSpeakerCap() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    defer { UserDefaults.standard.removeObject(forKey: preferenceKey) }
    let store = SessionStore(baseURL: root)
    let vbx = RecordingDiarizationBackend()
    let sortformer = RecordingDiarizationBackend()
    await sortformer.setResults(twoSpeakerRanges())
    let model = makeModel(store: store, backend: vbx, sortformer: sortformer, segments: roomSegments())
    model.preferredDiarizationEngine = .sortformerHybrid
    let session = TranscriptSession(
        startedAt: Date(timeIntervalSince1970: 100), endedAt: Date(timeIntervalSince1970: 160),
        status: .recording, captureTopology: .inPerson, expectedSpeakerCount: 4
    )
    let recovery = try await writeRoomRecovery(session, to: store)

    #expect(await model.prepareDiarizersForSession() == nil)
    try await finalize(model, session, recovery: recovery)

    #expect(await sortformer.processedFile?.path == recovery.microphoneAudioPath)
    #expect(await sortformer.processedOptions?.expectedSpeakerCount == 4)
    #expect(await vbx.processedFile == nil)
    let saved = try #require(try await store.session(id: session.id))
    #expect(saved.diarizationEngine == .sortformerHybrid)
    #expect(saved.segments.map(\.speakerAssignment?.speakerID) == ["remote-1", "remote-2"])
    #expect(saved.userEdits == "[00:00] Speaker 1: One\n[00:01] Speaker 2: two")
    #expect(model.finalizationWarnings[session.id] == nil)
    let retainedMicrophone = await store.retainedMicrophoneAudioURL(for: session.id)
    #expect(!FileManager.default.fileExists(atPath: retainedMicrophone.path))
}

// TSK-71: A call runs Sortformer on the system track without a speaker cap.
@MainActor
@Test func callFinalizationRunsSortformerOnSystemTrackWithoutCap() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    defer { UserDefaults.standard.removeObject(forKey: preferenceKey) }
    let store = SessionStore(baseURL: root)
    let vbx = RecordingDiarizationBackend()
    let sortformer = RecordingDiarizationBackend()
    await sortformer.setResults([DiarizationRange(speakerID: "hybrid-0", startOffset: 0, endOffset: 2, qualityScore: 0.9)])
    let model = makeModel(store: store, backend: vbx, sortformer: sortformer, segments: roomSegments())
    model.preferredDiarizationEngine = .sortformerHybrid
    let session = TranscriptSession(status: .recording)
    let recovery = try await writeRoomRecovery(session, to: store, systemAudibleSeconds: meetingSeconds)

    #expect(await model.prepareDiarizersForSession() == nil)
    try await finalize(model, session, recovery: recovery)

    #expect(await sortformer.processedFile?.path == recovery.systemAudioPath)
    #expect(await sortformer.processedOptions == DiarizationOptions())
    #expect(await vbx.processedFile == nil)
    let saved = try #require(try await store.session(id: session.id))
    #expect(saved.diarizationEngine == .sortformerHybrid)
    #expect(model.finalizationWarnings[session.id] == nil)
}

// TSK-71: Choosing Standard VBx in Settings skips Sortformer entirely.
@MainActor
@Test func standardVBxPreferenceSkipsSortformer() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    defer { UserDefaults.standard.removeObject(forKey: preferenceKey) }
    let store = SessionStore(baseURL: root)
    let vbx = RecordingDiarizationBackend()
    await vbx.setResults(twoSpeakerRanges())
    let sortformer = RecordingDiarizationBackend()
    await sortformer.setResults(twoSpeakerRanges())
    let model = makeModel(store: store, backend: vbx, sortformer: sortformer, segments: roomSegments())
    model.preferredDiarizationEngine = .fluidAudioVBx
    let session = TranscriptSession(status: .recording, captureTopology: .inPerson, expectedSpeakerCount: 2)
    let recovery = try await writeRoomRecovery(session, to: store)

    #expect(await model.prepareDiarizersForSession() == nil)
    try await finalize(model, session, recovery: recovery)

    #expect(await sortformer.prepared == false)
    #expect(await sortformer.processedFile == nil)
    #expect(await vbx.processedFile?.path == recovery.microphoneAudioPath)
    let saved = try #require(try await store.session(id: session.id))
    #expect(saved.diarizationEngine == .fluidAudioVBx)
    #expect(model.finalizationWarnings[session.id] == nil)
}

// TSK-71: A Sortformer failure falls back to VBx visibly and keeps the diarized track for a retry.
@MainActor
@Test func sortformerFailureFallsBackToVBxWithWarningAndRetainsTrack() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    defer { UserDefaults.standard.removeObject(forKey: preferenceKey) }
    let store = SessionStore(baseURL: root)
    let vbx = RecordingDiarizationBackend()
    await vbx.setResults(twoSpeakerRanges())
    let sortformer = RecordingDiarizationBackend()
    await sortformer.setFailDiarization(true)
    let model = makeModel(store: store, backend: vbx, sortformer: sortformer, segments: roomSegments())
    model.preferredDiarizationEngine = .sortformerHybrid
    let session = TranscriptSession(status: .recording, captureTopology: .inPerson, expectedSpeakerCount: 2)
    let recovery = try await writeRoomRecovery(session, to: store)

    #expect(await model.prepareDiarizersForSession() == nil)
    try await finalize(model, session, recovery: recovery)

    #expect(await sortformer.processedFile?.path == recovery.microphoneAudioPath)
    #expect(await vbx.processedFile?.path == recovery.microphoneAudioPath)
    let saved = try #require(try await store.session(id: session.id))
    #expect(saved.diarizationEngine == .fluidAudioVBx)
    #expect(saved.segments.map(\.speakerAssignment?.speakerID) == ["remote-1", "remote-2"])
    #expect(
        model.finalizationWarnings[session.id]?
            .contains("Sortformer speaker analysis failed; standard VBx analysis was used.") == true
    )
    let retainedMicrophone = await store.retainedMicrophoneAudioURL(for: session.id)
    let retainedSystem = await store.retainedSystemAudioURL(for: session.id)
    #expect(FileManager.default.fileExists(atPath: retainedMicrophone.path))
    #expect(!FileManager.default.fileExists(atPath: retainedSystem.path))
}

// TSK-71: A Sortformer pass that finds no speech hands off to VBx without retaining audio.
@MainActor
@Test func sortformerEmptyResultFallsBackToVBx() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    defer { UserDefaults.standard.removeObject(forKey: preferenceKey) }
    let store = SessionStore(baseURL: root)
    let vbx = RecordingDiarizationBackend()
    await vbx.setResults(twoSpeakerRanges())
    let sortformer = RecordingDiarizationBackend()
    let model = makeModel(store: store, backend: vbx, sortformer: sortformer, segments: roomSegments())
    model.preferredDiarizationEngine = .sortformerHybrid
    let session = TranscriptSession(status: .recording, captureTopology: .inPerson, expectedSpeakerCount: 2)
    let recovery = try await writeRoomRecovery(session, to: store)

    #expect(await model.prepareDiarizersForSession() == nil)
    try await finalize(model, session, recovery: recovery)

    #expect(await vbx.processedFile?.path == recovery.microphoneAudioPath)
    let saved = try #require(try await store.session(id: session.id))
    #expect(saved.diarizationEngine == .fluidAudioVBx)
    #expect(saved.segments.map(\.speakerAssignment?.speakerID) == ["remote-1", "remote-2"])
    #expect(
        model.finalizationWarnings[session.id]?
            .contains("Sortformer speaker analysis found no speech; standard VBx analysis was used.") == true
    )
    let retainedMicrophone = await store.retainedMicrophoneAudioURL(for: session.id)
    #expect(!FileManager.default.fileExists(atPath: retainedMicrophone.path))
}

// TSK-71: When the Sortformer model cannot load, the session is prepared for VBx and says so.
@MainActor
@Test func sortformerPreparationFailureFallsBackToVBx() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    defer { UserDefaults.standard.removeObject(forKey: preferenceKey) }
    let store = SessionStore(baseURL: root)
    let vbx = RecordingDiarizationBackend()
    await vbx.setResults(twoSpeakerRanges())
    let sortformer = RecordingDiarizationBackend()
    await sortformer.setFailPreparation(true)
    let model = makeModel(store: store, backend: vbx, sortformer: sortformer, segments: roomSegments())
    model.preferredDiarizationEngine = .sortformerHybrid
    let session = TranscriptSession(status: .recording, captureTopology: .inPerson, expectedSpeakerCount: 2)
    let recovery = try await writeRoomRecovery(session, to: store)

    let warning = await model.prepareDiarizersForSession()
    #expect(warning == "Sortformer speaker analysis is unavailable; standard VBx analysis will be used.")
    try await finalize(model, session, recovery: recovery)

    #expect(await sortformer.processedFile == nil)
    #expect(await vbx.processedFile?.path == recovery.microphoneAudioPath)
    let saved = try #require(try await store.session(id: session.id))
    #expect(saved.diarizationEngine == .fluidAudioVBx)
    #expect(model.finalizationWarnings[session.id] == nil)
}

// TSK-71: The engine preference defaults to Sortformer and persists across launches.
@MainActor
@Test func diarizationEnginePreferencePersistsAndDefaultsToSortformer() {
    UserDefaults.standard.removeObject(forKey: preferenceKey)
    defer { UserDefaults.standard.removeObject(forKey: preferenceKey) }
    let first = AppModel(automaticallyBootstrap: false, coachingFeatureEnabled: true, coachingProviderFactory: { _ in InPersonNoOpCoachingProvider() })
    #expect(first.preferredDiarizationEngine == .sortformerHybrid)

    first.preferredDiarizationEngine = .fluidAudioVBx

    let second = AppModel(automaticallyBootstrap: false, coachingFeatureEnabled: true, coachingProviderFactory: { _ in InPersonNoOpCoachingProvider() })
    #expect(second.preferredDiarizationEngine == .fluidAudioVBx)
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
    #expect(saved.diarizationEngine == .fluidAudioVBx)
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
        coachingFeatureEnabled: true,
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

@Test func diarizationOptionsCarrySpeakerCountOnlyForTheLegacyInPersonMicrophone() {
    let room = TranscriptSession(status: .ready, captureTopology: .inPerson, expectedSpeakerCount: 5)
    let call = TranscriptSession(status: .ready, expectedSpeakerCount: 5)
    let automatic = TranscriptSession(status: .ready, captureTopology: .automatic, expectedSpeakerCount: 5)

    #expect(AppModel.diarizationOptions(for: room, source: .me).expectedSpeakerCount == 5)
    #expect(AppModel.diarizationOptions(for: call, source: .others).expectedSpeakerCount == nil)
    #expect(AppModel.diarizationOptions(for: automatic, source: .me).expectedSpeakerCount == nil)
    #expect(AppModel.diarizationOptions(for: automatic, source: .others).expectedSpeakerCount == nil)
}

@Test func diarizedTracksFollowTopologyAndTranscribedSpeech() {
    let microphone = URL(fileURLWithPath: "/tmp/microphone.caf")
    let system = URL(fileURLWithPath: "/tmp/system.caf")
    let room = TranscriptSegment(source: .me, startOffset: 0, endOffset: 4, text: "Room", isFinal: true)
    let remote = TranscriptSegment(source: .others, startOffset: 5, endOffset: 9, text: "Remote", isFinal: true)
    let chime = TranscriptSegment(source: .others, startOffset: 10, endOffset: 10.5, text: "Ding", isFinal: true)

    #expect(AppModel.audioURL(for: .me, microphone: microphone, system: system) == microphone)
    #expect(AppModel.audioURL(for: .others, microphone: microphone, system: system) == system)
    // Legacy modes always analyse their one track, speech or not.
    #expect(AppModel.diarizationSources(for: .inPerson, segments: []) == [.me])
    #expect(AppModel.diarizationSources(for: .remoteCall, segments: []) == [.others])
    // Automatic sessions analyse each track that carried enough speech.
    #expect(AppModel.diarizationSources(for: .automatic, segments: [room]) == [.me])
    #expect(AppModel.diarizationSources(for: .automatic, segments: [room, chime]) == [.me])
    #expect(AppModel.diarizationSources(for: .automatic, segments: [room, remote]) == [.others, .me])
    #expect(AppModel.diarizationSources(for: .automatic, segments: []).isEmpty)
}

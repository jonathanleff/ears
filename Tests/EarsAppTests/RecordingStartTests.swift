import EarsCore
import EarsDiarization
import Foundation
import Testing
@testable import Ears

private let preferenceKey = "EarsPreferredDiarizationEngine"

/// Stands in for AudioCaptureService. It writes the two recovery files the real service
/// creates, notes whether the recovery record already existed when capture started,
/// and delivers the chunks a test hands it through the handler AppModel registered.
/// Like the real service, it reports its microphone start delay only while capture runs.
private final class FakeAudioCapture: AudioCapturing, @unchecked Sendable {
    private let lock = NSLock()
    private let startError: Error?
    private let startDelay: TimeInterval?
    private var handler: (@Sendable (AudioChunk) -> Void)?
    private var eventHandler: (@Sendable (AudioCaptureDiagnosticEvent) -> Void)?
    private var starts = 0
    private var stops = 0
    private var recoveryExistedAtStart = false
    private var isRunning = false

    init(startError: Error? = nil, microphoneStartDelay: TimeInterval? = nil) {
        self.startError = startError
        startDelay = microphoneStartDelay
    }

    var startCount: Int { lock.withLock { starts } }
    var stopCount: Int { lock.withLock { stops } }
    var recoveryRecordPrecededStart: Bool { lock.withLock { recoveryExistedAtStart } }
    var microphoneStartDelay: TimeInterval? { lock.withLock { isRunning ? startDelay : nil } }

    func start(
        microphoneURL: URL,
        systemURL: URL,
        handler: @escaping @Sendable (AudioChunk) -> Void,
        failureHandler: @escaping @Sendable (String) -> Void,
        eventHandler: @escaping @Sendable (AudioCaptureDiagnosticEvent) -> Void
    ) async throws {
        let manifest = microphoneURL.deletingLastPathComponent().appendingPathComponent("recovery.json")
        let recoveryExists = FileManager.default.fileExists(atPath: manifest.path)
        lock.withLock {
            starts += 1
            recoveryExistedAtStart = recoveryExists
        }
        if let startError { throw startError }
        try Data("microphone".utf8).write(to: microphoneURL)
        try Data("system".utf8).write(to: systemURL)
        lock.withLock {
            self.handler = handler
            self.eventHandler = eventHandler
            isRunning = true
        }
    }

    func stop() async throws {
        lock.withLock {
            handler = nil
            eventHandler = nil
            stops += 1
            isRunning = false
        }
    }

    func deliver(_ chunk: AudioChunk) {
        lock.withLock { handler }?(chunk)
    }

    func emit(_ event: AudioCaptureDiagnosticEvent) {
        lock.withLock { eventHandler }?(event)
    }
}

private enum TestFailure: LocalizedError {
    case modelLoad
    case capture

    var errorDescription: String? {
        switch self {
        case .modelLoad: "Test model load failure"
        case .capture: "Test capture failure"
        }
    }
}

/// Holds a recording's model load open until the test finishes or fails it.
@MainActor
private final class SuspendedModelLoad {
    private var pending: CheckedContinuation<Void, Error>?
    private(set) var transcriber: LocalTranscriptionService?
    private(set) var finished = false

    var isWaiting: Bool { pending != nil }

    func load(_ transcriber: LocalTranscriptionService) async throws {
        self.transcriber = transcriber
        try await withCheckedThrowingContinuation { pending = $0 }
        finished = true
    }

    func finish() {
        pending?.resume()
        pending = nil
    }

    func fail() {
        pending?.resume(throwing: TestFailure.modelLoad)
        pending = nil
    }
}

/// Holds live transcription on its next chunk once armed, so a test can act while the
/// chunks buffered during a model load are still draining.
@MainActor
private final class LiveIngestGate {
    private var armed = false
    private var pending: CheckedContinuation<Void, Never>?

    var isHolding: Bool { pending != nil }

    func arm() { armed = true }

    func pass() async {
        guard armed else { return }
        armed = false
        await withCheckedContinuation { pending = $0 }
    }

    func release() {
        pending?.resume()
        pending = nil
    }
}

/// Records each finalization request and whether the model had loaded by then.
@MainActor
private final class FinalizationRecorder {
    private(set) var requests: [(transcriber: LocalTranscriptionService, modelLoaded: Bool, microphone: URL?)] = []

    func record(_ transcriber: LocalTranscriptionService, modelLoaded: Bool, microphone: URL?) {
        requests.append((transcriber, modelLoaded, microphone))
    }
}

private actor StubDiarizationBackend: SpeakerDiarizationBackend {
    private let ranges: [DiarizationRange]

    init(ranges: [DiarizationRange] = []) {
        self.ranges = ranges
    }

    func prepareModels(allowDownload: Bool) async throws {}
    func diarize(fileURL: URL, options: DiarizationOptions) async throws -> [DiarizationRange] { ranges }
    func resetSession() async {}
}

@MainActor
private func makeRecordingModel(
    store: SessionStore,
    capture: FakeAudioCapture,
    modelLoad: SuspendedModelLoad,
    finalizations: FinalizationRecorder = FinalizationRecorder(),
    liveIngest: LiveIngestGate? = nil
) -> AppModel {
    let model = AppModel(
        sessionStore: store,
        automaticallyBootstrap: false,
        finalizeTranscript: { transcriber, microphone, _ in
            finalizations.record(transcriber, modelLoaded: modelLoad.finished, microphone: microphone)
            // Long enough for an automatic session to diarize the microphone
            // (SessionSpeakerAttribution.minimumDiarizedSpeechSeconds).
            return TranscriptionFinalization(
                segments: [TranscriptSegment(source: .me, startOffset: 0, endOffset: 4, text: "Opening words", isFinal: true)],
                usedAuthoritativePass: true,
                warning: nil,
                latencies: [:]
            )
        },
        diarizationBackend: { StubDiarizationBackend() },
        sortformerDiarizationBackend: {
            StubDiarizationBackend(ranges: [
                DiarizationRange(speakerID: "hybrid-0", startOffset: 0, endOffset: 4, qualityScore: 0.9),
            ])
        },
        capture: capture,
        loadTranscriptionModel: { transcriber, _ in try await modelLoad.load(transcriber) },
        ingestLiveChunk: { transcriber, chunk in
            await liveIngest?.pass()
            return try await transcriber.ingest(chunk)
        },
        hasMicrophonePermission: { true }
    )
    model.modelFolder = URL(fileURLWithPath: "/unused/whisper-model", isDirectory: true)
    model.preferredDiarizationEngine = .sortformerHybrid
    return model
}

private func chunk(_ source: AudioSource, at timestamp: TimeInterval, level: Float) -> AudioChunk {
    AudioChunk(source: source, samples: Array(repeating: level, count: 8_000), timestamp: timestamp)
}

@MainActor
private func waitUntil(_ condition: @MainActor () async -> Bool) async throws {
    let deadline = ContinuousClock.now.advanced(by: .seconds(5))
    while !(await condition()), ContinuousClock.now < deadline {
        try await Task.sleep(for: .milliseconds(10))
    }
}

/// Starts a recording and waits until capture runs while the model load is still held.
@MainActor
private func startWhileModelLoads(
    _ model: AppModel,
    capture: FakeAudioCapture,
    modelLoad: SuspendedModelLoad
) async throws -> UUID {
    model.startRecording()
    try await waitUntil { capture.startCount == 1 && modelLoad.isWaiting }
    #expect(capture.startCount == 1)
    #expect(modelLoad.isWaiting)
    return try #require(model.currentSession?.id)
}

/// Delivers one chunk and waits for AppModel to buffer it, so chunks keep their order.
@MainActor
private func deliverWhileLoading(_ chunk: AudioChunk, to model: AppModel, through capture: FakeAudioCapture) async throws {
    let count = model.bufferedLiveChunks?.count ?? 0
    capture.deliver(chunk)
    try await waitUntil { model.bufferedLiveChunks?.count == count + 1 }
    #expect(model.bufferedLiveChunks?.count == count + 1)
}

@MainActor
@Test func captureStartsBeforeTheModelLoadsAndBufferedChunksReachTheTranscriberAfterItsReset() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    defer { UserDefaults.standard.removeObject(forKey: preferenceKey) }
    let store = SessionStore(baseURL: root)
    let capture = FakeAudioCapture()
    let modelLoad = SuspendedModelLoad()
    let model = makeRecordingModel(store: store, capture: capture, modelLoad: modelLoad)

    _ = try await startWhileModelLoads(model, capture: capture, modelLoad: modelLoad)
    #expect(capture.recoveryRecordPrecededStart)
    #expect(model.state == .recording)
    #expect(model.statusMessage == AppModel.loadingModelWhileRecordingMessage)
    let transcriber = try #require(modelLoad.transcriber)
    // Audio an earlier recording left on these engines; the reset must clear it.
    _ = try await transcriber.ingest(chunk(.me, at: 0, level: 0.9))

    let early = [chunk(.me, at: 0, level: 0.1), chunk(.others, at: 0, level: 0.2), chunk(.me, at: 0.5, level: 0.3)]
    for liveChunk in early {
        try await deliverWhileLoading(liveChunk, to: model, through: capture)
    }
    #expect(model.bufferedLiveChunks?.map(\.timestamp) == [0, 0, 0.5])
    #expect(await transcriber.liveWindow(for: .others)?.samples.isEmpty != false)

    modelLoad.finish()
    try await waitUntil { model.bufferedLiveChunks == nil }
    #expect(model.bufferedLiveChunks == nil)
    #expect(model.statusMessage == "Recording system audio and microphone")
    let microphone = try #require(await transcriber.liveWindow(for: .me))
    #expect(microphone.startTime == 0)
    #expect(microphone.samples == early[0].samples + early[2].samples)
    #expect(await transcriber.liveWindow(for: .others)?.samples == early[1].samples)

    // Once the model is ready, chunks go straight to the transcriber.
    let late = chunk(.others, at: 0.5, level: 0.4)
    capture.deliver(late)
    try await waitUntil { await transcriber.liveWindow(for: .others)?.samples.count == 16_000 }
    #expect(await transcriber.liveWindow(for: .others)?.samples == early[1].samples + late.samples)
    #expect(model.statusMessage == "Recording system audio and microphone")

    model.stopRecording()
    try await waitUntil { model.state == .ready }
    #expect(model.state == .ready)
    #expect(capture.stopCount == 1)
}

@MainActor
@Test func stoppingWhileTheModelLoadsFinalizesOnceItHasLoaded() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    defer { UserDefaults.standard.removeObject(forKey: preferenceKey) }
    let store = SessionStore(baseURL: root)
    let capture = FakeAudioCapture(microphoneStartDelay: 0.25)
    let modelLoad = SuspendedModelLoad()
    let finalizations = FinalizationRecorder()
    let model = makeRecordingModel(store: store, capture: capture, modelLoad: modelLoad, finalizations: finalizations)

    let sessionID = try await startWhileModelLoads(model, capture: capture, modelLoad: modelLoad)
    try await deliverWhileLoading(chunk(.me, at: 0, level: 0.3), to: model, through: capture)
    let microphoneURL = try await store.audioURLs(for: sessionID).microphone

    model.stopRecording()
    try await waitUntil { !model.isStoppingCapture }
    #expect(capture.stopCount == 1)
    #expect(model.state == .finalizing)
    #expect(model.canStart)
    #expect(model.finalizingSessions.map(\.id) == [sessionID])
    #expect(model.bufferedLiveChunks == nil)
    try await Task.sleep(for: .milliseconds(50))
    #expect(finalizations.requests.isEmpty)

    modelLoad.finish()
    try await waitUntil { model.finalizingSessions.isEmpty }
    #expect(model.finalizingSessions.isEmpty)
    let request = try #require(finalizations.requests.first)
    #expect(finalizations.requests.count == 1)
    #expect(request.modelLoaded)
    #expect(request.transcriber === modelLoad.transcriber)
    #expect(request.microphone == microphoneURL)
    // The chunk captured before Stop reaches the transcript through the recovery file,
    // not through the live decoder.
    #expect(await request.transcriber.liveWindow(for: .me)?.samples.isEmpty != false)
    #expect(model.state == .ready)
    #expect(capture.stopCount == 1)
    let saved = try #require(try await store.session(id: sessionID))
    #expect(saved.userEdits?.contains("Opening words") == true)
    // The engine comes from this recording's own preparation.
    #expect(saved.diarizationEngine == .sortformerHybrid)
    // Stop read the capture's start gap for the echo filter before stopping it.
    #expect(saved.microphoneStartDelay == 0.25)
}

@MainActor
@Test func modelLoadFailureAfterCaptureStartedStopsCaptureAndKeepsTheRecovery() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    defer { UserDefaults.standard.removeObject(forKey: preferenceKey) }
    let store = SessionStore(baseURL: root)
    let capture = FakeAudioCapture(microphoneStartDelay: 0.25)
    let modelLoad = SuspendedModelLoad()
    let finalizations = FinalizationRecorder()
    let model = makeRecordingModel(store: store, capture: capture, modelLoad: modelLoad, finalizations: finalizations)

    let sessionID = try await startWhileModelLoads(model, capture: capture, modelLoad: modelLoad)
    try await deliverWhileLoading(chunk(.me, at: 0, level: 0.3), to: model, through: capture)

    modelLoad.fail()
    try await waitUntil { !model.isRecording && !model.isStoppingCapture }
    #expect(capture.stopCount == 1)
    #expect(model.state == .failed("Test model load failure"))
    #expect(model.statusMessage == "Test model load failure")
    #expect(model.bufferedLiveChunks == nil)
    #expect(model.canStart)
    #expect(model.finalizingSessions.isEmpty)
    #expect(finalizations.requests.isEmpty)
    let recovery = try #require(model.recoveries.first { $0.session.id == sessionID })
    #expect(recovery.failureReason == "Test model load failure")
    // Recovering this audio later needs the capture's start gap for the echo filter.
    #expect(recovery.session.microphoneStartDelay == 0.25)
    #expect(FileManager.default.fileExists(atPath: recovery.microphoneAudioPath))
    #expect(FileManager.default.fileExists(atPath: recovery.systemAudioPath))
    #expect(try await store.session(id: sessionID) == nil)
}

@MainActor
@Test func modelLoadFailureAfterStopFailsFinalizationAndKeepsTheRecovery() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    defer { UserDefaults.standard.removeObject(forKey: preferenceKey) }
    let store = SessionStore(baseURL: root)
    let capture = FakeAudioCapture(microphoneStartDelay: 0.25)
    let modelLoad = SuspendedModelLoad()
    let finalizations = FinalizationRecorder()
    let model = makeRecordingModel(store: store, capture: capture, modelLoad: modelLoad, finalizations: finalizations)

    let sessionID = try await startWhileModelLoads(model, capture: capture, modelLoad: modelLoad)
    try await deliverWhileLoading(chunk(.me, at: 0, level: 0.3), to: model, through: capture)
    model.stopRecording()
    try await waitUntil { !model.isStoppingCapture }
    #expect(model.finalizingSessions.map(\.id) == [sessionID])

    modelLoad.fail()
    // The failed session leaves finalizingSessions before refreshLibrary() reloads
    // recoveries, so wait for the reloaded record too.
    try await waitUntil {
        model.finalizingSessions.isEmpty && model.recoveries.contains { $0.session.id == sessionID }
    }
    #expect(model.finalizingSessions.isEmpty)
    #expect(finalizations.requests.isEmpty)
    #expect(capture.stopCount == 1)
    #expect(model.state == .failed("Test model load failure"))
    #expect(model.backgroundFinalizationErrors[sessionID]?.contains("Test model load failure") == true)
    let recovery = try #require(model.recoveries.first { $0.session.id == sessionID })
    #expect(recovery.failureReason == "Test model load failure")
    // Recovering this audio later needs the capture's start gap for the echo filter.
    #expect(recovery.session.microphoneStartDelay == 0.25)
    #expect(FileManager.default.fileExists(atPath: recovery.microphoneAudioPath))
    #expect(FileManager.default.fileExists(atPath: recovery.systemAudioPath))
    #expect(try await store.session(id: sessionID) == nil)
}

@MainActor
@Test func captureThatCannotStartLoadsNoModelAndKeepsTheDraftContext() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    defer { UserDefaults.standard.removeObject(forKey: preferenceKey) }
    let store = SessionStore(baseURL: root)
    let capture = FakeAudioCapture(startError: TestFailure.capture)
    let modelLoad = SuspendedModelLoad()
    let model = makeRecordingModel(store: store, capture: capture, modelLoad: modelLoad)
    let draft = CallContext(meetingPurpose: "Planning")
    model.applyOneSessionContext(draft)

    model.startRecording()
    try await waitUntil { model.state == .failed("Test capture failure") && !model.isStoppingCapture }
    #expect(model.state == .failed("Test capture failure"))
    #expect(model.statusMessage == "Test capture failure")
    #expect(capture.startCount == 1)
    #expect(capture.recoveryRecordPrecededStart)
    #expect(modelLoad.transcriber == nil)
    #expect(model.bufferedLiveChunks == nil)
    #expect(model.oneSessionCallContext == draft.normalized)
}

@MainActor
@Test func aMicrophoneRestartThatSucceedsClearsItsCaptureWarning() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    defer { UserDefaults.standard.removeObject(forKey: preferenceKey) }
    let store = SessionStore(baseURL: root)
    let capture = FakeAudioCapture()
    let modelLoad = SuspendedModelLoad()
    let liveIngest = LiveIngestGate()
    let model = makeRecordingModel(store: store, capture: capture, modelLoad: modelLoad, liveIngest: liveIngest)

    _ = try await startWhileModelLoads(model, capture: capture, modelLoad: modelLoad)
    capture.emit(.init(kind: .restartAttempt, severity: .warning, details: "Audio engine configuration change (attempt 1/2)"))
    try await waitUntil { model.statusMessage.hasPrefix("Capture warning:") }
    #expect(model.statusMessage == "Capture warning: Audio engine configuration change (attempt 1/2)")

    // Still loading, so the status goes back to saying so.
    capture.emit(.init(kind: .restartSucceeded, severity: .info, details: "Microphone capture restarted."))
    try await waitUntil { model.statusMessage == AppModel.loadingModelWhileRecordingMessage }
    #expect(model.statusMessage == AppModel.loadingModelWhileRecordingMessage)

    // A restart that recovers while the chunks buffered during the load are still
    // draining must not report the loaded model as loading.
    try await deliverWhileLoading(chunk(.me, at: 0, level: 0.1), to: model, through: capture)
    capture.emit(.init(kind: .restartAttempt, severity: .warning, details: "Audio engine configuration change (attempt 1/2)"))
    try await waitUntil { model.statusMessage.hasPrefix("Capture warning:") }
    liveIngest.arm()
    modelLoad.finish()
    try await waitUntil { liveIngest.isHolding }
    #expect(liveIngest.isHolding)
    #expect(model.bufferedLiveChunks != nil)
    capture.emit(.init(kind: .restartSucceeded, severity: .info, details: "Microphone capture restarted."))
    try await waitUntil { !model.statusMessage.hasPrefix("Capture warning:") }
    #expect(model.statusMessage == AppModel.recordingMessage)
    liveIngest.release()
    try await waitUntil { model.bufferedLiveChunks == nil }
    #expect(model.bufferedLiveChunks == nil)
    #expect(model.statusMessage == AppModel.recordingMessage)

    // Once the model is ready, a recovered restart shows the plain recording status.
    capture.emit(.init(kind: .restartAttempt, severity: .warning, details: "Audio engine configuration change (attempt 1/2)"))
    try await waitUntil { model.statusMessage.hasPrefix("Capture warning:") }
    capture.emit(.init(kind: .restartSucceeded, severity: .info, details: "Microphone capture restarted."))
    try await waitUntil { model.statusMessage == AppModel.recordingMessage }
    #expect(model.statusMessage == AppModel.recordingMessage)

    model.stopRecording()
    try await waitUntil { model.state == .ready }
    #expect(model.state == .ready)
}

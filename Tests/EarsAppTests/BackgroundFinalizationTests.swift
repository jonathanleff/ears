import Combine
import EarsCore
import Foundation
import Testing
@testable import Ears

@MainActor
private final class SuspendedFinalization {
    private var pending: [Int: CheckedContinuation<TranscriptionFinalization, Error>] = [:]
    private(set) var engines: [LocalTranscriptionService] = []

    func run(_ transcriber: LocalTranscriptionService) async throws -> TranscriptionFinalization {
        let index = engines.count
        engines.append(transcriber)
        return try await withCheckedThrowingContinuation { pending[index] = $0 }
    }

    func waitForRequests(_ count: Int) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while pending.count < count, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(pending.count == count)
    }

    func succeed(_ index: Int, text: String, warning: String? = nil) {
        pending.removeValue(forKey: index)?.resume(returning: TranscriptionFinalization(
            segments: [TranscriptSegment(source: .me, startOffset: 0, endOffset: 1, text: text, isFinal: true)],
            usedAuthoritativePass: true,
            warning: warning,
            latencies: [:]
        ))
    }

    func fail(_ index: Int) {
        pending.removeValue(forKey: index)?.resume(throwing: TestFailure.inference)
    }

    enum TestFailure: LocalizedError {
        case inference
        var errorDescription: String? { "Test inference failure" }
    }
}

private func stoppedSession(_ name: String) -> TranscriptSession {
    TranscriptSession(
        title: name,
        startedAt: Date(timeIntervalSince1970: 100),
        endedAt: Date(timeIntervalSince1970: 160),
        status: .recording,
        appliedCallContext: AppliedCallContext(
            context: CallContext(meetingPurpose: name),
            appliedAt: Date(timeIntervalSince1970: 99),
            source: .oneSession
        )
    )
}

private func writeRecovery(_ session: TranscriptSession, to store: SessionStore) async throws -> RecoveryRecord {
    let urls = try await store.audioURLs(for: session.id)
    let record = RecoveryRecord(
        session: session,
        microphoneAudioPath: urls.microphone.path,
        systemAudioPath: urls.system.path,
        audioActivityState: .meaningful
    )
    try Data("microphone \(session.id)".utf8).write(to: urls.microphone)
    try Data("system \(session.id)".utf8).write(to: urls.system)
    try await store.writeRecovery(record)
    return record
}

@MainActor
@Test func finalizationReleasesStartOnlyAfterCaptureStops() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let inference = SuspendedFinalization()
    let model = AppModel(
        sessionStore: SessionStore(baseURL: root),
        automaticallyBootstrap: false,
        finalizeTranscript: { transcriber, _, _ in try await inference.run(transcriber) }
    )
    let session = TranscriptSession(status: .recording)
    model.currentSession = session
    model.state = .recording

    // No live devices are attached; this exercises the real stop/ownership handoff.
    model.stopRecording()
    #expect(model.isStoppingCapture)
    #expect(!model.canStart)
    model.startRecording()
    #expect(model.state == .finalizing)
    #expect(model.currentSession?.id == session.id)
    try await inference.waitForRequests(1)
    #expect(!model.isStoppingCapture)
    #expect(model.canStart)
    #expect(model.finalizingSessions.map(\.id) == [session.id])

    model.setContextEditorPresented(true)
    #expect(!model.canStart)
    model.setContextEditorPresented(false)
    #expect(model.canStart)

    inference.succeed(0, text: "Finished meeting")
    let deadline = ContinuousClock.now.advanced(by: .seconds(5))
    while !model.finalizingSessions.isEmpty, ContinuousClock.now < deadline {
        try await Task.sleep(for: .milliseconds(10))
    }
    #expect(model.finalizingSessions.isEmpty)
    #expect(model.state == .ready)
    #expect(model.currentSession?.endedAt != nil)
    #expect(model.canStart)
}

@MainActor
@Test(arguments: [AppSessionState.preparing, .recording])
func olderCompletionPreservesNewRecordingAndItsRecoveryAudio(newState: AppSessionState) async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let store = SessionStore(baseURL: root)
    let inference = SuspendedFinalization()
    let model = AppModel(
        sessionStore: store, automaticallyBootstrap: false,
        finalizeTranscript: { transcriber, _, _ in try await inference.run(transcriber) }
    )
    let first = stoppedSession("First context")
    let recovery = try await writeRecovery(first, to: store)
    model.currentSession = first
    model.state = .finalizing
    let finishing = model.finalizeStoppedRecording(first, recovery: recovery)
    try await inference.waitForRequests(1)
    #expect(model.canStart)
    #expect(!model.canRecover(recovery))
    #expect(!model.delete(sessionIDs: [], recoveryIDs: [first.id]))

    let next = stoppedSession("Second context")
    let nextRecovery = try await writeRecovery(next, to: store)
    model.currentSession = next
    model.state = newState
    model.visibleSegments = [TranscriptSegment(source: .me, startOffset: 2, endOffset: 3, text: "New meeting", isFinal: false)]
    model.editedTranscript = "New meeting"
    model.elapsed = 42
    model.statusMessage = "Recording system audio and microphone"
    let visible = model.visibleSegments

    inference.succeed(0, text: "First meeting finished")
    await finishing.value

    #expect(model.state == newState)
    #expect(model.currentSession == next)
    #expect(model.visibleSegments == visible)
    #expect(model.editedTranscript == "New meeting")
    #expect(model.elapsed == 42)
    #expect(model.statusMessage == "Recording system audio and microphone")
    #expect(model.history.map(\.id) == [first.id])
    let saved = try #require(try await store.session(id: first.id))
    #expect(saved.appliedCallContext == first.appliedCallContext)
    #expect(saved.endedAt == first.endedAt)
    #expect(saved.userEdits?.contains("First meeting finished") == true)
    #expect(!FileManager.default.fileExists(atPath: recovery.microphoneAudioPath))
    #expect(try Data(contentsOf: URL(fileURLWithPath: nextRecovery.microphoneAudioPath)) == Data("microphone \(next.id)".utf8))
}

@MainActor
@Test func overlappingFinalizationsUseSeparateEnginesAndCanFinishOutOfOrder() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let store = SessionStore(baseURL: root)
    let inference = SuspendedFinalization()
    let model = AppModel(
        sessionStore: store, automaticallyBootstrap: false,
        finalizeTranscript: { transcriber, _, _ in try await inference.run(transcriber) }
    )
    let first = stoppedSession("First")
    let firstRecovery = try await writeRecovery(first, to: store)
    model.currentSession = first
    model.state = .finalizing
    let finishingFirst = model.finalizeStoppedRecording(first, recovery: firstRecovery)
    try await inference.waitForRequests(1)

    let second = stoppedSession("Second")
    model.currentSession = second
    let finishingSecond = model.finalizeStoppedRecording(second, recovery: nil)
    try await inference.waitForRequests(2)
    #expect(inference.engines[0] !== inference.engines[1])
    #expect(model.finalizingSessions.count == 2)
    inference.succeed(1, text: "Second meeting transcript")
    await finishingSecond.value
    #expect(model.state == .ready)
    #expect(model.currentSession?.id == second.id)
    #expect(model.finalizingSessions.map(\.id) == [first.id])
    // Refreshing history for the second completion must not clean up the first job's audio.
    #expect(FileManager.default.fileExists(atPath: firstRecovery.microphoneAudioPath))
    #expect(!model.recoveries.contains { $0.session.id == first.id })
    let secondText = model.editedTranscript

    inference.succeed(0, text: "First meeting transcript")
    await finishingFirst.value
    #expect(model.currentSession?.id == second.id)
    #expect(model.editedTranscript == secondText)
    #expect(model.state == .ready)
    #expect(Set(model.history.map(\.id)) == [first.id, second.id])
    #expect(model.finalizingSessions.isEmpty)
}

@MainActor
@Test func backgroundFinalizationFailureRetainsAudioWithoutFailingNewRecording() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let store = SessionStore(baseURL: root)
    let inference = SuspendedFinalization()
    let model = AppModel(
        sessionStore: store, automaticallyBootstrap: false,
        finalizeTranscript: { transcriber, _, _ in try await inference.run(transcriber) }
    )
    let first = stoppedSession("First")
    let recovery = try await writeRecovery(first, to: store)
    model.currentSession = first
    model.state = .finalizing
    let finishing = model.finalizeStoppedRecording(first, recovery: recovery)
    try await inference.waitForRequests(1)
    let next = TranscriptSession(status: .recording)
    model.currentSession = next
    model.state = .recording
    model.statusMessage = "New recording"

    inference.fail(0)
    await finishing.value

    #expect(model.state == .recording)
    #expect(model.currentSession == next)
    #expect(model.statusMessage == "New recording")
    #expect(model.backgroundFinalizationErrors[first.id]?.contains("Test inference failure") == true)
    #expect(model.finalizingSessions.isEmpty)
    #expect(FileManager.default.fileExists(atPath: recovery.microphoneAudioPath))
    #expect(FileManager.default.fileExists(atPath: recovery.systemAudioPath))
    let failed = try #require(model.recoveries.first { $0.session.id == first.id })
    #expect(failed.failureReason == "Test inference failure")
    #expect(failed.isMicrophoneCaptureComplete)
    #expect(try await store.session(id: first.id) == nil)
}

@MainActor
@Test func clearingCoachingDuringFinalizationStaysClearedAfterStartingAnotherSession() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let store = SessionStore(baseURL: root)
    let inference = SuspendedFinalization()
    let model = AppModel(
        sessionStore: store, automaticallyBootstrap: false,
        finalizeTranscript: { transcriber, _, _ in try await inference.run(transcriber) }
    )
    var first = stoppedSession("First")
    first.coaching = CoachingRecord(
        consentedAt: Date(),
        provider: CoachingProviderIdentity(name: "Claude Code", configuredModel: nil, actualModel: nil)
    )
    let recovery = try await writeRecovery(first, to: store)
    model.currentSession = first
    model.state = .finalizing
    let finishing = model.finalizeStoppedRecording(first, recovery: recovery)
    try await inference.waitForRequests(1)
    await model.clearCoaching()
    model.currentSession = TranscriptSession(status: .recording)
    model.state = .recording

    inference.succeed(0, text: "First meeting")
    await finishing.value
    #expect(try await store.session(id: first.id)?.coaching == nil)
    #expect(model.currentSession?.coaching == nil)
}


private actor SuspendedPostCallProvider: CoachingProviding {
    private(set) var requests: [PostCallCoachingRequest] = []
    private var pending: CheckedContinuation<PostCallCoachingResponse, Never>?

    func live(_ request: LiveCoachingRequest) async throws -> LiveCoachingResponse {
        LiveCoachingResponse(suggestions: [], stateSummary: "", actualModel: "test")
    }

    func postCall(_ request: PostCallCoachingRequest) async throws -> PostCallCoachingResponse {
        requests.append(request)
        return await withCheckedContinuation { pending = $0 }
    }

    func complete() {
        pending?.resume(returning: PostCallCoachingResponse(analysis: PostCallAnalysis(), actualModel: "test"))
        pending = nil
    }
}

@MainActor
@Test func backgroundCoachingUsesOriginalContextAndPersistsOnlyToOriginalMeeting() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let store = SessionStore(baseURL: root)
    let inference = SuspendedFinalization()
    let provider = SuspendedPostCallProvider()
    let model = AppModel(
        sessionStore: store, automaticallyBootstrap: false,
        coachingFeatureEnabled: true,
        coachingProviderFactory: { _ in provider },
        finalizeTranscript: { transcriber, _, _ in try await inference.run(transcriber) }
    )
    let first = stoppedSession("First context")
    let recovery = try await writeRecovery(first, to: store)
    model.currentSession = first
    model.state = .recording
    model.enableCoaching()
    let enabled = try #require(model.currentSession)
    model.state = .finalizing
    let finishing = model.finalizeStoppedRecording(enabled, recovery: recovery)
    try await inference.waitForRequests(1)
    // This is the same transition used by startRecording, without microphone permissions.
    model.leaveCurrentCoachingSession()
    let next = stoppedSession("Second context")
    model.currentSession = next
    model.state = .recording
    model.statusMessage = "New meeting recording"
    #expect(model.coachingMode == .disabled)

    inference.succeed(0, text: "First meeting transcript")
    await finishing.value
    let deadline = ContinuousClock.now.advanced(by: .seconds(5))
    while await provider.requests.isEmpty, ContinuousClock.now < deadline {
        try await Task.sleep(for: .milliseconds(10))
    }
    let request = try #require(await provider.requests.first)
    #expect(request.context == first.appliedCallContext?.context)
    #expect(request.moments.first?.text.contains("First meeting transcript") == true)
    await provider.complete()
    while try await store.session(id: first.id)?.coaching?.postCallAnalysis == nil,
          ContinuousClock.now < deadline {
        try await Task.sleep(for: .milliseconds(10))
    }
    #expect(try await store.session(id: first.id)?.coaching?.postCallAnalysis != nil)
    #expect(model.currentSession == next)
    #expect(model.coachingMode == .disabled)
    #expect(model.state == .recording)
    #expect(model.statusMessage == "New meeting recording")
    #expect(model.finalizingSessions.isEmpty)
}

@MainActor
@Test(arguments: [false, true])
func clearingOrDeletingBackgroundCoachingRejectsLateProviderResult(delete: Bool) async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let store = SessionStore(baseURL: root)
    let inference = SuspendedFinalization()
    let provider = SuspendedPostCallProvider()
    let model = AppModel(
        sessionStore: store, automaticallyBootstrap: false,
        coachingFeatureEnabled: true,
        coachingProviderFactory: { _ in provider },
        finalizeTranscript: { transcriber, _, _ in try await inference.run(transcriber) }
    )
    let first = stoppedSession("First")
    let recovery = try await writeRecovery(first, to: store)
    model.currentSession = first
    model.state = .recording
    model.enableCoaching()
    model.state = .finalizing
    let finishing = model.finalizeStoppedRecording(try #require(model.currentSession), recovery: recovery)
    try await inference.waitForRequests(1)
    model.leaveCurrentCoachingSession()
    model.currentSession = TranscriptSession(status: .ready)
    model.state = .ready
    inference.succeed(0, text: "First meeting transcript")
    await finishing.value
    let deadline = ContinuousClock.now.advanced(by: .seconds(5))
    while await provider.requests.isEmpty, ContinuousClock.now < deadline {
        try await Task.sleep(for: .milliseconds(10))
    }
    #expect(await provider.requests.count == 1)
    let saved = try #require(try await store.session(id: first.id))
    model.selectHistory(saved)
    #expect(model.coachingIsWorking)
    if delete {
        #expect(model.delete(sessionIDs: [first.id], recoveryIDs: []))
        while try await store.session(id: first.id) != nil, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
    } else {
        await model.clearCoaching()
    }
    // Provider deliberately ignores cancellation; its late response must stay revoked.
    await provider.complete()
    try await Task.sleep(for: .milliseconds(40))
    let persisted = try await store.session(id: first.id)
    if delete { #expect(persisted == nil) }
    else { #expect(persisted?.coaching == nil) }
}

@MainActor
@Test func backgroundFallbackWarningsRemainVisibleWhenSelectingHistory() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let store = SessionStore(baseURL: root)
    let inference = SuspendedFinalization()
    let model = AppModel(
        sessionStore: store, automaticallyBootstrap: false,
        finalizeTranscript: { transcriber, _, _ in try await inference.run(transcriber) }
    )
    let first = stoppedSession("First")
    model.currentSession = first
    model.state = .finalizing
    let finishing = model.finalizeStoppedRecording(first, recovery: nil)
    try await inference.waitForRequests(1)
    let next = TranscriptSession(status: .recording)
    model.currentSession = next
    model.state = .recording
    model.statusMessage = "New recording"
    inference.succeed(0, text: "Fallback transcript", warning: "Authoritative transcript pass failed")
    await finishing.value
    #expect(model.finalizationWarnings[first.id]?.contains("Authoritative transcript pass failed") == true)
    #expect(model.finalizationWarnings[first.id]?.hasPrefix("\(model.title(for: first)):") == false)
    #expect(model.backgroundFinalizationErrors[first.id] == nil)
    #expect(model.currentSession == next)
    #expect(model.statusMessage == "New recording")
    model.state = .ready
    model.selectHistory(try #require(try await store.session(id: first.id)))
    let warningBeforeRename = try #require(model.finalizationWarnings[first.id])
    model.renameSession(try #require(model.currentSession), to: "Renamed meeting")
    let deadline = ContinuousClock.now.advanced(by: .seconds(5))
    while model.statusMessage != "Session renamed", ContinuousClock.now < deadline {
        try await Task.sleep(for: .milliseconds(10))
    }
    #expect(model.title(for: try #require(model.currentSession)) == "Renamed meeting")
    #expect(model.finalizationWarnings[first.id] == warningBeforeRename)
    #expect(!warningBeforeRename.contains("First:"))
    #expect(warningBeforeRename.contains("Authoritative transcript pass failed"))
}


@MainActor
@Test func historySelectionMergesBackgroundCoachingBeforePersistenceRefresh() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let store = SessionStore(baseURL: root)
    let inference = SuspendedFinalization()
    let provider = SuspendedPostCallProvider()
    let model = AppModel(
        sessionStore: store, automaticallyBootstrap: false,
        coachingFeatureEnabled: true,
        coachingProviderFactory: { _ in provider },
        finalizeTranscript: { transcriber, _, _ in try await inference.run(transcriber) }
    )
    let first = stoppedSession("First")
    let recovery = try await writeRecovery(first, to: store)
    model.currentSession = first
    model.state = .recording
    model.enableCoaching()
    model.state = .finalizing
    let finishing = model.finalizeStoppedRecording(try #require(model.currentSession), recovery: recovery)
    try await inference.waitForRequests(1)
    model.leaveCurrentCoachingSession()
    model.currentSession = TranscriptSession(status: .ready)
    model.state = .ready
    inference.succeed(0, text: "First meeting transcript")
    await finishing.value
    let staleHistory = try #require(try await store.session(id: first.id))
    #expect(staleHistory.coaching?.postCallAnalysis == nil)
    let deadline = ContinuousClock.now.advanced(by: .seconds(5))
    while await provider.requests.isEmpty, ContinuousClock.now < deadline {
        try await Task.sleep(for: .milliseconds(10))
    }
    #expect(await provider.requests.count == 1)
    var observation: AnyCancellable?
    var selectedDuringUpdate = false
    // The model publishes a persistence-status change after retaining the new record,
    // before its asynchronous disk write and history refresh. Select that exact snapshot.
    observation = model.objectWillChange.sink {
        observation?.cancel()
        selectedDuringUpdate = true
        model.selectHistory(staleHistory)
    }
    await provider.complete()
    while !selectedDuringUpdate, ContinuousClock.now < deadline {
        try await Task.sleep(for: .milliseconds(10))
    }
    observation?.cancel()
    #expect(selectedDuringUpdate)
    #expect(model.currentSession?.id == first.id)
    #expect(model.coachingRecord?.postCallAnalysis != nil)
    while try await store.session(id: first.id)?.coaching?.postCallAnalysis == nil,
          ContinuousClock.now < deadline {
        try await Task.sleep(for: .milliseconds(10))
    }
    #expect(try await store.session(id: first.id)?.coaching?.postCallAnalysis != nil)
}

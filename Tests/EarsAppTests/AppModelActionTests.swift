import AppKit
import EarsCore
import Testing
@testable import Ears

// TS-10: Coaching requires an explicit per-session enable and Clear revokes that consent.
@MainActor
@Test func appModelCoachingIsOffPerSessionAndClearRevokesConsent() async {
    let model = AppModel(
        automaticallyBootstrap: false,
        coachingFeatureEnabled: true,
        coachingProviderFactory: { _ in AppModelNoOpCoachingProvider() }
    )
    model.currentSession = TranscriptSession(status: .recording)
    model.state = .recording

    #expect(model.coachingMode == .disabled)
    #expect(model.currentSession?.coaching == nil)
    model.enableCoaching()
    #expect(model.coachingMode == .active)
    #expect(model.currentSession?.coaching?.provider.name == "Claude Code")

    await model.clearCoaching()
    #expect(model.coachingMode == .disabled)
    #expect(model.currentSession?.coaching == nil)
}

@MainActor
@Test func coachingCannotBeEnabledBeforeRecordingPersistenceIsReady() {
    let model = AppModel(
        automaticallyBootstrap: false,
        coachingFeatureEnabled: true,
        coachingProviderFactory: { _ in AppModelNoOpCoachingProvider() }
    )
    model.currentSession = TranscriptSession(status: .recording)
    model.state = .preparing

    model.enableCoaching()

    #expect(!model.canEnableCoaching)
    #expect(model.coachingMode == .disabled)
    #expect(model.currentSession?.coaching == nil)
}

@MainActor
@Test func consentCannotEnableCoachingForAReplacementSession() {
    let model = AppModel(
        automaticallyBootstrap: false,
        coachingFeatureEnabled: true,
        coachingProviderFactory: { _ in AppModelNoOpCoachingProvider() }
    )
    let consentedSession = TranscriptSession(status: .ready)
    model.currentSession = consentedSession
    model.state = .ready
    let consentedModel = model.claudeModel
    let replacement = TranscriptSession(status: .ready)
    model.currentSession = replacement

    model.enableCoaching(for: consentedSession.id, configuredModel: consentedModel)

    #expect(model.currentSession?.id == replacement.id)
    #expect(model.currentSession?.coaching == nil)
    #expect(model.coachingMode == .disabled)
    #expect(model.statusMessage.contains("Review consent again"))
}

@MainActor
@Test func clearCoachingPersistsForAFailedRecordingRecovery() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let store = SessionStore(baseURL: root)
    let coaching = CoachingRecord(
        consentedAt: Date(),
        provider: CoachingProviderIdentity(name: "Claude Code", configuredModel: nil, actualModel: nil)
    )
    let session = TranscriptSession(status: .recording, coaching: coaching)
    let recovery = RecoveryRecord(
        session: session,
        microphoneAudioPath: "microphone.caf",
        systemAudioPath: "system.caf",
        failureReason: "Capture failed"
    )
    _ = try await store.audioURLs(for: session.id)
    try await store.writeRecovery(recovery)
    let model = AppModel(
        sessionStore: store,
        automaticallyBootstrap: false,
        coachingFeatureEnabled: true,
        coachingProviderFactory: { _ in AppModelNoOpCoachingProvider() }
    )
    model.currentSession = session
    model.state = .failed("Capture failed")

    await model.clearCoaching()

    let manifestURL = root
        .appendingPathComponent("Recovery", isDirectory: true)
        .appendingPathComponent(session.id.uuidString, isDirectory: true)
        .appendingPathComponent("recovery.json")
    let decoder = JSONDecoder()
    decoder.dateDecodingStrategy = .secondsSince1970
    let persisted = try decoder.decode(RecoveryRecord.self, from: Data(contentsOf: manifestURL))
    #expect(persisted.session.coaching == nil)
    #expect(persisted.failureReason == "Capture failed")
    #expect(abs(persisted.updatedAt.timeIntervalSince(recovery.updatedAt)) < 0.001)
}

@MainActor
@Test func failedCoachingClearRemainsRetryable() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let store = SessionStore(baseURL: root)
    let coaching = CoachingRecord(
        consentedAt: Date(),
        provider: CoachingProviderIdentity(name: "Claude Code", configuredModel: nil, actualModel: nil)
    )
    let session = TranscriptSession(status: .ready, coaching: coaching)
    try await store.save(session)
    let sessionURL = root.appendingPathComponent("Sessions/\(session.id.uuidString).json")
    try Data("{".utf8).write(to: sessionURL)
    let model = AppModel(
        sessionStore: store,
        automaticallyBootstrap: false,
        coachingFeatureEnabled: true,
        coachingProviderFactory: { _ in AppModelNoOpCoachingProvider() }
    )
    model.currentSession = session

    await model.clearCoaching()

    #expect(model.coachingPersistenceError != nil)
    #expect(model.canClearCoaching)

    let otherSession = TranscriptSession(status: .ready)
    model.currentSession = otherSession
    #expect(model.coachingPersistenceError == nil)
    #expect(!model.canClearCoaching)

    model.currentSession = session
    #expect(model.coachingPersistenceError != nil)
    #expect(model.canClearCoaching)

    try await store.save(session)
    await model.clearCoaching()

    #expect(model.coachingPersistenceError == nil)
    #expect(!model.canClearCoaching)
    #expect(try await store.session(id: session.id)?.coaching == nil)
}

@MainActor
@Test func staleCoachingCallbackCannotMutateAnotherSession() async throws {
    let provider = AppModelSuspendedCoachingProvider()
    let model = AppModel(
        automaticallyBootstrap: false,
        coachingFeatureEnabled: true,
        coachingProviderFactory: { _ in provider }
    )
    let first = TranscriptSession(
        status: .recording,
        segments: [
            TranscriptSegment(source: .others, startOffset: 0, endOffset: 1, text: "Private A", isFinal: true),
        ]
    )
    model.currentSession = first
    model.state = .recording
    model.visibleSegments = first.segments
    model.enableCoaching()
    let clock = ContinuousClock()
    let deadline = clock.now.advanced(by: .seconds(1))
    while await provider.requestCount == 0, clock.now < deadline {
        try await Task.sleep(for: .milliseconds(10))
    }
    #expect(await provider.requestCount == 1)

    let second = TranscriptSession(status: .ready)
    model.currentSession = second
    await provider.completeNext()
    try await Task.sleep(for: .milliseconds(30))

    #expect(model.currentSession?.id == second.id)
    #expect(model.currentSession?.coaching == nil)
}

@Test func asyncSessionUpdatesPreserveLatestCoachingState() {
    let oldCoaching = CoachingRecord(
        consentedAt: Date(timeIntervalSince1970: 1),
        provider: CoachingProviderIdentity(name: "Claude Code", configuredModel: nil, actualModel: "old")
    )
    let latestCoaching = CoachingRecord(
        consentedAt: Date(timeIntervalSince1970: 2),
        provider: CoachingProviderIdentity(name: "Claude Code", configuredModel: nil, actualModel: "new")
    )
    var storeResult = TranscriptSession(status: .ready, coaching: oldCoaching)
    storeResult.title = "Renamed"
    var latest = storeResult
    latest.coaching = latestCoaching

    let withNewResult = AppModel.preservingLatestCoaching(in: storeResult, latest: latest)
    #expect(withNewResult.title == "Renamed")
    #expect(withNewResult.coaching == latestCoaching)

    latest.coaching = nil
    let afterClear = AppModel.preservingLatestCoaching(in: storeResult, latest: latest)
    #expect(afterClear.title == "Renamed")
    #expect(afterClear.coaching == nil)
}

private struct AppModelNoOpCoachingProvider: CoachingProviding {
    func live(_ request: LiveCoachingRequest) async throws -> LiveCoachingResponse {
        LiveCoachingResponse(suggestions: [], stateSummary: "", actualModel: "test")
    }

    func postCall(_ request: PostCallCoachingRequest) async throws -> PostCallCoachingResponse {
        PostCallCoachingResponse(analysis: PostCallAnalysis(), actualModel: "test")
    }
}

private actor AppModelSuspendedCoachingProvider: CoachingProviding {
    private(set) var requestCount = 0
    private var pending: [(
        request: LiveCoachingRequest,
        continuation: CheckedContinuation<LiveCoachingResponse, Never>
    )] = []

    func live(_ request: LiveCoachingRequest) async throws -> LiveCoachingResponse {
        requestCount += 1
        return await withCheckedContinuation { continuation in
            pending.append((request, continuation))
        }
    }

    func postCall(_ request: PostCallCoachingRequest) async throws -> PostCallCoachingResponse {
        PostCallCoachingResponse(analysis: PostCallAnalysis(), actualModel: "test")
    }

    func completeNext() {
        guard !pending.isEmpty else { return }
        let item = pending.removeFirst()
        item.continuation.resume(returning: LiveCoachingResponse(
            suggestions: [
                LiveCoachingSuggestion(
                    category: .followUp,
                    message: "Private coaching for A",
                    evidence: [item.request.moments[0].evidence]
                ),
            ],
            stateSummary: "",
            actualModel: "test"
        ))
    }
}

@MainActor
@Test func connectingGoogleAccountAcquiresActionLockSynchronously() {
    // PR #2 regression: interactive sign-in and Google export must not overlap.
    _ = NSApplication.shared
    let model = AppModel()

    model.connectGoogleAccount()

    #expect(model.isTranscriptActionInProgress)
    #expect(!model.canExport)
}

@Test func nextCallContextSnapshotPolicyCoversEmptyOneSessionAndTemplates() throws {
    let empty = AppModel.appliedCallContext(
        oneSessionContext: CallContext(),
        selectedTemplate: nil
    )
    #expect(empty == nil)

    let oneSession = CallContext(participantNames: [" Ada "])
    let appliedOneSession = try #require(AppModel.appliedCallContext(
        oneSessionContext: oneSession,
        selectedTemplate: nil,
        appliedAt: Date(timeIntervalSince1970: 10)
    ))
    #expect(appliedOneSession.context.participantNames == ["Ada"])
    #expect(appliedOneSession.source.kind == .oneSession)
    #expect(AppModel.shouldClearOneSessionContextAfterStart(
        succeeded: true,
        appliedContext: appliedOneSession,
        currentRevision: 4,
        capturedRevision: 4
    ))
    #expect(!AppModel.shouldClearOneSessionContextAfterStart(
        succeeded: false,
        appliedContext: appliedOneSession,
        currentRevision: 4,
        capturedRevision: 4
    ))

    #expect(!AppModel.shouldClearOneSessionContextAfterStart(
        succeeded: true,
        appliedContext: appliedOneSession,
        currentRevision: 5,
        capturedRevision: 4
    ))

    let template = CallContextTemplate(
        name: "Interview",
        context: CallContext(vocabulary: ["XCODA"])
    )
    let appliedTemplate = try #require(AppModel.appliedCallContext(
        oneSessionContext: oneSession,
        selectedTemplate: template
    ))
    #expect(appliedTemplate.source.kind == .savedTemplate)
    #expect(appliedTemplate.source.templateID == template.id)
    #expect(!AppModel.shouldClearOneSessionContextAfterStart(
        succeeded: true,
        appliedContext: appliedTemplate,
        currentRevision: 4,
        capturedRevision: 4
    ))
}

@Test func contextEditorProtectsDirtyFieldsBeforeReplacingThem() {
    #expect(CallContextEditorTransitionPolicy.requiresDiscardConfirmation(
        isDirty: true,
        selectionChanged: true
    ))
    #expect(!CallContextEditorTransitionPolicy.requiresDiscardConfirmation(
        isDirty: false,
        selectionChanged: true
    ))
    #expect(!CallContextEditorTransitionPolicy.requiresDiscardConfirmation(
        isDirty: true,
        selectionChanged: false
    ))
}

@MainActor
@Test func presentingContextEditorBlocksExternalRecordingStarts() {
    let model = AppModel(automaticallyBootstrap: false)
    #expect(model.canStart)

    model.setContextEditorPresented(true)
    #expect(!model.canStart)
    model.startRecording()
    #expect(model.state == .idle)
    #expect(model.statusMessage.contains("Apply or cancel call context edits"))

    model.setContextEditorPresented(false)
    #expect(model.canStart)
}

@MainActor
@Test func appModelRecordingStartContextLifecycleClearsOnlyTheReservedDraft() throws {
    let model = AppModel(automaticallyBootstrap: false)
    let draft = CallContext(participantNames: ["Ada"])
    model.applyOneSessionContext(draft)

    let successful = model.reserveCallContextForStart(
        appliedAt: Date(timeIntervalSince1970: 10)
    )
    #expect(successful.appliedContext?.context == draft.normalized)
    #expect(successful.appliedContext?.source.kind == .oneSession)
    model.completeCallContextStart(successful, succeeded: true)
    #expect(model.oneSessionCallContext.isEmpty)

    model.applyOneSessionContext(draft)
    let failed = model.reserveCallContextForStart()
    model.completeCallContextStart(failed, succeeded: false)
    #expect(model.oneSessionCallContext == draft.normalized)

    let preparing = model.reserveCallContextForStart()
    model.applyOneSessionContext(draft)
    model.completeCallContextStart(preparing, succeeded: true)
    #expect(model.oneSessionCallContext == draft.normalized)
}

@MainActor
@Test func selectingAndDeletingATemplateCannotReactivateADormantDraft() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let model = AppModel(
        contextTemplateStore: CallContextTemplateStore(baseURL: root),
        automaticallyBootstrap: false
    )
    model.applyOneSessionContext(CallContext(participantNames: ["Private Person"]))

    let saveOperation = try model.saveContextTemplate(
        id: nil,
        name: "Interview",
        context: CallContext(vocabulary: ["XCODA"])
    )
    #expect(model.isContextMutationInProgress)
    #expect(!model.canStart)
    model.startRecording()
    #expect(model.state == .idle)
    #expect(model.statusMessage.contains("Finish saving call context"))
    let template = try await saveOperation.value
    #expect(!model.isContextMutationInProgress)
    #expect(model.oneSessionCallContext.isEmpty)
    #expect(model.selectedContextTemplateID == template.id)
    #expect(model.reserveCallContextForStart().appliedContext?.source.kind == .savedTemplate)

    let deleteOperation = try model.deleteContextTemplate(id: template.id)
    #expect(model.isContextMutationInProgress)
    #expect(!model.canStart)
    try await deleteOperation.value
    #expect(!model.isContextMutationInProgress)
    #expect(model.selectedContextTemplateID == nil)
    #expect(model.oneSessionCallContext.isEmpty)
    #expect(model.reserveCallContextForStart().appliedContext == nil)
}

@MainActor
@Test func malformedOptionalTemplatesDoNotEscapeBootstrapLoading() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let store = CallContextTemplateStore(baseURL: root)
    try FileManager.default.createDirectory(at: await store.directoryURL, withIntermediateDirectories: true)
    try Data("not valid JSON".utf8).write(to: await store.templatesURL)
    let model = AppModel(contextTemplateStore: store, automaticallyBootstrap: false)

    let warning = await model.loadContextTemplatesForBootstrap()
    #expect(model.contextTemplates.isEmpty)
    #expect(warning?.contains("templates were unreadable and reset") == true)
    #expect(!FileManager.default.fileExists(atPath: await store.templatesURL.path))
    let quarantined = try FileManager.default.contentsOfDirectory(
        at: await store.directoryURL,
        includingPropertiesForKeys: nil
    ).filter { $0.lastPathComponent.hasPrefix("templates-unreadable-") }
    #expect(quarantined.count == 1)
    #expect(try String(contentsOf: quarantined[0], encoding: .utf8) == "not valid JSON")

    _ = try await store.save(CallContextTemplate(
        name: "Recovered",
        context: CallContext(participantNames: ["Ada"])
    ))
    #expect(try await store.loadTemplates().map(\.name) == ["Recovered"])
}

@MainActor
@Test func disabledCoachingFeatureRefusesProviderCreation() {
    let model = AppModel(
        automaticallyBootstrap: false,
        coachingFeatureEnabled: false,
        coachingProviderFactory: { _ in
            Issue.record("Disabled coaching must not create a provider")
            return AppModelNoOpCoachingProvider()
        }
    )
    model.currentSession = TranscriptSession(status: .recording)
    model.state = .recording
    #expect(!model.canEnableCoaching)
    model.enableCoaching()
    model.resumeCoaching()
    model.regenerateCoaching()
    #expect(model.coachingMode == .disabled)
    #expect(model.currentSession?.coaching == nil)
}

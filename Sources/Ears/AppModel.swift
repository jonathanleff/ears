import AppKit
import Combine
import EarsCore
import EarsDiarization
import Foundation
import UniformTypeIdentifiers

enum TranscriptActionFeedback: Equatable {
    case working(String)
    case success(String)
    case failure(String)
}

enum CallContextMutationError: LocalizedError {
    case inProgress

    var errorDescription: String? {
        "Another call context change is still in progress."
    }
}

/// Factories for the two speaker-analysis engines, so tests can substitute either one.
struct DiarizationBackendFactories: Sendable {
    var vbx: @Sendable () -> any SpeakerDiarizationBackend
    var sortformer: @Sendable () -> any SpeakerDiarizationBackend
}

/// Which engine produced a session's speaker labels, and whether Sortformer had to
/// hand off to the standard engine.
struct DiarizationOutcome {
    var finalization: DiarizationFinalization
    var engine: DiarizationEngine
    /// Sortformer was prepared for the session but failed, so VBx ran instead. The
    /// diarized track is kept in that case so the session can be re-run later.
    var sortformerFellBack: Bool
}

/// The speaker engines one recording or recovery prepared, read by its finalization.
struct DiarizerPreparation: Sendable {
    var engine: DiarizationEngine
    /// At least one engine's models loaded, so a failed analysis is a real failure.
    var modelsReady: Bool
    /// Set when the preferred engine is unavailable, or the engine that will run has
    /// no models.
    var warning: String?
}

/// The speaker pass of one finalization across every track the session diarizes.
struct SpeakerAnalysis {
    var segments: [TranscriptSegment]
    /// All tracks combined: canonical ranges, authoritative only when every
    /// analysed track was, and each track's warning.
    var finalization: DiarizationFinalization
    /// `nil` when no track carried speech to analyse.
    var engine: DiarizationEngine?
    var trackOutcomes: [AudioSource: DiarizationOutcome]
    /// Speaker echo removed from the microphone transcript, saved with the session.
    var echo: SpeakerEchoRecord?

    /// Whether any track's analysis failed or fell back. The session then keeps
    /// every track it diarizes: re-running an automatic session needs both.
    func hasFailure(diarizationReady: Bool) -> Bool {
        trackOutcomes.values.contains { outcome in
            (!outcome.finalization.isAuthoritative && diarizationReady) || outcome.sortformerFellBack
        }
    }
}

/// Mutable inference state belongs to one recording until its finalization has finished.
private final class RecordingResources {
    let transcriber: LocalTranscriptionService
    let vbxDiarizer: LocalDiarizationService
    let sortformerDiarizer: LocalDiarizationService
    /// Model loading and speaker-model preparation for the recording that last started
    /// with these engines. Capture runs while it works, so that recording's
    /// finalization waits for it, and a later start or recovery waits before touching
    /// the engines again.
    var preparation: Task<DiarizerPreparation, Error>?

    init(modelRoot: URL, backends: DiarizationBackendFactories) {
        transcriber = LocalTranscriptionService(modelDirectory: modelRoot)
        vbxDiarizer = LocalDiarizationService(backend: backends.vbx())
        sortformerDiarizer = LocalDiarizationService(backend: backends.sortformer())
    }
}

/// Smoothed microphone and system input levels for the recording meters.
@MainActor
final class InputLevelMeter: ObservableObject {
    @Published var levels: [AudioSource: Float] = [.me: 0, .others: 0]
}

@MainActor
final class AppModel: ObservableObject {
    private static let pendingTranscriptSyncSessionIDsKey = "EarsPendingTranscriptSyncSessionIDs"
    private static let transcriptSyncFilenamesKey = "EarsTranscriptSyncFilenames"

    struct CallContextStartReservation {
        let appliedContext: AppliedCallContext?
        fileprivate let oneSessionRevision: Int
    }

    @Published var state: AppSessionState = .idle
    @Published var currentSession: TranscriptSession?
    @Published var visibleSegments: [TranscriptSegment] = []
    @Published var editedTranscript = ""
    @Published var history: [TranscriptSession] = [] {
        didSet { refreshSearchResults() }
    }
    @Published private(set) var finalizingSessions: [TranscriptSession] = []
    @Published private(set) var backgroundFinalizationErrors: [UUID: String] = [:]
    @Published private(set) var finalizationWarnings: [UUID: String] = [:]
    @Published private(set) var isStoppingCapture = false
    @Published var recoveries: [RecoveryRecord] = []
    @Published var modelProgress: Double?
    @Published private(set) var modelSetupStage: ModelSetupStage?
    @Published private(set) var microphonePermissionGranted = PermissionManager.hasMicrophonePermission

    enum ModelSetupStage: Equatable {
        case downloadingTranscription, verifyingTranscription, preparingSpeakers, preparingSpeakerSeparation

        var title: String {
            switch self {
            case .downloadingTranscription: "Downloading transcription model…"
            case .verifyingTranscription: "Verifying transcription model…"
            case .preparingSpeakers: "Downloading and verifying speaker models…"
            case .preparingSpeakerSeparation: "Downloading and verifying speaker separation model…"
            }
        }

        var showsDownloadFraction: Bool { self == .downloadingTranscription }
    }

    var modelsInstalled: Bool { modelFolder != nil }
    var needsRecordingSetup: Bool { !modelsInstalled || !microphonePermissionGranted }
    var canStartRecording: Bool { canStart && modelsInstalled }
    var shouldShowRecordingSetup: Bool {
        guard needsRecordingSetup, recoveringSessionID == nil else { return false }
        switch state {
        case .idle, .permissionRequired, .modelUnavailable, .failed: return true
        case .preparing, .recording, .finalizing, .ready: return false
        }
    }

    @Published var statusMessage = "Local model not installed"
    @Published var elapsed: TimeInterval = 0
    @Published var searchQuery = "" {
        didSet { refreshSearchResults() }
    }
    /// The sidebar's history rows. Stored rather than computed: searching formats every
    /// saved transcript, and views read this on each redraw.
    @Published private(set) var searchResults: [SessionSearchResult] = []
    /// Published apart from the model, so the 20 Hz meter refresh redraws only the
    /// meters and not every view that observes the model.
    let inputLevelMeter = InputLevelMeter()
    var inputLevels: [AudioSource: Float] { inputLevelMeter.levels }
    @Published var diagnosticsEnabled = UserDefaults.standard.bool(forKey: "EarsDiagnosticsEnabled") {
        didSet {
            UserDefaults.standard.set(diagnosticsEnabled, forKey: "EarsDiagnosticsEnabled")
            let enabled = diagnosticsEnabled
            Task { await transcriber.setDiagnosticsEnabled(enabled) }
        }
    }
    /// Keeps both captured tracks on every session. The stored key keeps its
    /// original name so a preference set before the rename still applies.
    @Published var retainAllCapturedAudio = UserDefaults.standard.bool(forKey: "EarsDiarizationDebugAudioEnabled") {
        didSet {
            UserDefaults.standard.set(retainAllCapturedAudio, forKey: "EarsDiarizationDebugAudioEnabled")
        }
    }
    /// Speaker-analysis engine for the next recording; each session keeps the engine it
    /// was prepared with. Standard VBx always remains the automatic fallback.
    @Published var preferredDiarizationEngine = DiarizationEngine(
        rawValue: UserDefaults.standard.string(forKey: "EarsPreferredDiarizationEngine") ?? ""
    ) ?? .defaultPreference {
        didSet {
            UserDefaults.standard.set(preferredDiarizationEngine.rawValue, forKey: "EarsPreferredDiarizationEngine")
        }
    }
    @Published private(set) var sortformerModelInstalled = false
    @Published private(set) var recoveryOperations = RecoveryOperationRegistry()
    @Published private(set) var isRenamingSpeaker = false
    /// The speaker renames and merges of one session that undo can take
    /// back, oldest first, and those it took back that redo can make again.
    @Published private(set) var speakerChangeHistory = SpeakerChangeHistory()
    @Published private(set) var isUpdatingDiarization = false
    @Published private(set) var actionFeedback: TranscriptActionFeedback?
    @Published private(set) var isTranscriptActionInProgress = false
    @Published private(set) var lastGoogleDocumentURL: URL?
    @Published private(set) var transcriptSyncFolderPath: String?
    @Published private(set) var transcriptSyncError: String?
    @Published private(set) var contextTemplates: [CallContextTemplate] = []
    @Published private(set) var selectedContextTemplateID: UUID?
    @Published private(set) var oneSessionCallContext = CallContext()
    @Published private(set) var isContextMutationInProgress = false
    @Published private(set) var isContextEditorPresented = false
    @Published private(set) var isClearingCoaching = false
    @Published private var coachingPersistenceErrors: [UUID: String] = [:]
    @Published var claudeExecutablePath: String {
        didSet { UserDefaults.standard.set(claudeExecutablePath, forKey: "EarsClaudeExecutablePath") }
    }
    @Published var claudeModel: String {
        didSet { UserDefaults.standard.set(claudeModel, forKey: "EarsClaudeModel") }
    }
    private var oneSessionCallContextRevision = 0

    private let persistTranscriptEdits: @Sendable (UUID, String) async throws -> TranscriptSession
    let store: SessionStore
    private let contextTemplateStore: CallContextTemplateStore
    let googleAccount = GoogleAccountService()
    private let capture: any AudioCapturing
    private let hotkey = GlobalHotkey()
    private let postProcessor: any TranscriptPostProcessor = NoOpTranscriptPostProcessor()
    private var recordingResources: RecordingResources
    private var transcriber: LocalTranscriptionService { recordingResources.transcriber }
    private var vbxDiarizer: LocalDiarizationService { recordingResources.vbxDiarizer }
    private var sortformerDiarizer: LocalDiarizationService { recordingResources.sortformerDiarizer }
    private let finalizeTranscript: @MainActor (LocalTranscriptionService, URL?, URL?) async throws -> TranscriptionFinalization
    private let loadTranscriptionModel: @MainActor (LocalTranscriptionService, URL) async throws -> Void
    private let ingestLiveChunk: @MainActor (LocalTranscriptionService, AudioChunk) async throws -> [TranscriptSegment]?
    private let hasMicrophonePermission: @MainActor () -> Bool
    private var captureSessionID: UUID?
    /// Live chunks captured before the recording's model finished loading, in capture
    /// order. `nil` once they have been handed to the transcriber, and outside a recording.
    private(set) var bufferedLiveChunks: [AudioChunk]?
    /// Whether the recording's model has loaded. Set before the buffered chunks drain,
    /// so it can be true while `bufferedLiveChunks` is still non-nil.
    private var isLiveModelReady = false
    private var recordingResourceGeneration = 0
    private let modelRoot: URL
    var modelFolder: URL?
    private var timer: Timer?
    private var meterTimer: Timer?
    private var meterTargets: [AudioSource: Float] = [.me: 0, .others: 0]
    private var meterUpdatedAt: [AudioSource: TimeInterval] = [.me: 0, .others: 0]
    private var meterSmoothers: [AudioSource: AudioMeterSmoother] = [
        .me: AudioMeterSmoother(),
        .others: AudioMeterSmoother(),
    ]
    private struct EditDraft {
        let text: String
        let revision: UInt64
    }
    private var editDrafts: [UUID: EditDraft] = [:]
    private var editRevisions: [UUID: UInt64] = [:]
    private var editOverrides: [UUID: String] = [:]
    private var editSaveTasks: [UUID: Task<Void, Never>] = [:]
    private var deletingSessionIDs: Set<UUID> = []
    @Published private(set) var libraryError: String?
    @Published private(set) var editSaveErrors: [UUID: String] = [:]
    @Published private(set) var isFlushingEdits = false
    private var actionFeedbackTask: Task<Void, Never>?
    private var audioURLs: (microphone: URL, system: URL)?
    private var activeRecovery: RecoveryRecord?
    private var captureDiagnosticEvents: [AudioCaptureDiagnosticEvent] = []
    private var pendingCaptureFailure: String?
    /// The engine `prepareDiarizersForSession` prepared for a recovering session. A
    /// recording reads its own `DiarizerPreparation` from its resources instead.
    private var sessionDiarizationEngine: DiarizationEngine = .fluidAudioVBx
    private var diarizationModelsReadyForSession = false
    private let diarizationBackends: DiarizationBackendFactories
    private let transcriptExporter: any TranscriptExporting = DefaultTranscriptExporter()
    private let transcriptFolderSync = TranscriptFolderSync()
    private let sessionSearcher: any SessionSearching = LocalSessionSearcher()
    private let googleDocumentExporter: any GoogleDocumentExporting = GoogleDriveDocumentExporter()
    private let coachingProviderFactory: (URL) -> any CoachingProviding
    private var coachingCoordinator: CoachingCoordinator?
    private var retainedCoachingCoordinators: [UUID: CoachingCoordinator] = [:]
    private var retainedCoachingSessions: [UUID: TranscriptSession] = [:]
    private var coachingObservation: AnyCancellable?
    private var coachingPersistenceTask: Task<Void, Never>?
    private var coachingMutationRevision: UInt64 = 0
    private var coachingPersistenceRevisions: [UUID: UInt64] = [:]
    private var pendingTranscriptSyncSessionIDs: Set<UUID> = []
    /// Filename last written into the sync folder per session, so retitling a
    /// transcript moves its existing file instead of leaving a stale copy behind.
    private var transcriptSyncFilenames: [UUID: String] = [:]
    private var transcriptSyncConfigurationRevision: UInt64 = 0

    var isRecording: Bool { state == .recording }
    var canStart: Bool {
        (state == .idle || state == .ready || isFailureState
                || (state == .finalizing && !finalizingSessions.isEmpty))
            && !isStoppingCapture
            && !isFlushingEdits
            && recoveringSessionID == nil
            && modelProgress == nil
            && !isContextMutationInProgress
            && !isContextEditorPresented
            && !isClearingCoaching
    }
    var canCopy: Bool {
        Self.allowsTranscriptExport(
            isReady: state == .ready,
            hasText: !editedTranscript.isEmpty,
            isRenamingSpeaker: isRenamingSpeaker || isUpdatingDiarization
        )
            && !isTranscriptActionInProgress
    }
    var canExport: Bool {
        state == .ready
            && currentSession != nil
            && !isTranscriptActionInProgress
            && Self.allowsTranscriptInteraction(
                isRenamingSpeaker: isRenamingSpeaker || isUpdatingDiarization
            )
    }
    var canSelectHistory: Bool {
        state.allowsHistorySelection
            && !isClearingCoaching
            && Self.allowsTranscriptInteraction(isRenamingSpeaker: isRenamingSpeaker || isUpdatingDiarization)
    }
    var canEditTranscript: Bool {
        state == .ready
            && !isFlushingEdits
            && currentSession.map { !deletingSessionIDs.contains($0.id) } == true
            && Self.allowsTranscriptInteraction(isRenamingSpeaker: isRenamingSpeaker || isUpdatingDiarization)
    }
    var canToggleDiarization: Bool {
        let topology = currentSession?.captureTopology ?? .remoteCall
        return state == .ready
            && currentSession?.segments.contains { topology.diarizes($0.source) && $0.speakerAssignment?.speakerID != nil } == true
            && !isRenamingSpeaker
            && !isUpdatingDiarization
    }
    var canRenameSpeakers: Bool {
        state == .ready && !isRenamingSpeaker && !isUpdatingDiarization
    }
    var recoveringSessionID: UUID? { recoveryOperations.recoveringSessionID }
    var nextCallContextSummary: String {
        if let template = selectedContextTemplate {
            return "\(template.name): \(template.context.summary)"
        }
        return oneSessionCallContext.isEmpty ? "None" : oneSessionCallContext.summary
    }
    var selectedContextTemplate: CallContextTemplate? {
        contextTemplates.first { $0.id == selectedContextTemplateID }
    }
    private func refreshSearchResults() {
        let titledHistory = history.map { session in
            var titledSession = session
            titledSession.title = title(for: session)
            return titledSession
        }
        searchResults = sessionSearcher.search(query: searchQuery, sessions: titledHistory)
    }
    var coachingMode: CoachingMode { coachingCoordinator?.mode ?? .disabled }
    var coachingIsWorking: Bool { coachingCoordinator?.isWorking ?? false }
    var coachingPersistenceError: String? {
        guard let sessionID = currentSession?.id else { return nil }
        return coachingPersistenceErrors[sessionID]
    }
    var coachingStatusMessage: String {
        if isClearingCoaching { return "Clearing coaching data…" }
        if coachingPersistenceError != nil { return "Coaching data could not be saved" }
        return coachingCoordinator?.statusMessage
            ?? (currentSession?.coaching == nil ? "Coaching is off" : "Saved coaching")
    }
    var coachingErrorMessage: String? { coachingCoordinator?.errorMessage ?? coachingPersistenceError }
    var coachingRecord: CoachingRecord? { currentSession?.coaching }
    var isInPersonSession: Bool { currentSession?.captureTopology == .inPerson }
    var coachingUnavailableReason: String? { currentSession?.coachingUnavailableReason }
    let coachingFeatureEnabled: Bool

    var canEnableCoaching: Bool {
        coachingFeatureEnabled
            && currentSession != nil
            && coachingUnavailableReason == nil
            && (state == .recording || state == .ready)
            && !isClearingCoaching
            && recoveringSessionID == nil
    }
    var canClearCoaching: Bool {
        (coachingRecord != nil || coachingPersistenceError != nil)
            && recoveringSessionID == nil
    }
    var claudeExecutableAvailable: Bool {
        FileManager.default.isExecutableFile(atPath: NSString(string: claudeExecutablePath).expandingTildeInPath)
    }

    nonisolated static func presentingLiveTranscript(
        _ segments: [TranscriptSegment]
    ) -> [TranscriptSegment] {
        segments
    }

    nonisolated static func shouldPresentRenamedSession(
        _ renamedSessionID: UUID,
        currentSessionID: UUID?
    ) -> Bool {
        renamedSessionID == currentSessionID
    }

    nonisolated static func preservingLatestCoaching(
        in updated: TranscriptSession,
        latest: TranscriptSession?
    ) -> TranscriptSession {
        guard let latest, latest.id == updated.id else { return updated }
        var merged = updated
        merged.coaching = latest.coaching
        return merged
    }

    nonisolated static func mergingSpeakerRename(
        into transcript: String,
        oldName: String,
        newName: String
    ) -> String {
        TranscriptFormatter.replacingSpeakerName(
            in: transcript,
            oldName: oldName,
            newName: newName
        )
    }

    nonisolated static func allowsTranscriptInteraction(isRenamingSpeaker: Bool) -> Bool {
        !isRenamingSpeaker
    }

    nonisolated static func allowsTranscriptExport(
        isReady: Bool,
        hasText: Bool,
        isRenamingSpeaker: Bool
    ) -> Bool {
        isReady && hasText && !isRenamingSpeaker
    }

    /// Sortformer runs only when it is the preference and its models loaded for the
    /// session; every other combination uses Standard VBx.
    nonisolated static func sessionDiarizationEngine(
        preference: DiarizationEngine,
        sortformerPrepared: Bool
    ) -> DiarizationEngine {
        preference == .sortformerHybrid && sortformerPrepared ? .sortformerHybrid : .fluidAudioVBx
    }

    nonisolated static func sortformerResultIsUsable(
        isAuthoritative: Bool,
        hasRanges: Bool
    ) -> Bool {
        isAuthoritative && hasRanges
    }

    enum ModelInstallState: Equatable {
        case ready
        case missingAll
        /// Whisper and VBx assets from an earlier setup are present, but the Sortformer
        /// model that speaker analysis now needs is not.
        case missingSortformer
    }

    nonisolated static func modelInstallState(
        whisperFolderExists: Bool,
        diarizationInstalledFlag: Bool,
        vbxInstalled: Bool,
        sortformerInstalled: Bool
    ) -> ModelInstallState {
        guard whisperFolderExists, diarizationInstalledFlag, vbxInstalled else { return .missingAll }
        return sortformerInstalled ? .ready : .missingSortformer
    }

    /// A speaker count reaches the engine only for the microphone of a legacy
    /// in-person session. Automatic sessions cluster both tracks unconstrained: a
    /// room count would also have to cover remote voices the microphone picked up
    /// from the speakers. Sortformer treats a count as an upper bound, VBx as exact.
    nonisolated static func diarizationOptions(for session: TranscriptSession, source: AudioSource) -> DiarizationOptions {
        DiarizationOptions(
            expectedSpeakerCount: session.captureTopology == .inPerson && source == .me
                ? session.expectedSpeakerCount
                : nil
        )
    }

    nonisolated static func audioURL(for source: AudioSource, microphone: URL?, system: URL?) -> URL? {
        source == .me ? microphone : system
    }

    nonisolated static func diarizationSources(
        for topology: CaptureTopology,
        segments: [TranscriptSegment]
    ) -> [AudioSource] {
        SessionSpeakerAttribution.diarizedSources(for: topology, segments: segments)
    }

    /// The engine a session reports: Standard VBx if any track that produced
    /// speakers used it, since a fallback is what a reader of the transcript
    /// needs to know about. A track that found nobody does not count, unless
    /// no track found anyone.
    nonisolated static func sessionEngine(
        _ outcomes: [(source: AudioSource, outcome: DiarizationOutcome)]
    ) -> DiarizationEngine? {
        guard !outcomes.isEmpty else { return nil }
        let productive = outcomes.filter { !$0.outcome.finalization.ranges.isEmpty }
        let engines = (productive.isEmpty ? outcomes : productive).map { $0.outcome.engine }
        return engines.contains(.fluidAudioVBx) ? .fluidAudioVBx : .sortformerHybrid
    }

    nonisolated static func trackName(_ source: AudioSource) -> String {
        source == .me ? "microphone" : "systemAudio"
    }

    /// Joins per-track results into the one report the session saves. With two
    /// tracks each warning names its track, since both use the same wording. An
    /// automatic session does not warn about a track that completed and found
    /// nobody: that track was only analysed because it might have held speech.
    nonisolated static func combinedFinalization(
        _ outcomes: [(source: AudioSource, outcome: DiarizationOutcome)],
        ranges: [DiarizationRange],
        topology: CaptureTopology
    ) -> DiarizationFinalization {
        let warnings = outcomes.compactMap { source, outcome -> String? in
            guard let warning = outcome.finalization.warning else { return nil }
            if topology == .automatic, outcome.finalization.isAuthoritative, outcome.finalization.ranges.isEmpty {
                return nil
            }
            guard outcomes.count > 1 else { return warning }
            return "\(source == .me ? "Microphone" : "System audio"): \(warning)"
        }
        let trackTimings = Dictionary(uniqueKeysWithValues: outcomes.compactMap { source, outcome in
            outcome.finalization.timings.map { (trackName(source), $0) }
        })
        return DiarizationFinalization(
            ranges: ranges,
            isAuthoritative: outcomes.allSatisfy { $0.outcome.finalization.isAuthoritative },
            warning: warnings.isEmpty ? nil : warnings.joined(separator: " "),
            timings: outcomes.count == 1 ? outcomes[0].outcome.finalization.timings : nil,
            trackTimings: topology == .automatic && !trackTimings.isEmpty ? trackTimings : nil
        )
    }

    private var isFailureState: Bool {
        switch state {
        case .permissionRequired, .modelUnavailable, .failed: true
        default: false
        }
    }

    nonisolated static func appliedCallContext(
        oneSessionContext: CallContext,
        selectedTemplate: CallContextTemplate?,
        appliedAt: Date = Date()
    ) -> AppliedCallContext? {
        if let template = selectedTemplate, !template.context.isEmpty {
            return AppliedCallContext(
                context: template.context,
                appliedAt: appliedAt,
                source: .savedTemplate(id: template.id, name: template.name)
            )
        }
        guard !oneSessionContext.isEmpty else { return nil }
        return AppliedCallContext(context: oneSessionContext, appliedAt: appliedAt, source: .oneSession)
    }

    nonisolated static func shouldClearOneSessionContextAfterStart(
        succeeded: Bool,
        appliedContext: AppliedCallContext?,
        currentRevision: Int,
        capturedRevision: Int
    ) -> Bool {
        succeeded
            && appliedContext?.source.kind == .oneSession
            && currentRevision == capturedRevision
    }

    func reserveCallContextForStart(appliedAt: Date = Date()) -> CallContextStartReservation {
        CallContextStartReservation(
            appliedContext: Self.appliedCallContext(
                oneSessionContext: oneSessionCallContext,
                selectedTemplate: selectedContextTemplate,
                appliedAt: appliedAt
            ),
            oneSessionRevision: oneSessionCallContextRevision
        )
    }

    func completeCallContextStart(
        _ reservation: CallContextStartReservation,
        succeeded: Bool
    ) {
        guard Self.shouldClearOneSessionContextAfterStart(
            succeeded: succeeded,
            appliedContext: reservation.appliedContext,
            currentRevision: oneSessionCallContextRevision,
            capturedRevision: reservation.oneSessionRevision
        ) else { return }
        oneSessionCallContext = CallContext()
        oneSessionCallContextRevision &+= 1
    }

    private func setSelectedContextTemplate(_ id: UUID?) {
        if id != nil, !oneSessionCallContext.isEmpty {
            oneSessionCallContext = CallContext()
            oneSessionCallContextRevision &+= 1
        }
        selectedContextTemplateID = id
        if let id {
            UserDefaults.standard.set(id.uuidString, forKey: "EarsSelectedCallContextTemplateID")
        } else {
            UserDefaults.standard.removeObject(forKey: "EarsSelectedCallContextTemplateID")
        }
    }

    init(
        sessionStore: SessionStore = SessionStore(),
        contextTemplateStore: CallContextTemplateStore = CallContextTemplateStore(),
        automaticallyBootstrap: Bool = true,
        persistTranscriptEdits: (@Sendable (UUID, String) async throws -> TranscriptSession)? = nil,
        coachingFeatureEnabled: Bool = UserDefaults.standard.bool(forKey: "EarsCoachingEnabled"),
        coachingProviderFactory: ((URL) -> any CoachingProviding)? = nil,
        finalizeTranscript: (@MainActor (LocalTranscriptionService, URL?, URL?) async throws -> TranscriptionFinalization)? = nil,
        diarizationBackend: (@Sendable () -> any SpeakerDiarizationBackend)? = nil,
        sortformerDiarizationBackend: (@Sendable () -> any SpeakerDiarizationBackend)? = nil,
        capture: (any AudioCapturing)? = nil,
        loadTranscriptionModel: (@MainActor (LocalTranscriptionService, URL) async throws -> Void)? = nil,
        ingestLiveChunk: (@MainActor (LocalTranscriptionService, AudioChunk) async throws -> [TranscriptSegment]?)? = nil,
        hasMicrophonePermission: (@MainActor () -> Bool)? = nil
    ) {
        self.coachingFeatureEnabled = coachingFeatureEnabled
        store = sessionStore
        self.capture = capture ?? AudioCaptureService()
        self.loadTranscriptionModel = loadTranscriptionModel ?? { transcriber, modelFolder in
            try await transcriber.load(modelFolder: modelFolder)
        }
        self.ingestLiveChunk = ingestLiveChunk ?? { transcriber, chunk in
            try await transcriber.ingest(chunk)
        }
        self.hasMicrophonePermission = hasMicrophonePermission ?? { PermissionManager.hasMicrophonePermission }
        self.persistTranscriptEdits = persistTranscriptEdits ?? { id, text in
            try await sessionStore.updateTranscript(id: id, userEdits: text)
        }
        self.contextTemplateStore = contextTemplateStore
        let savedExecutable = UserDefaults.standard.string(forKey: "EarsClaudeExecutablePath")
        claudeExecutablePath = savedExecutable ?? Self.defaultClaudeExecutablePath()
        claudeModel = UserDefaults.standard.string(forKey: "EarsClaudeModel") ?? ""
        transcriptSyncFolderPath = UserDefaults.standard.string(forKey: "EarsTranscriptSyncFolderPath")
        pendingTranscriptSyncSessionIDs = Set(
            (UserDefaults.standard.stringArray(forKey: Self.pendingTranscriptSyncSessionIDsKey) ?? [])
                .compactMap(UUID.init(uuidString:))
        )
        transcriptSyncFilenames = Self.decodeTranscriptSyncFilenames(
            UserDefaults.standard.dictionary(forKey: Self.transcriptSyncFilenamesKey)
        )
        self.coachingProviderFactory = coachingProviderFactory ?? { url in
            ClaudeCodeCoachingProvider(executableURL: url)
        }
        modelRoot = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Ears/Models", isDirectory: true)
        let backends = DiarizationBackendFactories(
            vbx: diarizationBackend ?? { FluidAudioDiarizationBackend() },
            sortformer: sortformerDiarizationBackend ?? { ExperimentalSortformerDiarizationBackend() }
        )
        diarizationBackends = backends
        recordingResources = RecordingResources(modelRoot: modelRoot, backends: backends)
        // The beta opt-in is gone; Sortformer is the default and VBx is a Settings choice.
        UserDefaults.standard.removeObject(forKey: "EarsExperimentalSortformerEnabled")
        self.finalizeTranscript = finalizeTranscript ?? { transcriber, microphoneURL, systemURL in
            try await transcriber.finalize(microphoneAudioURL: microphoneURL, systemAudioURL: systemURL)
        }
        selectedContextTemplateID = UserDefaults.standard.string(forKey: "EarsSelectedCallContextTemplateID")
            .flatMap(UUID.init(uuidString:))
        if transcriptSyncFolderPath != nil, !pendingTranscriptSyncSessionIDs.isEmpty {
            transcriptSyncError = Self.pendingTranscriptSyncMessage(count: pendingTranscriptSyncSessionIDs.count)
        }
        hotkey.register { [weak self] in self?.toggleRecording() }
        if automaticallyBootstrap {
            Task { await bootstrap() }
        }
    }

    nonisolated static func defaultClaudeExecutablePath() -> String {
        let candidates = [
            "~/.local/bin/claude",
            "/opt/homebrew/bin/claude",
            "/usr/local/bin/claude",
        ]
        return candidates.first {
            FileManager.default.isExecutableFile(atPath: NSString(string: $0).expandingTildeInPath)
        } ?? candidates[0]
    }

    func loadContextTemplatesForBootstrap() async -> String? {
        do {
            contextTemplates = try await contextTemplateStore.loadTemplates()
            if selectedContextTemplateID != nil && selectedContextTemplate == nil {
                setSelectedContextTemplate(nil)
            }
            return nil
        } catch {
            contextTemplates = []
            setSelectedContextTemplate(nil)
            do {
                if let quarantineURL = try await contextTemplateStore.quarantineUnreadableDocument() {
                    return "Saved call context templates were unreadable and reset. The original was preserved at \(quarantineURL.path). Recording remains available."
                }
                return "Saved call context templates were unreadable and reset. Recording remains available."
            } catch {
                return "Saved call context templates could not be loaded or reset. Recording remains available."
            }
        }
    }

    func bootstrap() async {
        do {
            try await refreshLibrary()
            let contextWarning = await loadContextTemplatesForBootstrap()
            sortformerModelInstalled = ExperimentalSortformerDiarizationBackend.hasInstalledModels(
                in: modelRoot.appendingPathComponent("SortformerAB", isDirectory: true)
            )
            let modelPath = UserDefaults.standard.string(forKey: "EarsModelFolder")
            let installState = Self.modelInstallState(
                whisperFolderExists: modelPath.map { FileManager.default.fileExists(atPath: $0) } ?? false,
                diarizationInstalledFlag: UserDefaults.standard.bool(forKey: "EarsDiarizationModelInstalled"),
                vbxInstalled: LocalDiarizationService.modelsAreInstalled(in: modelRoot),
                sortformerInstalled: sortformerModelInstalled
            )
            switch installState {
            case .ready:
                modelFolder = modelPath.map { URL(fileURLWithPath: $0) }
                statusMessage = contextWarning ?? "Local model installed"
            case .missingSortformer:
                state = .modelUnavailable(
                    "Speaker analysis now includes the Sortformer model. Choose Download and Verify Model in Settings to install it (approximately 252 MB)."
                )
                if let contextWarning { statusMessage = contextWarning }
            case .missingAll:
                state = .modelUnavailable("Download and verify the local model to begin.")
                if let contextWarning { statusMessage = contextWarning }
            }
        } catch {
            state = .failed(error.localizedDescription)
        }
    }

    func downloadModel() {
        guard modelProgress == nil, canStart, finalizingSessions.isEmpty else { return }
        recordingResourceGeneration &+= 1
        modelProgress = 0
        modelSetupStage = .downloadingTranscription
        statusMessage = modelSetupStage!.title
        Task {
            do {
                let folder = try await LocalTranscriptionService.downloadModel(to: modelRoot) { [weak self] progress in
                    Task { @MainActor in
                        guard self?.modelSetupStage == .downloadingTranscription else { return }
                        self?.modelProgress = progress
                    }
                }
                modelSetupStage = .verifyingTranscription
                statusMessage = modelSetupStage!.title
                try await transcriber.load(modelFolder: folder)
                await transcriber.reset()
                modelSetupStage = .preparingSpeakers
                statusMessage = modelSetupStage!.title
                try await vbxDiarizer.prepareModels(allowDownload: true)
                await vbxDiarizer.reset()
                modelSetupStage = .preparingSpeakerSeparation
                statusMessage = modelSetupStage!.title
                try await sortformerDiarizer.prepareModels(allowDownload: true)
                await sortformerDiarizer.reset()
                sortformerModelInstalled = true
                modelFolder = folder
                UserDefaults.standard.set(folder.path, forKey: "EarsModelFolder")
                UserDefaults.standard.set(true, forKey: "EarsDiarizationModelInstalled")
                modelProgress = nil
                modelSetupStage = nil
                refreshRecordingPermissions()
                state = microphonePermissionGranted ? .idle : .permissionRequired("Allow microphone access to record your voice.")
                statusMessage = "Models ready — audio stays on this Mac"
            } catch {
                modelProgress = nil
                modelSetupStage = nil
                state = .modelUnavailable(error.localizedDescription)
                statusMessage = "Model download failed"
            }
        }
    }

    /// Prepares the current engines' speaker analysis for the session that is
    /// recovering. Returns a warning when the preferred engine is unavailable, or when
    /// the engine that will run has no models.
    func prepareDiarizersForSession() async -> String? {
        let preparation = await prepareDiarizers(vbx: vbxDiarizer, sortformer: sortformerDiarizer)
        sessionDiarizationEngine = preparation.engine
        diarizationModelsReadyForSession = preparation.modelsReady
        return preparation.warning
    }

    /// Prepares the engine chosen in Settings on the given diarizers. Standard VBx is
    /// always prepared as the fallback.
    private func prepareDiarizers(
        vbx: LocalDiarizationService,
        sortformer: LocalDiarizationService
    ) async -> DiarizerPreparation {
        let preference = preferredDiarizationEngine
        await vbx.reset()
        let vbxWarning = await vbx.prepareModelsWithFallback()
        var sortformerPrepared = false
        var sortformerWarning: String?
        if preference == .sortformerHybrid {
            await sortformer.reset()
            sortformerPrepared = await sortformer.prepareModelsWithFallback() == nil
            if !sortformerPrepared {
                sortformerWarning = "Sortformer speaker analysis is unavailable; standard VBx analysis will be used."
            }
        }
        let engine = Self.sessionDiarizationEngine(preference: preference, sortformerPrepared: sortformerPrepared)
        return DiarizerPreparation(
            engine: engine,
            modelsReady: vbxWarning == nil || sortformerPrepared,
            warning: sortformerWarning ?? (engine == .fluidAudioVBx ? vbxWarning : nil)
        )
    }

    /// Loads the model and speaker analysis on a recording's engines while its capture
    /// runs, after any earlier preparation of the same engines has settled, and records
    /// the task on them for the recording's finalization.
    private func beginPreparation(
        of resources: RecordingResources,
        modelFolder: URL
    ) -> Task<DiarizerPreparation, Error> {
        let previous = resources.preparation
        let preparation = Task {
            _ = try? await previous?.value
            try await loadTranscriptionModel(resources.transcriber, modelFolder)
            await resources.transcriber.reset()
            await resources.transcriber.setDiagnosticsEnabled(diagnosticsEnabled)
            return await prepareDiarizers(vbx: resources.vbxDiarizer, sortformer: resources.sortformerDiarizer)
        }
        resources.preparation = preparation
        return preparation
    }

    func refreshRecordingPermissions() {
        microphonePermissionGranted = hasMicrophonePermission()
    }

    func requestMicrophonePermission() {
        Task {
            if PermissionManager.microphonePermissionDenied {
                PermissionManager.openMicrophoneSettings()
            } else {
                _ = await PermissionManager.requestMicrophonePermission()
            }
            refreshRecordingPermissions()
        }
    }

    func toggleRecording() {
        if isRecording { stopRecording() } else if canStartRecording { startRecording() }
    }

    func applyOneSessionContext(_ context: CallContext) {
        oneSessionCallContext = context.normalized
        oneSessionCallContextRevision &+= 1
        setSelectedContextTemplate(nil)
    }

    func selectContextTemplate(_ id: UUID?) {
        setSelectedContextTemplate(id)
    }

    func setContextEditorPresented(_ isPresented: Bool) {
        isContextEditorPresented = isPresented
    }

    func saveContextTemplate(
        id: UUID?,
        name: String,
        context: CallContext
    ) throws -> Task<CallContextTemplate, Error> {
        guard !isContextMutationInProgress else { throw CallContextMutationError.inProgress }
        isContextMutationInProgress = true
        return Task { @MainActor [self] in
            defer { isContextMutationInProgress = false }
            let existing = id.flatMap { templateID in
                contextTemplates.first { $0.id == templateID }
            }
            let template = CallContextTemplate(
                id: existing?.id ?? UUID(),
                name: name,
                createdAt: existing?.createdAt ?? Date(),
                updatedAt: Date(),
                context: context
            )
            let saved = try await contextTemplateStore.save(template)
            contextTemplates = try await contextTemplateStore.loadTemplates()
            setSelectedContextTemplate(saved.id)
            return saved
        }
    }

    func deleteContextTemplate(id: UUID) throws -> Task<Void, Error> {
        guard !isContextMutationInProgress else { throw CallContextMutationError.inProgress }
        isContextMutationInProgress = true
        return Task { @MainActor [self] in
            defer { isContextMutationInProgress = false }
            try await contextTemplateStore.delete(id: id)
            contextTemplates = try await contextTemplateStore.loadTemplates()
            if selectedContextTemplateID == id { setSelectedContextTemplate(nil) }
        }
    }

    func clearNextCallContext() {
        oneSessionCallContext = CallContext()
        oneSessionCallContextRevision &+= 1
        setSelectedContextTemplate(nil)
    }

    func enableCoaching() {
        guard let session = currentSession else {
            statusMessage = "Start or select a session before enabling coaching."
            return
        }
        enableCoaching(for: session.id, configuredModel: claudeModel)
    }

    func enableCoaching(for expectedSessionID: UUID, configuredModel expectedModel: String) {
        if let reason = coachingUnavailableReason {
            statusMessage = reason
            return
        }
        guard canEnableCoaching, let session = currentSession else {
            statusMessage = "Wait until the session is ready before enabling coaching."
            return
        }
        guard session.id == expectedSessionID, claudeModel == expectedModel else {
            statusMessage = "The session or Claude model changed. Review consent again before enabling coaching."
            return
        }
        let executableURL = URL(
            fileURLWithPath: NSString(string: claudeExecutablePath).expandingTildeInPath
        )
        let coordinator = CoachingCoordinator(provider: coachingProviderFactory(executableURL))
        let coachingSessionID = session.id
        coordinator.onRecordChange = { [weak self, weak coordinator] record in
            guard let self, let coordinator,
                  self.coachingCoordinator === coordinator
                    || self.retainedCoachingCoordinators[coachingSessionID] === coordinator else { return }
            self.applyCoachingRecord(record, for: coachingSessionID)
        }
        coachingCoordinator?.disable()
        releaseRetainedCoaching(for: session.id)
        attachCoachingCoordinator(coordinator)
        let model = expectedModel.trimmingCharacters(in: .whitespacesAndNewlines)
        coordinator.enable(session: session, configuredModel: model.isEmpty ? nil : model)
        coordinator.ingest(visibleSegments, speakerNames: session.speakerNames)
        if session.status == .ready {
            coordinator.generatePostCall(for: session)
        }
    }

    func pauseCoaching() {
        coachingCoordinator?.pause()
    }

    func resumeCoaching() {
        coachingCoordinator?.resume()
        if let session = currentSession, session.status == .ready {
            generatePostCallCoaching(for: session)
        }
    }

    func disableCoaching() {
        coachingCoordinator?.disable()
        if let sessionID = currentSession?.id { releaseRetainedCoaching(for: sessionID) }
        objectWillChange.send()
    }

    func regenerateCoaching() {
        guard let session = currentSession, session.status == .ready else { return }
        if coachingCoordinator == nil || coachingMode == .disabled {
            enableCoaching()
        } else {
            generatePostCallCoaching(for: session)
        }
    }

    func clearCoaching() async {
        guard !isClearingCoaching else { return }
        guard recoveringSessionID == nil else {
            statusMessage = "Wait for recovery to finish before clearing coaching data."
            return
        }
        isClearingCoaching = true
        if let coordinator = coachingCoordinator {
            coordinator.clear()
        } else {
            applyCoachingRecord(nil)
        }
        coachingObservation = nil
        coachingCoordinator = nil
        if let sessionID = currentSession?.id { releaseRetainedCoaching(for: sessionID) }
        await coachingPersistenceTask?.value
        isClearingCoaching = false
        objectWillChange.send()
    }

    private func attachCoachingCoordinator(_ coordinator: CoachingCoordinator?) {
        coachingCoordinator = coordinator
        coachingObservation = coordinator?.objectWillChange.sink { [weak self] in
            self?.objectWillChange.send()
        }
    }

    func leaveCurrentCoachingSession() {
        if let sessionID = currentSession?.id, retainedCoachingCoordinators[sessionID] == nil {
            coachingCoordinator?.disable()
        }
        attachCoachingCoordinator(nil)
    }

    private func releaseRetainedCoaching(for sessionID: UUID) {
        retainedCoachingCoordinators[sessionID] = nil
        retainedCoachingSessions[sessionID] = nil
    }

    private func generatePostCallCoaching(for session: TranscriptSession) {
        let coordinator = retainedCoachingCoordinators[session.id]
            ?? (currentSession?.id == session.id ? coachingCoordinator : nil)
        guard let coordinator, coordinator.mode == .active else { return }
        // Live coaching assumed the microphone was the user. If finalization found
        // several people on it, the analysis would attribute the whole room to
        // "Me", so it waits until the user names themselves.
        if let reason = session.coachingUnavailableReason {
            backgroundFinalizationErrors[session.id] = "\(title(for: session)): Post-call coaching skipped. \(reason)"
            releaseRetainedCoaching(for: session.id)
            return
        }
        coordinator.generatePostCall(for: session)
        guard retainedCoachingCoordinators[session.id] === coordinator else { return }
        let generation = coordinator.postCallGeneration
        Task { [weak self] in
            await coordinator.waitForPostCall()
            guard let self, coordinator.postCallGeneration == generation,
                  retainedCoachingCoordinators[session.id] === coordinator else { return }
            await coachingPersistenceTask?.value
            guard coordinator.postCallGeneration == generation,
                  retainedCoachingCoordinators[session.id] === coordinator else { return }
            if let error = coordinator.errorMessage {
                backgroundFinalizationErrors[session.id] = "\(title(for: session)): Post-call coaching failed: \(error)"
            }
            releaseRetainedCoaching(for: session.id)
        }
    }

    func startRecording() {
        guard !isContextEditorPresented else {
            statusMessage = "Apply or cancel call context edits before starting a recording."
            return
        }
        guard !isContextMutationInProgress else {
            statusMessage = "Finish saving call context before starting a recording."
            return
        }
        guard canStart else { return }
        guard let modelFolder else {
            state = .modelUnavailable("Download the local model before recording.")
            return
        }
        guard hasMicrophonePermission() else {
            state = .permissionRequired("Microphone permission is required. System Audio Recording permission is also required by macOS.")
            requestMicrophonePermission()
            return
        }

        leaveCurrentCoachingSession()
        recordingResourceGeneration &+= 1
        state = .preparing
        pendingCaptureFailure = nil
        statusMessage = "Starting capture…"
        let resources = recordingResources
        let contextReservation = reserveCallContextForStart()
        let appliedContext = contextReservation.appliedContext
        let session = TranscriptSession(
            status: .recording,
            captureTopology: .automatic,
            appliedCallContext: appliedContext
        )
        currentSession = session
        visibleSegments = []
        editedTranscript = ""
        elapsed = 0
        resetMeters()

        // Capture starts before the model loads, so nothing said while it loads is
        // lost: the recovery files hold it for the whole-file pass, and live chunks
        // wait in bufferedLiveChunks until the transcriber is ready.
        Task {
            let preparation: Task<DiarizerPreparation, Error>
            do {
                let urls = try await store.audioURLs(for: session.id)
                audioURLs = urls
                let recovery = RecoveryRecord(
                    session: session,
                    microphoneAudioPath: urls.microphone.path,
                    systemAudioPath: urls.system.path,
                    audioActivityState: .empty
                )
                captureDiagnosticEvents = []
                activeRecovery = recovery
                try await store.writeRecovery(recovery)
                bufferedLiveChunks = []
                isLiveModelReady = false
                captureSessionID = session.id
                try await capture.start(microphoneURL: urls.microphone, systemURL: urls.system) { [weak self] chunk in
                    Task { await self?.ingest(chunk, for: session.id) }
                } failureHandler: { [weak self] message in
                    Task { @MainActor in await self?.handleCaptureFailure(message, for: session.id) }
                } eventHandler: { [weak self] event in
                    Task { @MainActor in await self?.handleCaptureEvent(event, for: session.id) }
                }
                if let pendingCaptureFailure {
                    self.pendingCaptureFailure = nil
                    throw AudioCaptureError.systemAudioCaptureFailed(pendingCaptureFailure)
                }
                state = .recording
                completeCallContextStart(contextReservation, succeeded: true)
                statusMessage = Self.loadingModelWhileRecordingMessage
                startTimer()
                preparation = beginPreparation(of: resources, modelFolder: modelFolder)
            } catch {
                let startError = error
                completeCallContextStart(contextReservation, succeeded: false)
                var stopError: Error?
                do {
                    try await capture.stop()
                } catch {
                    stopError = error
                }
                pendingCaptureFailure = nil
                captureSessionID = nil
                bufferedLiveChunks = nil
                isStoppingCapture = true
                state = permissionOrFailure(startError)
                if let stopError {
                    statusMessage = "\(startError.localizedDescription) Capture cleanup also failed: \(stopError.localizedDescription)"
                } else {
                    statusMessage = startError.localizedDescription
                }
                await persistRecoveryFailure(startError.localizedDescription)
                isStoppingCapture = false
                return
            }
            await startLiveTranscription(for: session.id, after: preparation, on: resources.transcriber)
        }
    }

    /// Recording status while capture runs and the model is still loading.
    static let loadingModelWhileRecordingMessage = "Recording; loading local model…"
    static let recordingMessage = "Recording system audio and microphone"

    /// Waits for the recording's model, then hands the transcriber the chunks captured
    /// while it loaded, oldest first, before any chunk that arrives afterwards. If the
    /// user stopped meanwhile, finalization waits for the model instead and the chunks
    /// are dropped: the whole-file pass reads the same audio from the recovery files.
    private func startLiveTranscription(
        for sessionID: UUID,
        after preparation: Task<DiarizerPreparation, Error>,
        on transcriber: LocalTranscriptionService
    ) async {
        let diarizers: DiarizerPreparation
        do {
            diarizers = try await preparation.value
        } catch {
            await failRecordingAfterCaptureStarted(error, for: sessionID)
            return
        }
        guard captureSessionID == sessionID, state == .recording else { return }
        isLiveModelReady = true
        if let warning = diarizers.warning {
            statusMessage = warning
        } else if statusMessage == Self.loadingModelWhileRecordingMessage {
            statusMessage = Self.recordingMessage
        }
        while let chunks = bufferedLiveChunks, !chunks.isEmpty {
            bufferedLiveChunks = []
            for chunk in chunks {
                await transcribeLive(chunk, on: transcriber, for: sessionID)
                guard captureSessionID == sessionID else { return }
            }
        }
        bufferedLiveChunks = nil
    }

    /// Ends a recording whose model failed to load after capture had started. Capture
    /// stops, the recovery record keeps the audio with the error as its failure reason,
    /// and the error is shown as it is for a recording that could not start.
    private func failRecordingAfterCaptureStarted(_ error: Error, for sessionID: UUID) async {
        guard captureSessionID == sessionID, state == .recording else { return }
        let message = error.localizedDescription
        isStoppingCapture = true
        state = permissionOrFailure(error)
        statusMessage = message
        stopTimer()
        // Read before stopping, which resets the capture clocks: a load can fail before
        // the first checkpoint, and recovering this audio needs the gap for the echo filter.
        if activeRecovery?.session.microphoneStartDelay == nil {
            activeRecovery?.session.microphoneStartDelay = capture.microphoneStartDelay
        }
        do {
            try await capture.stop()
        } catch {
            statusMessage = "\(message) Capture cleanup also failed: \(error.localizedDescription)"
        }
        captureSessionID = nil
        bufferedLiveChunks = nil
        await persistRecoveryFailure(message)
        isStoppingCapture = false
    }

    func stopRecording() {
        guard isRecording, var session = currentSession else { return }
        session.endedAt = Date()
        // Read before stopping: stopping resets the capture clocks.
        session.microphoneStartDelay = capture.microphoneStartDelay ?? activeRecovery?.session.microphoneStartDelay
        coachingCoordinator?.prepareForFinalization()
        state = .finalizing
        isStoppingCapture = true
        statusMessage = "Stopping capture…"
        stopTimer()
        Task {
            do {
                try await capture.stop()
                captureSessionID = nil
                bufferedLiveChunks = nil
                session = Self.preservingLatestCoaching(in: session, latest: currentSession)
                finalizeStoppedRecording(session, recovery: activeRecovery)
                activeRecovery = nil
                audioURLs = nil
                isStoppingCapture = false
                statusMessage = "Finalizing transcript; you can start the next recording"
            } catch {
                captureSessionID = nil
                bufferedLiveChunks = nil
                state = .failed(error.localizedDescription)
                statusMessage = "Capture could not stop cleanly; recovery audio was retained"
                await persistRecoveryFailure(error.localizedDescription)
                isStoppingCapture = false
            }
        }
    }

    /// Capture must be closed before transferring these resources to background work.
    /// Returning the task also lets lifecycle tests suspend inference without audio hardware.
    @discardableResult
    func finalizeStoppedRecording(
        _ stoppedSession: TranscriptSession,
        recovery: RecoveryRecord?
    ) -> Task<Void, Never> {
        let resources = recordingResources
        let resourceGeneration = recordingResourceGeneration
        let preparation = resources.preparation
        resources.preparation = nil
        let urls = audioURLs ?? recovery.map {
            (microphone: URL(fileURLWithPath: $0.microphoneAudioPath), system: URL(fileURLWithPath: $0.systemAudioPath))
        }
        let captureEvents = captureDiagnosticEvents
        let diagnosticsEnabled = diagnosticsEnabled
        let retainDebugAudio = retainAllCapturedAudio
        let preparedEngine = sessionDiarizationEngine
        let preparedDiarizationReady = diarizationModelsReadyForSession
        if let coordinator = coachingCoordinator {
            coordinator.prepareForFinalization()
            retainedCoachingCoordinators[stoppedSession.id] = coordinator
            retainedCoachingSessions[stoppedSession.id] = stoppedSession
        }
        let nextResources = RecordingResources(modelRoot: modelRoot, backends: diarizationBackends)
        recordingResources = nextResources
        finalizingSessions.append(stoppedSession)
        backgroundFinalizationErrors[stoppedSession.id] = nil
        finalizationWarnings[stoppedSession.id] = nil
        return Task {
            do {
                // A recording stopped while its model was still loading waits for it
                // here. A failed load fails finalization and keeps the recovery audio.
                let diarizers = try await preparation?.value
                let engine = diarizers?.engine ?? preparedEngine
                let diarizationReady = diarizers?.modelsReady ?? preparedDiarizationReady
                let finalization = try await finalizeTranscript(resources.transcriber, urls?.microphone, urls?.system)
                let analysis = await analyzeSpeakers(
                    finalization.segments,
                    session: stoppedSession,
                    microphone: urls?.microphone,
                    system: urls?.system,
                    engine: engine,
                    vbxDiarizer: resources.vbxDiarizer,
                    sortformerDiarizer: resources.sortformerDiarizer
                )
                let diarization = analysis.finalization
                let segments = analysis.segments
                var session = stoppedSession
                session.status = .ready
                session.segments = segments
                session.diarizationEngine = analysis.engine
                session.speakerEcho = analysis.echo
                populateDefaultSpeakerNames(in: &session)
                let formatted = TranscriptFormatter.format(session)
                let processed = try await postProcessor.process(formatted)
                session.userEdits = processed
                session.title = generatedTitle(for: session)
                session = Self.preservingLatestCoaching(in: session, latest: latestSession(for: stoppedSession.id))
                await coachingPersistenceTask?.value
                session = Self.preservingLatestCoaching(in: session, latest: latestSession(for: stoppedSession.id))
                try await store.save(session)
                let transcriptSyncWarning = syncTranscriptCopy(session: session, editedText: processed)
                let diagnosticsWarning = await persistDiagnosticsIfEnabled(
                    for: session.id, transcriber: resources.transcriber, enabled: diagnosticsEnabled
                )
                let diarizationDiagnosticsWarning = await persistDiarizationDiagnosticsIfEnabled(
                    diarization,
                    for: session.id,
                    enabled: retainDebugAudio
                )
                let totalLatency = finalization.latencies.values.reduce(0, +)
                let authoritativeLatency = finalization.latencies["authoritative-pass"] ?? 0
                let sessionDuration = max(0.1, (session.endedAt ?? session.startedAt).timeIntervalSince(session.startedAt))
                let rtf = totalLatency / sessionDuration
                let finalizationMetrics = String(
                    format: "TRANSCRIBE_FINALIZATION_METRICS total=%.3fs authoritative=%.3fs rtf=%.3f",
                    totalLatency,
                    authoritativeLatency,
                    rtf
                )
                print(String(
                    format: "TRANSCRIBE_FINALIZATION_METRICS total=%.3fs authoritative=%.3fs rtf=%.3f",
                    totalLatency,
                    authoritativeLatency,
                    rtf
                ))
                let captureDiagnosticsWarning = await persistCaptureDiagnosticsIfEnabled(
                    for: session.id, events: captureEvents, enabled: diagnosticsEnabled
                )
                let microphoneIncompleteWarning = recovery?.isMicrophoneCaptureComplete == false
                    ? "Microphone capture was interrupted and may be incomplete."
                    : nil
                let mismatchWarning = await Self.topologyMismatchWarning(
                    topology: session.captureTopology,
                    microphoneURL: urls?.microphone,
                    systemURL: urls?.system
                )
                let retention = CaptureTopologyAdvisor.retention(
                    diarizedSources: session.captureTopology.diarizedSources,
                    hasTranscriptionWarning: finalization.warning != nil,
                    hasDiarizationFailure: analysis.hasFailure(diarizationReady: diarizationReady),
                    retainDebugAudio: retainDebugAudio,
                    microphoneCaptureComplete: recovery?.isMicrophoneCaptureComplete != false,
                    hasMismatch: mismatchWarning != nil
                )
                try await store.completeRecovery(
                    for: session.id,
                    retainingSystemAudio: retention.retainSystemAudio,
                    preserveMicrophoneAudio: retention.preserveMicrophoneAudio
                )
                var coachingPersistenceWarning: String?
                do {
                    try await reconcileFinalizedCoaching(in: &session)
                } catch {
                    session = Self.preservingLatestCoaching(in: session, latest: latestSession(for: session.id))
                    coachingPersistenceWarning = "Transcript finalized, but coaching data could not be reconciled: \(error.localizedDescription)"
                }
                let warnings = [
                    finalization.warning,
                    diarization.warning,
                    diagnosticsWarning,
                    captureDiagnosticsWarning,
                    microphoneIncompleteWarning,
                    mismatchWarning,
                    diarizationDiagnosticsWarning,
                    coachingPersistenceWarning,
                    transcriptSyncWarning,
                ].compactMap { $0 }
                if !warnings.isEmpty {
                    finalizationWarnings[session.id] = warnings.joined(separator: " ")
                }
                let completionMessage = (warnings + [finalizationMetrics]).joined(separator: " ")
                if retainedCoachingCoordinators[session.id] != nil {
                    retainedCoachingSessions[session.id] = session
                }
                if currentSession?.id == session.id, state == .finalizing, recoveringSessionID == nil {
                    currentSession = session
                    visibleSegments = segments
                    editedTranscript = processed
                    state = .ready
                    statusMessage = completionMessage.isEmpty ? "Review, edit, then copy or export" : completionMessage
                }
                generatePostCallCoaching(for: session)
                if retainedCoachingCoordinators[session.id]?.mode == .disabled {
                    releaseRetainedCoaching(for: session.id)
                }
            } catch {
                retainedCoachingCoordinators[stoppedSession.id]?.disable()
                releaseRetainedCoaching(for: stoppedSession.id)
                var message = "Finalization failed; recovery audio was retained: \(error.localizedDescription)"
                if var failedRecovery = recovery {
                    failedRecovery.session = Self.preservingLatestCoaching(
                        in: failedRecovery.session, latest: latestSession(for: stoppedSession.id)
                    )
                    // Stop read the capture's start gap; the record may predate the first
                    // checkpoint, as when Stop comes while the model is still loading.
                    if failedRecovery.session.microphoneStartDelay == nil {
                        failedRecovery.session.microphoneStartDelay = stoppedSession.microphoneStartDelay
                    }
                    failedRecovery.markRecoveryFailed(error.localizedDescription)
                    do {
                        try await store.writeRecovery(failedRecovery)
                    } catch {
                        message += " Recovery metadata could not be saved: \(error.localizedDescription)"
                    }
                }
                backgroundFinalizationErrors[stoppedSession.id] = "\(title(for: stoppedSession)): \(message)"
                if currentSession?.id == stoppedSession.id, state == .finalizing, recoveringSessionID == nil {
                    state = .failed(error.localizedDescription)
                    statusMessage = message
                }
            }
            finalizingSessions.removeAll { $0.id == stoppedSession.id }
            // Reuse loaded engines when no new recording has claimed the replacement.
            if recordingResources === nextResources, recordingResourceGeneration == resourceGeneration {
                recordingResources = resources
            }
            do {
                try await refreshLibrary()
            } catch {
                backgroundFinalizationErrors[stoppedSession.id] = "Could not refresh the session list: \(error.localizedDescription)"
            }
        }
    }

    func setTranscriptFromEditor(_ text: String) {
        guard canEditTranscript else { return }
        editedTranscript = text
        // Typing starts a new branch of history, as it does for the editor's
        // own redo. The revision stays: the editor keeps the typing.
        if canRedoSpeakerChange { speakerChangeHistory.redo = [] }
        saveEdits()
    }

    func saveEdits() {
        guard let session = currentSession, session.status == .ready,
              !deletingSessionIDs.contains(session.id),
              !isRenamingSpeaker, !isUpdatingDiarization else { return }
        let revision = (editRevisions[session.id] ?? 0) &+ 1
        editRevisions[session.id] = revision
        editDrafts[session.id] = EditDraft(text: editedTranscript, revision: revision)
        cacheEdits(editedTranscript, for: session.id)
        scheduleEditSave(for: session.id, debounce: true)
    }

    private func cacheEdits(_ text: String, for id: UUID) {
        editOverrides[id] = text
        if currentSession?.id == id { currentSession?.userEdits = text }
        if let index = history.firstIndex(where: { $0.id == id }) {
            history[index].userEdits = text
        }
    }

    private func applyingEdits(to session: TranscriptSession) -> TranscriptSession {
        var result = session
        if let text = editOverrides[session.id] { result.userEdits = text }
        return result
    }

    private func scheduleEditSave(for id: UUID, debounce: Bool) {
        guard let draft = editDrafts[id] else { return }
        let previous = editSaveTasks[id]
        previous?.cancel()
        editSaveTasks[id] = Task { [weak self, persistTranscriptEdits] in
            // Cancellation only skips the debounce. An already submitted store
            // write must finish before the next revision can be written.
            await previous?.value
            if debounce { try? await Task.sleep(for: .milliseconds(300)) }
            guard !Task.isCancelled, let self,
                  editDrafts[id]?.revision == draft.revision else { return }
            do {
                let updated = try await persistTranscriptEdits(id, draft.text)
                guard editDrafts[id]?.revision == draft.revision else { return }
                editDrafts[id] = nil
                editSaveErrors[id] = nil
                cacheEdits(draft.text, for: id)
                syncTranscriptCopy(session: updated, editedText: draft.text)
            } catch {
                guard editDrafts[id]?.revision == draft.revision else { return }
                editSaveErrors[id] = "Transcript edits could not be saved: \(error.localizedDescription)"
            }
        }
    }

    /// Used by metadata transformations and normal termination. Failed drafts
    /// stay in memory and can be retried; a failed flush must not permit quit.
    func flushTranscriptEdits(sessionIDs: Set<UUID>? = nil) async throws {
        let ids = sessionIDs ?? Set(editDrafts.keys)
        for id in ids { scheduleEditSave(for: id, debounce: false) }
        let tasks = ids.compactMap { editSaveTasks[$0] }
        for task in tasks { await task.value }
        if let id = ids.first(where: { editDrafts[$0] != nil }) {
            throw NSError(domain: "Ears.Edits", code: 1, userInfo: [
                NSLocalizedDescriptionKey: editSaveErrors[id] ?? "Transcript edits are still pending. Retry saving before continuing."
            ])
        }
    }

    func prepareToQuit() async -> Bool {
        guard !isFlushingEdits else { return false }
        isFlushingEdits = true
        defer { isFlushingEdits = false }
        do {
            try await flushTranscriptEdits()
            return true
        } catch {
            libraryError = error.localizedDescription
            return false
        }
    }

    func dismissLibraryError() { libraryError = nil }

    func retryTranscriptEdits() {
        for id in editDrafts.keys { scheduleEditSave(for: id, debounce: false) }
    }

    func chooseTranscriptSyncFolder() {
        let panel = NSOpenPanel()
        panel.title = "Choose Transcript Sync Folder"
        panel.prompt = "Choose"
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        if let transcriptSyncFolderPath {
            panel.directoryURL = URL(fileURLWithPath: transcriptSyncFolderPath, isDirectory: true)
        }
        guard panel.runModal() == .OK, let folderURL = panel.url else { return }
        transcriptSyncConfigurationRevision &+= 1
        if folderURL.path != transcriptSyncFolderPath {
            // Remembered names point into the previous folder; the new one starts clean.
            transcriptSyncFilenames.removeAll()
            persistTranscriptSyncFilenames()
        }
        transcriptSyncFolderPath = folderURL.path
        transcriptSyncError = pendingTranscriptSyncSessionIDs.isEmpty
            ? nil
            : Self.pendingTranscriptSyncMessage(count: pendingTranscriptSyncSessionIDs.count)
        UserDefaults.standard.set(folderURL.path, forKey: "EarsTranscriptSyncFolderPath")
        if let session = currentSession, session.status == .ready {
            syncTranscriptCopy(session: session, editedText: editedTranscript)
        }
    }

    func stopTranscriptFolderSync() {
        transcriptSyncConfigurationRevision &+= 1
        transcriptSyncFolderPath = nil
        transcriptSyncError = nil
        pendingTranscriptSyncSessionIDs.removeAll()
        persistPendingTranscriptSyncSessionIDs()
        transcriptSyncFilenames.removeAll()
        persistTranscriptSyncFilenames()
        UserDefaults.standard.removeObject(forKey: "EarsTranscriptSyncFolderPath")
    }

    func retryTranscriptFolderSync() {
        guard transcriptSyncFolderPath != nil, !pendingTranscriptSyncSessionIDs.isEmpty else { return }
        let configurationRevision = transcriptSyncConfigurationRevision
        let sessionIDs = pendingTranscriptSyncSessionIDs
        Task {
            for sessionID in sessionIDs {
                guard transcriptSyncConfigurationRevision == configurationRevision,
                      transcriptSyncFolderPath != nil else { return }
                do {
                    guard let session = try await store.session(id: sessionID) else {
                        clearPendingTranscriptSyncSessionIDs(Set([sessionID]))
                        continue
                    }
                    guard transcriptSyncConfigurationRevision == configurationRevision,
                          transcriptSyncFolderPath != nil else { return }
                    syncTranscriptCopy(
                        session: session,
                        editedText: session.userEdits ?? TranscriptFormatter.format(session)
                    )
                } catch {
                    transcriptSyncError = "Folder sync retry failed: \(error.localizedDescription)"
                }
            }
            if transcriptSyncConfigurationRevision == configurationRevision,
               pendingTranscriptSyncSessionIDs.isEmpty {
                showSuccess("Transcript folder sync restored")
            }
        }
    }

    func copyTranscript() {
        guard canCopy else { return }
        lastGoogleDocumentURL = nil
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(editedTranscript, forType: .string)
        showSuccess("Transcript copied")
    }

    func exportLocally(format: TranscriptExportFormat) {
        guard canExport, format != .googleDoc, let session = currentSession else { return }
        do {
            let payload = try transcriptExporter.makePayload(
                format: format,
                session: session,
                editedText: editedTranscript
            )
            let panel = NSSavePanel()
            panel.title = "Export Transcript"
            panel.nameFieldStringValue = payload.suggestedFilename
            panel.canCreateDirectories = true
            panel.allowedContentTypes = [contentType(for: format)]
            guard panel.runModal() == .OK, let url = panel.url else { return }
            beginAction("Exporting \(format.displayName)…")
            try payload.data.write(to: url, options: .atomic)
            finishAction(success: "Exported \(url.lastPathComponent)")
        } catch {
            finishAction(failure: "Export failed: \(error.localizedDescription)")
        }
    }

    func exportToGoogle() {
        guard canExport, let session = currentSession else { return }
        let editedText = editedTranscript
        beginAction("Exporting to Google Docs…")
        lastGoogleDocumentURL = nil
        Task {
            do {
                let window = NSApp.keyWindow ?? NSApp.windows.first(where: \.isVisible)
                let token = try await googleAccount.accessToken(presenting: window)
                let payload = try transcriptExporter.makePayload(
                    format: .googleDoc,
                    session: session,
                    editedText: editedText
                )
                guard let uploadText = String(data: payload.data, encoding: .utf8) else {
                    throw CocoaError(.fileReadInapplicableStringEncoding)
                }
                let document = try await googleDocumentExporter.export(
                    title: payload.suggestedFilename,
                    editedText: uploadText,
                    accessToken: token
                )
                lastGoogleDocumentURL = document.webViewLink
                finishAction(success: "Created Google Doc “\(document.name)”")
            } catch {
                finishAction(failure: "Google Docs export failed: \(error.localizedDescription)")
            }
        }
    }

    func connectGoogleAccount() {
        guard !isTranscriptActionInProgress else { return }
        beginAction("Connecting Google account…")
        Task {
            do {
                let window = NSApp.keyWindow ?? NSApp.windows.first(where: \.isVisible)
                try await googleAccount.connect(presenting: window)
                finishAction(success: "Google account connected")
            } catch {
                finishAction(failure: error.localizedDescription)
            }
        }
    }

    func disconnectGoogleAccount() {
        guard !isTranscriptActionInProgress else { return }
        beginAction("Disconnecting Google account…")
        Task {
            do {
                try await googleAccount.disconnect()
                finishAction(success: "Google account disconnected and access revoked")
            } catch {
                finishAction(failure: "Google account could not be disconnected: \(error.localizedDescription)")
            }
        }
    }

    @discardableResult
    func handleGoogleSignInURL(_ url: URL) -> Bool {
        googleAccount.handle(url)
    }

    func selectHistory(_ session: TranscriptSession) {
        guard canSelectHistory else { return }
        leaveCurrentCoachingSession()
        let session = applyingEdits(to: history.first(where: { $0.id == session.id }) ?? session)
        var cleanedSession = Self.preservingLatestCoaching(
            in: session, latest: retainedCoachingSessions[session.id]
        )
        let original = session.userEdits ?? TranscriptFormatter.format(session)
        let cleaned = TranscriptSanitizer.clean(original)
        cleanedSession.userEdits = cleaned
        currentSession = cleanedSession
        attachCoachingCoordinator(retainedCoachingCoordinators[session.id])
        visibleSegments = cleanedSession.segments
        editedTranscript = cleaned
        state = .ready
        statusMessage = "Viewing saved transcript"
        if cleaned != original { saveEdits() }
    }

    func title(for session: TranscriptSession) -> String {
        let cleaned = session.title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return cleaned.isEmpty ? generatedTitle(for: session) : cleaned
    }

    func renameSession(_ session: TranscriptSession, to title: String) {
        Task {
            do {
                var renamed = try await store.renameSession(id: session.id, title: title)
                renamed = applyingEdits(to: renamed)
                if currentSession?.id == session.id {
                    renamed = Self.preservingLatestCoaching(in: renamed, latest: currentSession)
                    currentSession = renamed
                }
                syncTranscriptCopy(
                    session: renamed,
                    editedText: renamed.userEdits ?? TranscriptFormatter.format(renamed)
                )
                try await refreshLibrary()
                statusMessage = "Session renamed"
            } catch {
                libraryError = "Rename failed: \(error.localizedDescription)"
            }
        }
    }

    func renameSpeaker(_ speakerID: String, to displayName: String) {
        guard let session = currentSession else { return }
        let oldName = session.speakerNames[speakerID] ?? TranscriptFormatter.defaultSpeakerName(for: speakerID)
        let newName = displayName.trimmingCharacters(in: .whitespacesAndNewlines)
        applySpeakerChange(.rename(speakerID: speakerID, from: oldName, to: newName), step: .make)
    }

    /// Folds `speakerID` into `targetID`, so every line of the first speaker
    /// becomes the second's.
    func mergeSpeaker(_ speakerID: String, into targetID: String) {
        guard let session = currentSession, speakerID != targetID else { return }
        applySpeakerChange(.merge(SpeakerMerge(merging: speakerID, into: targetID, in: session)), step: .make)
    }

    /// Whether the current session has a speaker rename or merge to undo or redo.
    var canUndoSpeakerChange: Bool {
        speakerChangeHistory.sessionID == currentSession?.id && !speakerChangeHistory.undo.isEmpty
    }
    var canRedoSpeakerChange: Bool {
        speakerChangeHistory.sessionID == currentSession?.id && !speakerChangeHistory.redo.isEmpty
    }

    /// What the transcript's Undo and Redo reach once the user's own edits are used up.
    var speakerChangeUndoAction: TranscriptModelAction? {
        guard canUndoSpeakerChange, let change = speakerChangeHistory.undo.last else { return nil }
        return TranscriptModelAction(name: change.actionName, revision: speakerChangeHistory.revision) { [weak self] in
            self?.undoSpeakerChange()
        }
    }
    var speakerChangeRedoAction: TranscriptModelAction? {
        guard canRedoSpeakerChange, let change = speakerChangeHistory.redo.last else { return nil }
        return TranscriptModelAction(name: change.actionName, revision: speakerChangeHistory.revision) { [weak self] in
            self?.redoSpeakerChange()
        }
    }

    /// Takes back the current session's latest speaker rename or merge.
    func undoSpeakerChange() {
        guard canUndoSpeakerChange, let change = speakerChangeHistory.undo.last else { return }
        applySpeakerChange(change, step: .undo)
    }

    /// Makes again the speaker change the latest undo took back.
    func redoSpeakerChange() {
        guard canRedoSpeakerChange, let change = speakerChangeHistory.redo.last else { return }
        applySpeakerChange(change, step: .redo)
    }

    private enum SpeakerChangeStep { case make, undo, redo }

    private func applySpeakerChange(_ change: SpeakerChange, step: SpeakerChangeStep) {
        guard let session = currentSession else { return }
        let undoing = step == .undo
        let successMessage: String
        let failurePrefix: String
        switch (step, change) {
        case (.make, .rename):
            (successMessage, failurePrefix) = ("Speaker renamed", "Speaker rename failed")
        case (.make, .merge):
            (successMessage, failurePrefix) = ("Speakers merged", "Speaker merge failed")
        case (.undo, _):
            (successMessage, failurePrefix) = ("Undid \(change.actionName.lowercased())", "Undo failed")
        case (.redo, _):
            (successMessage, failurePrefix) = ("Redid \(change.actionName.lowercased())", "Redo failed")
        }
        relabelSpeakers(
            successMessage: successMessage,
            failurePrefix: failurePrefix,
            change: { sessionID, currentEdits in
                switch change {
                case let .rename(speakerID, oldName, newName):
                    try await self.store.renameSpeaker(
                        sessionID: sessionID,
                        speakerID: speakerID,
                        to: undoing ? oldName : newName,
                        currentUserEdits: currentEdits
                    )
                case let .merge(merge) where undoing:
                    try await self.store.unmergeSpeaker(sessionID: sessionID, merge, currentUserEdits: currentEdits)
                case let .merge(merge):
                    try await self.store.mergeSpeaker(
                        sessionID: sessionID,
                        speakerID: merge.speakerID,
                        into: merge.targetID,
                        currentUserEdits: currentEdits
                    )
                }
            },
            relabelLatest: { transcript, before in
                switch change {
                case let .rename(speakerID, oldName, newName):
                    SessionStore.relabelingSpeaker(speakerID, to: undoing ? oldName : newName, in: transcript, for: before)
                case let .merge(merge) where undoing:
                    before.unmergingSpeaker(merge, in: transcript).userEdits ?? transcript
                case let .merge(merge):
                    before.mergingSpeaker(merge.speakerID, into: merge.targetID, in: transcript).userEdits ?? transcript
                }
            },
            onSuccess: { self.recordSpeakerChange(change, step: step, in: session.id) },
            onFailure: { error in
                // The store refuses a step once the speakers have changed
                // under it; anything else, such as edits that could not be
                // saved first, leaves the history good to try again.
                if step != .make, error is SessionStoreError { self.dropSpeakerChangeHistory(for: session.id) }
            }
        )
    }

    private func recordSpeakerChange(_ change: SpeakerChange, step: SpeakerChangeStep, in sessionID: UUID) {
        switch step {
        case .make:
            if case let .rename(_, oldName, newName) = change, oldName == newName { return }
            if speakerChangeHistory.sessionID != sessionID {
                speakerChangeHistory = SpeakerChangeHistory(sessionID: sessionID, revision: speakerChangeHistory.revision)
            }
            speakerChangeHistory.undo.append(change)
            speakerChangeHistory.redo = []
        case .undo:
            guard speakerChangeHistory.sessionID == sessionID else { return }
            speakerChangeHistory.undo.removeLast()
            speakerChangeHistory.redo.append(change)
        case .redo:
            guard speakerChangeHistory.sessionID == sessionID else { return }
            speakerChangeHistory.redo.removeLast()
            speakerChangeHistory.undo.append(change)
        }
        speakerChangeHistory.lastApplied = (change: change, undone: step == .undo)
        speakerChangeHistory.revision &+= 1
    }

    /// Forgets a session's speaker changes once one of them cannot be taken
    /// back or made again, since those before it rest on it.
    private func dropSpeakerChangeHistory(for sessionID: UUID) {
        guard speakerChangeHistory.sessionID == sessionID else { return }
        speakerChangeHistory = SpeakerChangeHistory(revision: speakerChangeHistory.revision &+ 1)
    }

    /// Runs a store change that relabels speakers' lines, then carries the
    /// relabel over to anything typed while the store worked.
    ///
    /// - Parameter relabelLatest: the change's relabel of a transcript, given
    ///   the session as it stood before the change.
    private func relabelSpeakers(
        successMessage: String,
        failurePrefix: String,
        change: @escaping (UUID, String) async throws -> TranscriptSession,
        relabelLatest: @escaping (String, TranscriptSession) -> String,
        onSuccess: @escaping () -> Void = {},
        onFailure: @escaping (Error) -> Void = { _ in }
    ) {
        guard let session = currentSession, canRenameSpeakers else { return }
        let sessionID = session.id
        isRenamingSpeaker = true
        let currentEdits = editedTranscript
        Task {
            defer { isRenamingSpeaker = false }
            do {
                try await flushTranscriptEdits(sessionIDs: [sessionID])
                var updated = try await change(sessionID, currentEdits)
                if Self.shouldPresentRenamedSession(sessionID, currentSessionID: currentSession?.id) {
                    let latestEdits = editedTranscript
                    if latestEdits != currentEdits {
                        updated = try await store.updateTranscript(
                            id: sessionID,
                            userEdits: relabelLatest(latestEdits, session)
                        )
                    }
                    updated = Self.preservingLatestCoaching(in: updated, latest: currentSession)
                    currentSession = updated
                    visibleSegments = updated.segments
                    editedTranscript = updated.userEdits ?? TranscriptFormatter.format(updated)
                }
                onSuccess()
                cacheEdits(updated.userEdits ?? TranscriptFormatter.format(updated), for: sessionID)
                syncTranscriptCopy(
                    session: updated,
                    editedText: updated.userEdits ?? TranscriptFormatter.format(updated)
                )
                statusMessage = successMessage
            } catch {
                onFailure(error)
                statusMessage = "\(failurePrefix): \(error.localizedDescription)"
                return
            }
            // The change is saved and shown; a library that fails to reload
            // does not undo that.
            do {
                try await refreshLibrary()
            } catch {
                libraryError = "The library could not be refreshed: \(error.localizedDescription)"
            }
        }
    }

    func setDiarizationEnabled(_ enabled: Bool) {
        guard let session = currentSession,
              canToggleDiarization,
              session.diarizationEnabled != enabled else { return }
        let sessionID = session.id
        isUpdatingDiarization = true
        let currentEdits = editedTranscript
        Task {
            defer { isUpdatingDiarization = false }
            do {
                try await flushTranscriptEdits(sessionIDs: [sessionID])
                var updated = try await store.setDiarizationEnabled(
                    enabled,
                    for: sessionID,
                    currentUserEdits: currentEdits
                )
                if currentSession?.id == sessionID {
                    updated = Self.preservingLatestCoaching(in: updated, latest: currentSession)
                    currentSession = updated
                    visibleSegments = updated.segments
                    editedTranscript = updated.userEdits ?? TranscriptFormatter.format(updated)
                }
                cacheEdits(updated.userEdits ?? TranscriptFormatter.format(updated), for: sessionID)
                syncTranscriptCopy(
                    session: updated,
                    editedText: updated.userEdits ?? TranscriptFormatter.format(updated)
                )
                try await refreshLibrary()
                statusMessage = enabled ? "Speaker labels enabled" : "Speaker labels hidden"
            } catch {
                statusMessage = "Speaker label update failed: \(error.localizedDescription)"
            }
        }
    }

    @discardableResult
    func delete(sessionIDs: Set<UUID>, recoveryIDs: Set<UUID>) -> Bool {
        var operations = recoveryOperations
        let protectedIDs = Set(finalizingSessions.map(\.id))
            .union(activeRecovery.map { Set([$0.session.id]) } ?? [])
        guard protectedIDs.isDisjoint(with: sessionIDs.union(recoveryIDs)) else { return false }
        guard operations.beginDeletion(recoveryIDs) else {
            statusMessage = "Wait for recovery to finish before deleting its temporary audio"
            return false
        }
        recoveryOperations = operations
        deletingSessionIDs.formUnion(sessionIDs)
        Task {
            defer {
                deletingSessionIDs.subtract(sessionIDs)
                var operations = recoveryOperations
                operations.endDeletion(recoveryIDs)
                recoveryOperations = operations
            }
            do {
                for id in sessionIDs.union(recoveryIDs) {
                    retainedCoachingCoordinators[id]?.disable()
                    releaseRetainedCoaching(for: id)
                }
                // Wait for in-flight writes, but deletion does not require
                // successfully saving text the user has chosen to delete.
                let pending = sessionIDs.compactMap { editSaveTasks[$0] }
                pending.forEach { $0.cancel() }
                for task in pending { await task.value }
                try await store.delete(sessionIDs: sessionIDs, recoveryIDs: recoveryIDs)
                for id in sessionIDs {
                    editDrafts[id] = nil
                    editOverrides[id] = nil
                    editSaveErrors[id] = nil
                    editSaveTasks[id] = nil
                }
                clearPendingTranscriptSyncSessionIDs(sessionIDs)
                for id in sessionIDs.union(recoveryIDs) {
                    backgroundFinalizationErrors[id] = nil
                    finalizationWarnings[id] = nil
                }
                if let currentID = currentSession?.id, sessionIDs.contains(currentID) {
                    coachingCoordinator?.disable()
                    coachingCoordinator = nil
                    coachingObservation = nil
                    currentSession = nil
                    visibleSegments = []
                    editedTranscript = ""
                    state = .idle
                }
                try await refreshLibrary()
                statusMessage = deletionStatus(sessionCount: sessionIDs.count, recoveryCount: recoveryIDs.count)
            } catch {
                // Bulk deletion can succeed for some IDs before another fails.
                // Only discard drafts whose files are confirmed absent.
                for id in sessionIDs {
                    do {
                        if try await store.session(id: id) == nil {
                            editDrafts[id] = nil
                            editOverrides[id] = nil
                            editSaveErrors[id] = nil
                            editSaveTasks[id] = nil
                        }
                    } catch { /* Keep the draft when storage cannot be read. */ }
                }
                try? await refreshLibrary()
                libraryError = "Some selected items could not be deleted: \(error.localizedDescription)"
            }
        }
        return true
    }

    func isRecovering(_ record: RecoveryRecord) -> Bool {
        recoveringSessionID == record.session.id
    }

    func isDeleting(_ record: RecoveryRecord) -> Bool {
        recoveryOperations.deletingRecoveryIDs.contains(record.session.id)
    }

    func canRecover(_ record: RecoveryRecord) -> Bool {
        activeRecovery == nil
            && !finalizingSessions.contains { $0.id == record.session.id }
            && state.allowsHistorySelection
            && recoveringSessionID == nil
            && !isClearingCoaching
            && !isDeleting(record)
    }

    func recover(_ record: RecoveryRecord) {
        guard canRecover(record) else { return }
        var operations = recoveryOperations
        guard operations.beginRecovery(record.session.id) else { return }
        guard let modelFolder else {
            state = .modelUnavailable("Download the local model before recovering this session.")
            return
        }
        leaveCurrentCoachingSession()
        recoveryOperations = operations
        backgroundFinalizationErrors[record.session.id] = nil
        finalizationWarnings[record.session.id] = nil
        recordingResourceGeneration &+= 1
        state = .finalizing
        statusMessage = "Recovering interrupted transcript…"
        captureDiagnosticEvents = []
        Task {
            defer {
                var operations = recoveryOperations
                operations.endRecovery(record.session.id)
                recoveryOperations = operations
            }
            do {
                if let existing = try await store.session(id: record.session.id) {
                    try await store.save(existing)
                    let transcriptSyncWarning = syncTranscriptCopy(
                        session: existing,
                        editedText: existing.userEdits ?? TranscriptFormatter.format(existing)
                    )
                    let retention = CaptureTopologyAdvisor.retention(
                        diarizedSources: existing.captureTopology.diarizedSources,
                        hasTranscriptionWarning: false,
                        hasDiarizationFailure: false,
                        retainDebugAudio: retainAllCapturedAudio,
                        microphoneCaptureComplete: record.isMicrophoneCaptureComplete,
                        hasMismatch: false
                    )
                    try await store.completeRecovery(
                        for: record.session.id,
                        retainingSystemAudio: retention.retainSystemAudio,
                        preserveMicrophoneAudio: retention.preserveMicrophoneAudio
                    )
                    try await refreshLibrary()
                    state = .ready
                    selectHistory(existing)
                    statusMessage = transcriptSyncWarning ?? "Recovered session was already saved"
                    return
                }
                guard RecoveryAudioInspector.hasReadableAudio(record) else {
                    throw RecoveryOperationError.noReadableAudio
                }
                // A recording that failed while its model loaded can leave that load
                // running on these engines.
                _ = try? await recordingResources.preparation?.value
                try await transcriber.load(modelFolder: modelFolder)
                await transcriber.reset()
                await transcriber.setDiagnosticsEnabled(diagnosticsEnabled)
                let diarizationPreparationWarning = await prepareDiarizersForSession()
                let microphoneURL = URL(fileURLWithPath: record.microphoneAudioPath)
                let systemURL = URL(fileURLWithPath: record.systemAudioPath)
                let transcribedSegments = try await transcriber.recover(
                    microphoneURL: microphoneURL,
                    systemURL: systemURL
                )
                let analysis = await analyzeSpeakers(
                    transcribedSegments,
                    session: record.session,
                    microphone: microphoneURL,
                    system: systemURL
                )
                let diarization = analysis.finalization
                let segments = analysis.segments
                var session = record.session
                session.endedAt = record.updatedAt
                session.status = .ready
                session.segments = segments
                session.diarizationEngine = analysis.engine
                session.speakerEcho = analysis.echo
                populateDefaultSpeakerNames(in: &session)
                session.userEdits = TranscriptFormatter.format(session)
                session.title = generatedTitle(for: session)
                session = Self.preservingLatestCoaching(in: session, latest: currentSession)
                try await store.save(session)
                let transcriptSyncWarning = syncTranscriptCopy(
                    session: session,
                    editedText: session.userEdits ?? TranscriptFormatter.format(session)
                )
                let diagnosticsWarning = await persistDiagnosticsIfEnabled(for: session.id)
                let diarizationDiagnosticsWarning = await persistDiarizationDiagnosticsIfEnabled(
                    diarization,
                    for: session.id
                )
                let captureDiagnosticsWarning = await persistCaptureDiagnosticsIfEnabled(for: session.id)
                let microphoneIncompleteWarning = !record.isMicrophoneCaptureComplete
                    ? "Microphone capture was incomplete."
                    : nil
                let mismatchWarning = await Self.topologyMismatchWarning(
                    topology: session.captureTopology,
                    microphoneURL: microphoneURL,
                    systemURL: systemURL
                )
                let retention = CaptureTopologyAdvisor.retention(
                    diarizedSources: session.captureTopology.diarizedSources,
                    hasTranscriptionWarning: false,
                    hasDiarizationFailure: analysis.hasFailure(diarizationReady: diarizationModelsReadyForSession),
                    retainDebugAudio: retainAllCapturedAudio,
                    microphoneCaptureComplete: record.isMicrophoneCaptureComplete,
                    hasMismatch: mismatchWarning != nil
                )
                try await store.completeRecovery(
                    for: session.id,
                    retainingSystemAudio: retention.retainSystemAudio,
                    preserveMicrophoneAudio: retention.preserveMicrophoneAudio
                )
                currentSession = session
                visibleSegments = segments
                editedTranscript = session.userEdits ?? ""
                try await refreshLibrary()
                state = .ready
                statusMessage = [
                    diarizationPreparationWarning,
                    diarization.warning,
                    diagnosticsWarning,
                    captureDiagnosticsWarning,
                    microphoneIncompleteWarning,
                    mismatchWarning,
                    diarizationDiagnosticsWarning,
                    transcriptSyncWarning,
                ]
                    .compactMap { $0 }
                    .joined(separator: " ")
                finalizationWarnings[session.id] = statusMessage.isEmpty ? nil : statusMessage
                if statusMessage.isEmpty { statusMessage = "Recovered transcript ready for review" }
            } catch {
                var failedRecord = record
                failedRecord.markRecoveryFailed(error.localizedDescription)
                var secondaryFailure: String?
                do {
                    try await store.writeRecovery(failedRecord)
                    try await refreshLibrary()
                } catch {
                    secondaryFailure = error.localizedDescription
                }
                state = .failed(error.localizedDescription)
                if let secondaryFailure {
                    statusMessage = "Recovery failed, and its metadata could not be updated: \(secondaryFailure)"
                } else {
                    statusMessage = "Recovery failed; temporary audio was retained"
                }
            }
        }
    }

    private func ingest(_ chunk: AudioChunk, for sessionID: UUID) async {
        guard captureSessionID == sessionID else { return }
        let transcriber = transcriber
        let metrics = AudioSignalMetrics(samples: chunk.samples)
        meterTargets[chunk.source] = metrics.meterLevel
        meterUpdatedAt[chunk.source] = Date.timeIntervalSinceReferenceDate
        // Buffered before the recovery write below can suspend, so chunks stay in
        // capture order for startLiveTranscription.
        let isBuffered = bufferedLiveChunks != nil
        if isBuffered { bufferedLiveChunks?.append(chunk) }
        if AudioActivityDetector.hasAudibleSignal(chunk.samples), activeRecovery?.audioActivityState != .meaningful {
            activeRecovery?.audioActivityState = .meaningful
            activeRecovery?.updatedAt = Date()
            if let activeRecovery {
                do {
                    try await store.writeRecovery(activeRecovery)
                } catch {
                    statusMessage = "Could not update recovery metadata: \(error.localizedDescription)"
                }
            }
        }
        guard !isBuffered else { return }
        await transcribeLive(chunk, on: transcriber, for: sessionID)
    }

    private func transcribeLive(
        _ chunk: AudioChunk,
        on transcriber: LocalTranscriptionService,
        for sessionID: UUID
    ) async {
        do {
            if let segments = try await ingestLiveChunk(transcriber, chunk),
               captureSessionID == sessionID, state == .recording {
                visibleSegments = Self.presentingLiveTranscript(segments)
                coachingCoordinator?.ingest(
                    visibleSegments,
                    speakerNames: currentSession?.speakerNames ?? [:]
                )
            }
        } catch {
            guard captureSessionID == sessionID else { return }
            statusMessage = "Live transcription delayed: \(error.localizedDescription)"
        }
    }

    private func applyCoachingRecord(_ record: CoachingRecord?, for expectedSessionID: UUID? = nil) {
        guard let sessionID = expectedSessionID ?? currentSession?.id else { return }
        guard var session = currentSession?.id == sessionID
            ? currentSession : retainedCoachingSessions[sessionID] else { return }
        coachingMutationRevision &+= 1
        session.coaching = record
        if currentSession?.id == session.id { currentSession = session }
        if retainedCoachingCoordinators[session.id] != nil { retainedCoachingSessions[session.id] = session }
        if let index = finalizingSessions.firstIndex(where: { $0.id == session.id }) {
            finalizingSessions[index].coaching = record
        }
        if var recovery = activeRecovery, recovery.session.id == session.id {
            recovery.session.coaching = record
            activeRecovery = recovery
        }
        if let index = recoveries.firstIndex(where: { $0.session.id == session.id }) {
            recoveries[index].session.coaching = record
        }
        let previousPersistence = coachingPersistenceTask
        let persistenceRevision = (coachingPersistenceRevisions[sessionID] ?? 0) &+ 1
        coachingPersistenceRevisions[sessionID] = persistenceRevision
        coachingPersistenceErrors[sessionID] = nil
        let shouldRefreshLibrary = session.status == .ready
        coachingPersistenceTask = Task { [weak self] in
            await previousPersistence?.value
            guard let self else { return }
            do {
                let updated = try await store.updateCoachingEverywhere(id: sessionID, coaching: record)
                guard updated else { throw SessionStoreError.sessionNotFound(sessionID) }
            } catch {
                guard coachingPersistenceRevisions[sessionID] == persistenceRevision else { return }
                let message = "Coaching data could not be saved: \(error.localizedDescription)"
                coachingPersistenceErrors[sessionID] = message
                if currentSession?.id == sessionID {
                    statusMessage = message
                } else {
                    backgroundFinalizationErrors[sessionID] = "\(title(for: session)): \(message)"
                }
                return
            }
            if coachingPersistenceRevisions[sessionID] == persistenceRevision {
                coachingPersistenceErrors[sessionID] = nil
            }
            guard shouldRefreshLibrary else { return }
            do {
                try await refreshLibrary()
            } catch {
                let message = "Coaching was saved, but the session list could not refresh: \(error.localizedDescription)"
                if currentSession?.id == sessionID { statusMessage = message }
                else { backgroundFinalizationErrors[sessionID] = "\(title(for: session)): \(message)" }
            }
        }
    }

    private func latestSession(for sessionID: UUID) -> TranscriptSession? {
        if currentSession?.id == sessionID { return currentSession }
        return retainedCoachingSessions[sessionID] ?? finalizingSessions.first { $0.id == sessionID }
    }

    private func reconcileFinalizedCoaching(in session: inout TranscriptSession) async throws {
        while true {
            await coachingPersistenceTask?.value
            let revision = coachingMutationRevision
            let latestRecord = latestSession(for: session.id)?.coaching
            if session.coaching == latestRecord, revision == coachingMutationRevision { return }
            session.coaching = latestRecord
            if let latestRecord {
                _ = try await store.updateCoaching(id: session.id, coaching: latestRecord)
            } else {
                _ = try await store.clearCoaching(id: session.id)
            }
            if revision == coachingMutationRevision { return }
        }
    }

    private func populateDefaultSpeakerNames(in session: inout TranscriptSession) {
        for speakerID in session.segments.compactMap({ $0.speakerAssignment?.speakerID }) {
            if session.speakerNames[speakerID] == nil {
                session.speakerNames[speakerID] = TranscriptFormatter.defaultSpeakerName(for: speakerID)
            }
        }
    }

    /// Scans both recovery tracks off the main actor and reports when the
    /// selected topology disagrees with which track actually carried sound.
    nonisolated static func topologyMismatchWarning(
        topology: CaptureTopology,
        microphoneURL: URL?,
        systemURL: URL?
    ) async -> String? {
        guard topology != .automatic, let microphoneURL, let systemURL else { return nil }
        let profiles = await Task.detached(priority: .utility) {
            (
                microphone: RecoveryAudioInspector.audibleProfile(atPath: microphoneURL.path),
                system: RecoveryAudioInspector.audibleProfile(atPath: systemURL.path)
            )
        }.value
        // The longest track that could actually be measured stands in for the
        // capture length: an unreadable track reports infinity and must drop out
        // rather than disable the early-stop rule, and a truncated system file
        // must not shrink the window it is compared against.
        let measuredDurations = [profiles.microphone.duration, profiles.system.duration].filter(\.isFinite)
        return CaptureTopologyAdvisor.mismatchWarning(
            topology: topology,
            microphoneAudibleSeconds: profiles.microphone.audibleSeconds,
            systemAudibleSeconds: profiles.system.audibleSeconds,
            systemLastAudibleOffset: profiles.system.lastAudibleOffset,
            captureDurationSeconds: measuredDurations.max() ?? .infinity
        )
    }

    /// Removes speaker echo from the microphone transcript, diarizes each track the
    /// session's topology covers, and labels the segments. Tracks run one after the
    /// other through the same services, so peak memory is that of one track.
    private func analyzeSpeakers(
        _ transcribed: [TranscriptSegment],
        session: TranscriptSession,
        microphone: URL?,
        system: URL?,
        engine: DiarizationEngine? = nil,
        vbxDiarizer: LocalDiarizationService? = nil,
        sortformerDiarizer: LocalDiarizationService? = nil
    ) async -> SpeakerAnalysis {
        let topology = session.captureTopology
        let echo = RemoteEchoFilter.filter(transcribed, microphoneStartDelay: session.microphoneStartDelay)
            .including(session.speakerEcho)
        if let offset = echo.trackOffset {
            print(String(
                format: "ECHO_FILTER_METRICS removed_words=%d intervals=%d offset=%.2fs",
                echo.removedWordCount,
                echo.echoIntervals.count,
                offset
            ))
        }
        let vbx = vbxDiarizer ?? self.vbxDiarizer
        let sortformer = sortformerDiarizer ?? self.sortformerDiarizer
        var outcomes: [(source: AudioSource, outcome: DiarizationOutcome)] = []
        for source in Self.diarizationSources(for: topology, segments: echo.segments) {
            if !outcomes.isEmpty {
                // Sortformer keeps streaming state between files.
                await vbx.reset()
                await sortformer.reset()
            }
            let outcome = await finalizeDiarization(
                audioURL: Self.audioURL(for: source, microphone: microphone, system: system),
                options: Self.diarizationOptions(for: session, source: source),
                diarizedSource: source,
                engine: engine,
                vbxDiarizer: vbx,
                sortformerDiarizer: sortformer
            )
            outcomes.append((source, outcome))
        }
        let tracks = Dictionary(uniqueKeysWithValues: outcomes.map { source, outcome in
            (source, TrackDiarization(
                ranges: outcome.finalization.ranges,
                isAuthoritative: outcome.finalization.isAuthoritative
            ))
        })
        let attribution = SessionSpeakerAttribution.attribute(
            echo.segments,
            tracks: tracks,
            topology: topology,
            echo: echo
        )
        return SpeakerAnalysis(
            segments: attribution.segments,
            finalization: Self.combinedFinalization(outcomes, ranges: attribution.ranges, topology: topology),
            engine: Self.sessionEngine(outcomes),
            trackOutcomes: Dictionary(uniqueKeysWithValues: outcomes.map { ($0.source, $0.outcome) }),
            echo: echo.record
        )
    }

    /// Diarizes one track with the engine prepared for that session. Sortformer
    /// honors an in-person speaker count as an upper bound; VBx as an exact count.
    /// When Sortformer fails or finds no speech, VBx runs instead and the track
    /// records `.fluidAudioVBx`.
    private func finalizeDiarization(
        audioURL: URL?,
        options: DiarizationOptions,
        diarizedSource: AudioSource,
        engine: DiarizationEngine? = nil,
        vbxDiarizer: LocalDiarizationService? = nil,
        sortformerDiarizer: LocalDiarizationService? = nil
    ) async -> DiarizationOutcome {
        guard let audioURL else {
            let track = diarizedSource == .me ? "microphone" : "system-audio"
            return DiarizationOutcome(
                finalization: DiarizationFinalization(
                    ranges: [],
                    isAuthoritative: false,
                    warning: "Whole-call speaker analysis could not find the \(track) file."
                ),
                engine: .fluidAudioVBx,
                sortformerFellBack: false
            )
        }
        let vbxDiarizer = vbxDiarizer ?? self.vbxDiarizer
        let sortformerDiarizer = sortformerDiarizer ?? self.sortformerDiarizer
        guard (engine ?? sessionDiarizationEngine) == .sortformerHybrid else {
            return DiarizationOutcome(
                finalization: await vbxDiarizer.finalizeWithFallback(audioURL: audioURL, options: options),
                engine: .fluidAudioVBx,
                sortformerFellBack: false
            )
        }
        let sortformer = await sortformerDiarizer.finalizeWithFallback(audioURL: audioURL, options: options)
        if Self.sortformerResultIsUsable(
            isAuthoritative: sortformer.isAuthoritative,
            hasRanges: !sortformer.ranges.isEmpty
        ) {
            return DiarizationOutcome(finalization: sortformer, engine: .sortformerHybrid, sortformerFellBack: false)
        }
        let fallback = await vbxDiarizer.finalizeWithFallback(audioURL: audioURL, options: options)
        let reason = sortformer.isAuthoritative
            ? "Sortformer speaker analysis found no speech; standard VBx analysis was used."
            : "Sortformer speaker analysis failed; standard VBx analysis was used."
        let warning = [reason, sortformer.warning, fallback.warning]
            .compactMap { $0 }
            .joined(separator: " ")
        return DiarizationOutcome(
            finalization: DiarizationFinalization(
                ranges: fallback.ranges,
                isAuthoritative: fallback.isAuthoritative,
                warning: warning,
                timings: fallback.timings
            ),
            engine: .fluidAudioVBx,
            sortformerFellBack: !sortformer.isAuthoritative
        )
    }

    private func startTimer() {
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                self.elapsed += 1
                await self.checkpointRecovery()
            }
        }
        meterTimer?.invalidate()
        meterTimer = Timer.scheduledTimer(withTimeInterval: 0.05, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.refreshMeters() }
        }
    }

    private func stopTimer() {
        timer?.invalidate()
        timer = nil
        meterTimer?.invalidate()
        meterTimer = nil
        resetMeters()
    }

    private func refreshMeters() {
        let now = Date.timeIntervalSinceReferenceDate
        for source in AudioSource.allCases {
            let isStale = now - (meterUpdatedAt[source] ?? 0) > 0.2
            let target = isStale ? 0 : (meterTargets[source] ?? 0)
            var smoother = meterSmoothers[source] ?? AudioMeterSmoother()
            let level = smoother.update(target: target)
            if inputLevelMeter.levels[source] != level { inputLevelMeter.levels[source] = level }
            meterSmoothers[source] = smoother
        }
    }

    private func resetMeters() {
        meterTargets = [.me: 0, .others: 0]
        meterUpdatedAt = [.me: 0, .others: 0]
        meterSmoothers = [.me: AudioMeterSmoother(), .others: AudioMeterSmoother()]
        inputLevelMeter.levels = [.me: 0, .others: 0]
    }

    private func persistDiagnosticsIfEnabled(
        for sessionID: UUID,
        transcriber: LocalTranscriptionService? = nil,
        enabled: Bool? = nil
    ) async -> String? {
        guard enabled ?? diagnosticsEnabled else { return nil }
        let diagnostics = await (transcriber ?? self.transcriber).diagnosticsReport()
        do {
            try await store.saveDiagnostics(diagnostics, for: sessionID)
            return nil
        } catch {
            return "Transcript saved, but diagnostics could not be written: \(error.localizedDescription)"
        }
    }

    private func persistCaptureDiagnosticsIfEnabled(
        for sessionID: UUID,
        events: [AudioCaptureDiagnosticEvent]? = nil,
        enabled: Bool? = nil
    ) async -> String? {
        guard enabled ?? diagnosticsEnabled else { return nil }
        let events = events ?? captureDiagnosticEvents
        guard !events.isEmpty else { return nil }
        do {
            try await store.saveCaptureDiagnostics(events, for: sessionID)
            return nil
        } catch {
            return "Transcript saved, but capture diagnostics could not be written: \(error.localizedDescription)"
        }
    }

    private func persistDiarizationDiagnosticsIfEnabled(
        _ finalization: DiarizationFinalization,
        for sessionID: UUID,
        enabled: Bool? = nil
    ) async -> String? {
        guard enabled ?? retainAllCapturedAudio else { return nil }
        let report = DiarizationDiagnosticReport(
            isAuthoritative: finalization.isAuthoritative,
            warning: finalization.warning,
            ranges: finalization.ranges,
            timings: finalization.timings,
            trackTimings: finalization.trackTimings
        )
        do {
            try await store.saveDiarizationDiagnostics(report, for: sessionID)
            return nil
        } catch {
            return "Transcript saved, but diarization diagnostics could not be written: \(error.localizedDescription)"
        }
    }

    private func permissionOrFailure(_ error: Error) -> AppSessionState {
        if let captureError = error as? AudioCaptureError,
           case .systemAudioPermissionDenied = captureError {
            return .permissionRequired(captureError.localizedDescription)
        }
        let message = error.localizedDescription
        if message.localizedCaseInsensitiveContains("permission") || message.localizedCaseInsensitiveContains("declined") {
            return .permissionRequired(message)
        }
        return .failed(message)
    }

    private func checkpointRecovery() async {
        guard state == .recording, var recovery = activeRecovery else { return }
        recovery.updatedAt = Date()
        // Kept in the recovery record so an interrupted session still knows it.
        if recovery.session.microphoneStartDelay == nil {
            recovery.session.microphoneStartDelay = capture.microphoneStartDelay
        }
        activeRecovery = recovery
        do {
            try await store.writeRecovery(recovery)
        } catch {
            statusMessage = "Could not update recovery metadata: \(error.localizedDescription)"
        }
    }

    private func handleCaptureFailure(_ message: String, for sessionID: UUID) async {
        guard captureSessionID == sessionID else { return }
        if state == .preparing {
            if pendingCaptureFailure == nil { pendingCaptureFailure = message }
            return
        }
        guard state == .recording else { return }
        isStoppingCapture = true
        state = .failed(message)
        statusMessage = "Capture stopped; recovery audio was retained"
        stopTimer()
        do {
            try await capture.stop()
        } catch {
            statusMessage = "Capture failed and could not stop cleanly: \(error.localizedDescription)"
        }
        if let activeRecovery {
            if let captureDiagnosticsWarning = await persistCaptureDiagnosticsIfEnabled(for: activeRecovery.session.id) {
                statusMessage = "\(statusMessage) \(captureDiagnosticsWarning)"
            }
        }
        captureSessionID = nil
        bufferedLiveChunks = nil
        await persistRecoveryFailure(message)
        isStoppingCapture = false
    }

    private func handleCaptureEvent(_ event: AudioCaptureDiagnosticEvent, for sessionID: UUID) async {
        guard captureSessionID == sessionID else { return }
        captureDiagnosticEvents.append(event)
        guard state == .recording else { return }
        switch event.severity {
        case .warning:
            let warning = "Capture warning: \(event.details)"
            statusMessage = warning
            switch event.kind {
            case .engineConfigurationChanged, .microphoneRouteChanged, .callbackStarvation, .timestampDiscontinuity, .restartAttempt:
                guard var recovery = activeRecovery else { return }
                recovery.markMicrophoneCaptureIncomplete(nil)
                activeRecovery = recovery
                do {
                    try await store.writeRecovery(recovery)
                } catch {
                    statusMessage = "Capture warning was detected, but recovery metadata could not be saved."
                }
            case .engineStopped, .identitySnapshot, .restartSucceeded, .restartFailed, .unknown:
                break
            }
        case .error:
            switch event.kind {
            case .restartFailed:
                await handleCaptureFailure(event.details, for: sessionID)
            default:
                statusMessage = "Capture error: \(event.details)"
            }
        case .info:
            // A restart that recovers clears its warning, which otherwise hides whether
            // the model is still loading for the rest of the recording.
            if event.kind == .restartSucceeded, statusMessage.hasPrefix("Capture warning:") {
                statusMessage = isLiveModelReady
                    ? Self.recordingMessage : Self.loadingModelWhileRecordingMessage
            }
        @unknown default:
            break
        }
    }

    private func persistRecoveryFailure(_ message: String) async {
        guard var recovery = activeRecovery else { return }
        recovery.updatedAt = Date()
        recovery.markMicrophoneCaptureIncomplete(message)
        recovery.failureReason = message
        activeRecovery = recovery
        do {
            try await store.writeRecovery(recovery)
            activeRecovery = nil
            try await refreshLibrary()
        } catch {
            activeRecovery = nil
            statusMessage = "Recovery metadata could not be saved: \(error.localizedDescription)"
        }
    }

    func refreshLibrary() async throws {
        let sessions = try await store.loadSessions()
        history = sessions.filter { session in !finalizingSessions.contains { $0.id == session.id } }
            .map { applyingEdits(to: $0) }
        let excludedIDs = Set(finalizingSessions.map(\.id))
            .union(activeRecovery.map { Set([$0.session.id]) } ?? [])
        recoveries = try await store.loadRecoveries(
            excluding: excludedIDs,
            retainingAllCapturedAudioForCompletedSessions: retainAllCapturedAudio
        )
    }

    private func contentType(for format: TranscriptExportFormat) -> UTType {
        switch format {
        case .plainText: .plainText
        case .markdown: UTType(filenameExtension: "md") ?? .plainText
        case .structuredJSON: .json
        case .googleDoc: .plainText
        }
    }

    private func beginAction(_ message: String) {
        actionFeedbackTask?.cancel()
        lastGoogleDocumentURL = nil
        isTranscriptActionInProgress = true
        actionFeedback = .working(message)
        announceForAccessibility(message)
    }

    private func finishAction(success message: String) {
        isTranscriptActionInProgress = false
        showSuccess(message)
    }

    private func showSuccess(_ message: String) {
        actionFeedbackTask?.cancel()
        actionFeedback = .success(message)
        announceForAccessibility(message)
        actionFeedbackTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(4))
            guard !Task.isCancelled else { return }
            self?.actionFeedback = nil
        }
    }

    private func finishAction(failure message: String) {
        actionFeedbackTask?.cancel()
        isTranscriptActionInProgress = false
        actionFeedback = .failure(message)
        announceForAccessibility(message)
    }

    private func announceForAccessibility(_ message: String) {
        NSAccessibility.post(
            element: NSApp as Any,
            notification: .announcementRequested,
            userInfo: [
                .announcement: message,
                .priority: NSAccessibilityPriorityLevel.high.rawValue,
            ]
        )
    }

    private func generatedTitle(for session: TranscriptSession) -> String {
        SessionTitleGenerator.generate(
            for: session,
            dateText: TranscriptFilename.isoMinute(session.startedAt)
        )
    }

    @discardableResult
    private func syncTranscriptCopy(session: TranscriptSession, editedText: String) -> String? {
        guard let transcriptSyncFolderPath else { return nil }
        do {
            let result = try transcriptFolderSync.write(
                session: session,
                editedText: editedText,
                to: URL(fileURLWithPath: transcriptSyncFolderPath, isDirectory: true),
                previousFilename: transcriptSyncFilenames[session.id],
                reservedFilenames: Set(
                    transcriptSyncFilenames.filter { $0.key != session.id }.values
                )
            )
            if transcriptSyncFilenames[session.id] != result.filename {
                transcriptSyncFilenames[session.id] = result.filename
                persistTranscriptSyncFilenames()
            }
            clearPendingTranscriptSyncSessionIDs(Set([session.id]))
            return nil
        } catch {
            let message = "Transcript saved in Ears, but folder sync failed: \(error.localizedDescription)"
            pendingTranscriptSyncSessionIDs.insert(session.id)
            persistPendingTranscriptSyncSessionIDs()
            transcriptSyncError = message
            return message
        }
    }

    private func clearPendingTranscriptSyncSessionIDs(_ sessionIDs: Set<UUID>) {
        guard !pendingTranscriptSyncSessionIDs.isDisjoint(with: sessionIDs) else { return }
        pendingTranscriptSyncSessionIDs.subtract(sessionIDs)
        persistPendingTranscriptSyncSessionIDs()
        transcriptSyncError = pendingTranscriptSyncSessionIDs.isEmpty
            ? nil
            : Self.pendingTranscriptSyncMessage(count: pendingTranscriptSyncSessionIDs.count)
    }

    private func persistPendingTranscriptSyncSessionIDs() {
        let defaults = UserDefaults.standard
        if pendingTranscriptSyncSessionIDs.isEmpty {
            defaults.removeObject(forKey: Self.pendingTranscriptSyncSessionIDsKey)
        } else {
            defaults.set(
                pendingTranscriptSyncSessionIDs.map(\.uuidString).sorted(),
                forKey: Self.pendingTranscriptSyncSessionIDsKey
            )
        }
    }

    private func persistTranscriptSyncFilenames() {
        let defaults = UserDefaults.standard
        if transcriptSyncFilenames.isEmpty {
            defaults.removeObject(forKey: Self.transcriptSyncFilenamesKey)
        } else {
            defaults.set(
                Dictionary(
                    uniqueKeysWithValues: transcriptSyncFilenames.map { ($0.key.uuidString, $0.value) }
                ),
                forKey: Self.transcriptSyncFilenamesKey
            )
        }
    }

    private nonisolated static func decodeTranscriptSyncFilenames(
        _ stored: [String: Any]?
    ) -> [UUID: String] {
        guard let stored else { return [:] }
        return stored.reduce(into: [:]) { result, entry in
            guard let id = UUID(uuidString: entry.key), let name = entry.value as? String else { return }
            result[id] = name
        }
    }

    private nonisolated static func pendingTranscriptSyncMessage(count: Int) -> String {
        "\(count) transcript\(count == 1 ? " is" : "s are") waiting to sync."
    }

    private func deletionStatus(sessionCount: Int, recoveryCount: Int) -> String {
        switch (sessionCount, recoveryCount) {
        case (let sessions, 0): "Deleted \(sessions) transcript\(sessions == 1 ? "" : "s")"
        case (0, let recoveries): "Deleted \(recoveries) interrupted session\(recoveries == 1 ? "" : "s")"
        case let (sessions, recoveries): "Deleted \(sessions) transcript\(sessions == 1 ? "" : "s") and \(recoveries) interrupted session\(recoveries == 1 ? "" : "s")"
        }
    }
}

private enum RecoveryOperationError: LocalizedError {
    case noReadableAudio

    var errorDescription: String? {
        "The temporary recovery audio is missing or unreadable."
    }
}

/// A change to a session's speakers that undo can take back.
enum SpeakerChange: Equatable {
    case rename(speakerID: String, from: String, to: String)
    case merge(SpeakerMerge)

    /// The name Undo and Redo give it in the Edit menu.
    var actionName: String {
        switch self {
        case .rename: "Rename Speaker"
        case .merge: "Merge Speakers"
        }
    }
}

/// See `AppModel.speakerChangeHistory`. `revision` goes up with every change,
/// undo and redo, so the editor can tell a new one from those it has seen.
struct SpeakerChangeHistory: Equatable {
    var sessionID: UUID?
    var undo: [SpeakerChange] = []
    var redo: [SpeakerChange] = []
    /// The change the latest revision applied, and whether it was undone.
    var lastApplied: (change: SpeakerChange, undone: Bool)?
    var revision = 0

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.sessionID == rhs.sessionID && lhs.undo == rhs.undo && lhs.redo == rhs.redo
            && lhs.lastApplied?.change == rhs.lastApplied?.change
            && lhs.lastApplied?.undone == rhs.lastApplied?.undone
            && lhs.revision == rhs.revision
    }
}

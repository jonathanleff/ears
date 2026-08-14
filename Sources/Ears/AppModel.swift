import AppKit
import EarsCore
import Foundation
import UniformTypeIdentifiers

enum TranscriptActionFeedback: Equatable {
    case working(String)
    case success(String)
    case failure(String)
}

@MainActor
final class AppModel: ObservableObject {
    @Published var state: AppSessionState = .idle
    @Published var currentSession: TranscriptSession?
    @Published var visibleSegments: [TranscriptSegment] = []
    @Published var editedTranscript = ""
    @Published var history: [TranscriptSession] = []
    @Published var recoveries: [RecoveryRecord] = []
    @Published var modelProgress: Double?
    @Published var statusMessage = "Local model not installed"
    @Published var elapsed: TimeInterval = 0
    @Published var searchQuery = ""
    @Published private(set) var inputLevels: [AudioSource: Float] = [.me: 0, .others: 0]
    @Published var diagnosticsEnabled = UserDefaults.standard.bool(forKey: "EarsDiagnosticsEnabled") {
        didSet {
            UserDefaults.standard.set(diagnosticsEnabled, forKey: "EarsDiagnosticsEnabled")
            let enabled = diagnosticsEnabled
            Task { await transcriber.setDiagnosticsEnabled(enabled) }
        }
    }
    @Published private(set) var recoveryOperations = RecoveryOperationRegistry()
    @Published private(set) var actionFeedback: TranscriptActionFeedback?
    @Published private(set) var isTranscriptActionInProgress = false
    @Published private(set) var lastGoogleDocumentURL: URL?

    let store = SessionStore()
    let tracker = FrontmostApplicationTracker()
    let googleAccount = GoogleAccountService()
    private let capture = AudioCaptureService()
    private let hotkey = GlobalHotkey()
    private let postProcessor: any TranscriptPostProcessor = NoOpTranscriptPostProcessor()
    private var transcriber: LocalTranscriptionService
    private var modelFolder: URL?
    private var timer: Timer?
    private var meterTimer: Timer?
    private var meterTargets: [AudioSource: Float] = [.me: 0, .others: 0]
    private var meterUpdatedAt: [AudioSource: TimeInterval] = [.me: 0, .others: 0]
    private var meterSmoothers: [AudioSource: AudioMeterSmoother] = [
        .me: AudioMeterSmoother(),
        .others: AudioMeterSmoother(),
    ]
    private var editSaveTask: Task<Void, Never>?
    private var actionFeedbackTask: Task<Void, Never>?
    private var audioURLs: (microphone: URL, system: URL)?
    private var activeRecovery: RecoveryRecord?
    private let transcriptExporter: any TranscriptExporting = DefaultTranscriptExporter()
    private let sessionSearcher: any SessionSearching = LocalSessionSearcher()
    private let googleDocumentExporter: any GoogleDocumentExporting = GoogleDriveDocumentExporter()

    var isRecording: Bool { state == .recording }
    var canStart: Bool { state == .idle || state == .ready || isFailureState }
    var canInsert: Bool { state == .ready && !editedTranscript.isEmpty }
    var canExport: Bool { state == .ready && currentSession != nil && !isTranscriptActionInProgress }
    var canSelectHistory: Bool { state.allowsHistorySelection }
    var recoveringSessionID: UUID? { recoveryOperations.recoveringSessionID }
    var searchResults: [SessionSearchResult] {
        let titledHistory = history.map { session in
            var titledSession = session
            titledSession.title = title(for: session)
            return titledSession
        }
        return sessionSearcher.search(query: searchQuery, sessions: titledHistory)
    }
    var insertionDestinations: [InsertionDestination] { tracker.availableDestinations }
    var suggestedInsertionDestination: InsertionDestination? { tracker.suggestedDestination }

    private var isFailureState: Bool {
        switch state {
        case .permissionRequired, .modelUnavailable, .failed: true
        default: false
        }
    }

    init() {
        let modelRoot = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Ears/Models", isDirectory: true)
        transcriber = LocalTranscriptionService(modelDirectory: modelRoot)
        hotkey.register { [weak self] in self?.toggleRecording() }
        Task { await bootstrap() }
    }

    func bootstrap() async {
        do {
            try await refreshLibrary()
            if let path = UserDefaults.standard.string(forKey: "EarsModelFolder"),
               FileManager.default.fileExists(atPath: path) {
                modelFolder = URL(fileURLWithPath: path)
                statusMessage = "Local model installed"
            } else {
                state = .modelUnavailable("Download and verify the local model to begin.")
            }
        } catch {
            state = .failed(error.localizedDescription)
        }
    }

    func downloadModel() {
        guard modelProgress == nil else { return }
        modelProgress = 0
        statusMessage = "Downloading local model…"
        Task {
            do {
                let root = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
                    .appendingPathComponent("Ears/Models", isDirectory: true)
                let folder = try await LocalTranscriptionService.downloadModel(to: root) { [weak self] progress in
                    Task { @MainActor in self?.modelProgress = progress }
                }
                try await transcriber.load(modelFolder: folder)
                await transcriber.reset()
                modelFolder = folder
                UserDefaults.standard.set(folder.path, forKey: "EarsModelFolder")
                modelProgress = nil
                state = .permissionRequired("Grant Microphone, Screen & System Audio Recording, and Accessibility permissions.")
                statusMessage = "Local model verified"
            } catch {
                modelProgress = nil
                state = .modelUnavailable(error.localizedDescription)
                statusMessage = "Model download failed"
            }
        }
    }

    func requestPermissions() {
        Task {
            _ = await PermissionManager.requestMicrophonePermission()
            _ = PermissionManager.requestAccessibilityPermission()
            PermissionManager.openScreenRecordingSettings()
        }
    }

    func toggleRecording() {
        if isRecording { stopRecording() } else if canStart { startRecording() }
    }

    func startRecording() {
        guard let modelFolder else {
            state = .modelUnavailable("Download the local model before recording.")
            return
        }
        guard PermissionManager.hasMicrophonePermission else {
            state = .permissionRequired("Microphone permission is required. Screen & System Audio Recording permission is also required by macOS.")
            requestPermissions()
            return
        }

        state = .preparing
        statusMessage = "Loading local model…"
        let session = TranscriptSession(status: .recording)
        currentSession = session
        visibleSegments = []
        editedTranscript = ""
        elapsed = 0
        resetMeters()

        Task {
            do {
                try await transcriber.load(modelFolder: modelFolder)
                await transcriber.reset()
                await transcriber.setDiagnosticsEnabled(diagnosticsEnabled)
                let urls = try await store.audioURLs(for: session.id)
                audioURLs = urls
                let recovery = RecoveryRecord(
                    session: session,
                    microphoneAudioPath: urls.microphone.path,
                    systemAudioPath: urls.system.path,
                    audioActivityState: .empty
                )
                activeRecovery = recovery
                try await store.writeRecovery(recovery)
                try await capture.start(microphoneURL: urls.microphone, systemURL: urls.system) { [weak self] chunk in
                    Task { await self?.ingest(chunk) }
                } failureHandler: { [weak self] message in
                    Task { @MainActor in await self?.handleCaptureFailure(message) }
                }
                state = .recording
                statusMessage = "Recording system audio and microphone"
                startTimer()
            } catch {
                let startError = error
                var stopError: Error?
                do {
                    try await capture.stop()
                } catch {
                    stopError = error
                }
                state = permissionOrFailure(startError)
                if let stopError {
                    statusMessage = "\(startError.localizedDescription) Capture cleanup also failed: \(stopError.localizedDescription)"
                } else {
                    statusMessage = startError.localizedDescription
                }
                await persistRecoveryFailure(startError.localizedDescription)
            }
        }
    }

    func stopRecording() {
        guard isRecording else { return }
        state = .finalizing
        statusMessage = "Finalizing transcript…"
        stopTimer()
        Task {
            do {
                try await capture.stop()
                let segments = try await transcriber.finalize()
                let formatted = TranscriptFormatter.format(segments)
                let processed = try await postProcessor.process(formatted)
                guard var session = currentSession else { return }
                session.endedAt = Date()
                session.status = .ready
                session.segments = segments
                session.userEdits = processed
                session.title = generatedTitle(for: session)
                try await store.save(session)
                let diagnosticsWarning = await persistDiagnosticsIfEnabled(for: session.id)
                try await store.removeRecovery(for: session.id)
                activeRecovery = nil
                currentSession = session
                visibleSegments = segments
                editedTranscript = processed
                try await refreshLibrary()
                audioURLs = nil
                state = .ready
                statusMessage = diagnosticsWarning ?? "Review, edit, then insert"
            } catch {
                state = .failed(error.localizedDescription)
                statusMessage = "Finalization failed; recovery audio was retained"
                await persistRecoveryFailure(error.localizedDescription)
            }
        }
    }

    func saveEdits() {
        guard var session = currentSession else { return }
        session.userEdits = editedTranscript
        currentSession = session
        editSaveTask?.cancel()
        let sessionID = session.id
        let edits = editedTranscript
        editSaveTask = Task { [weak self, store] in
            try? await Task.sleep(for: .milliseconds(300))
            guard !Task.isCancelled else { return }
            do {
                _ = try await store.updateTranscript(id: sessionID, userEdits: edits)
            } catch let error as SessionStoreError {
                guard case .sessionNotFound = error else {
                    self?.statusMessage = error.localizedDescription
                    return
                }
            } catch {
                self?.statusMessage = "Transcript edits could not be saved: \(error.localizedDescription)"
            }
        }
    }

    func copyTranscript() {
        lastGoogleDocumentURL = nil
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(editedTranscript, forType: .string)
        showSuccess("Transcript copied")
    }

    func insertTranscript(into destination: InsertionDestination) {
        let text = editedTranscript
        beginAction("Inserting into \(destination.name)…")
        Task {
            do {
                try await TextInsertionService.insert(text, into: destination, using: tracker)
                finishAction(success: "Inserted into \(destination.name)")
            } catch {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(text, forType: .string)
                finishAction(failure: "\(error.localizedDescription) The transcript was copied instead.")
            }
        }
    }

    func exportLocally(format: TranscriptExportFormat) {
        guard state == .ready, format != .googleDoc, let session = currentSession else { return }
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
        guard let session = currentSession, !isTranscriptActionInProgress else { return }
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
        var cleanedSession = session
        let original = session.userEdits ?? TranscriptFormatter.format(session.segments)
        let cleaned = TranscriptSanitizer.clean(original)
        cleanedSession.userEdits = cleaned
        currentSession = cleanedSession
        visibleSegments = cleanedSession.segments
        editedTranscript = cleaned
        state = .ready
        statusMessage = "Viewing saved transcript"
        if cleaned != original {
            Task { try? await store.updateTranscript(id: cleanedSession.id, userEdits: cleaned) }
        }
    }

    func title(for session: TranscriptSession) -> String {
        let cleaned = session.title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return cleaned.isEmpty ? generatedTitle(for: session) : cleaned
    }

    func renameSession(_ session: TranscriptSession, to title: String) {
        Task {
            do {
                let renamed = try await store.renameSession(id: session.id, title: title)
                if currentSession?.id == session.id { currentSession = renamed }
                try await refreshLibrary()
                statusMessage = "Session renamed"
            } catch {
                state = .failed(error.localizedDescription)
                statusMessage = "Rename failed"
            }
        }
    }

    @discardableResult
    func delete(sessionIDs: Set<UUID>, recoveryIDs: Set<UUID>) -> Bool {
        var operations = recoveryOperations
        guard operations.beginDeletion(recoveryIDs) else {
            statusMessage = "Wait for recovery to finish before deleting its temporary audio"
            return false
        }
        recoveryOperations = operations
        Task {
            defer {
                var operations = recoveryOperations
                operations.endDeletion(recoveryIDs)
                recoveryOperations = operations
            }
            do {
                try await store.delete(sessionIDs: sessionIDs, recoveryIDs: recoveryIDs)
                if let currentID = currentSession?.id, sessionIDs.contains(currentID) {
                    currentSession = nil
                    visibleSegments = []
                    editedTranscript = ""
                    state = .idle
                }
                try await refreshLibrary()
                statusMessage = deletionStatus(sessionCount: sessionIDs.count, recoveryCount: recoveryIDs.count)
            } catch {
                try? await refreshLibrary()
                state = .failed(error.localizedDescription)
                statusMessage = "Some selected items could not be deleted"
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
            && state.allowsHistorySelection
            && recoveringSessionID == nil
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
        recoveryOperations = operations
        state = .finalizing
        statusMessage = "Recovering interrupted transcript…"
        Task {
            defer {
                var operations = recoveryOperations
                operations.endRecovery(record.session.id)
                recoveryOperations = operations
            }
            do {
                if let existing = try await store.session(id: record.session.id) {
                    try await store.save(existing)
                    try await store.removeRecovery(for: record.session.id)
                    try await refreshLibrary()
                    state = .ready
                    selectHistory(existing)
                    statusMessage = "Recovered session was already saved"
                    return
                }
                guard RecoveryAudioInspector.hasReadableAudio(record) else {
                    throw RecoveryOperationError.noReadableAudio
                }
                try await transcriber.load(modelFolder: modelFolder)
                await transcriber.reset()
                await transcriber.setDiagnosticsEnabled(diagnosticsEnabled)
                let segments = try await transcriber.recover(
                    microphoneURL: URL(fileURLWithPath: record.microphoneAudioPath),
                    systemURL: URL(fileURLWithPath: record.systemAudioPath)
                )
                var session = record.session
                session.endedAt = record.updatedAt
                session.status = .ready
                session.segments = segments
                session.userEdits = TranscriptFormatter.format(segments)
                session.title = generatedTitle(for: session)
                try await store.save(session)
                let diagnosticsWarning = await persistDiagnosticsIfEnabled(for: session.id)
                try await store.removeRecovery(for: session.id)
                currentSession = session
                visibleSegments = segments
                editedTranscript = session.userEdits ?? ""
                try await refreshLibrary()
                state = .ready
                statusMessage = diagnosticsWarning ?? "Recovered transcript ready for review"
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

    private func ingest(_ chunk: AudioChunk) async {
        do {
            let metrics = AudioSignalMetrics(samples: chunk.samples)
            meterTargets[chunk.source] = metrics.meterLevel
            meterUpdatedAt[chunk.source] = Date.timeIntervalSinceReferenceDate
            if AudioActivityDetector.hasAudibleSignal(chunk.samples), activeRecovery?.audioActivityState != .meaningful {
                activeRecovery?.audioActivityState = .meaningful
                activeRecovery?.updatedAt = Date()
                if let activeRecovery { try await store.writeRecovery(activeRecovery) }
            }
            if let segments = try await transcriber.ingest(chunk) {
                if state == .recording { visibleSegments = segments }
            }
        } catch {
            statusMessage = "Live transcription delayed: \(error.localizedDescription)"
        }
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
            inputLevels[source] = smoother.update(target: target)
            meterSmoothers[source] = smoother
        }
    }

    private func resetMeters() {
        meterTargets = [.me: 0, .others: 0]
        meterUpdatedAt = [.me: 0, .others: 0]
        meterSmoothers = [.me: AudioMeterSmoother(), .others: AudioMeterSmoother()]
        inputLevels = [.me: 0, .others: 0]
    }

    private func persistDiagnosticsIfEnabled(for sessionID: UUID) async -> String? {
        guard diagnosticsEnabled else { return nil }
        let diagnostics = await transcriber.diagnosticsReport()
        do {
            try await store.saveDiagnostics(diagnostics, for: sessionID)
            return nil
        } catch {
            return "Transcript saved, but diagnostics could not be written: \(error.localizedDescription)"
        }
    }

    private func permissionOrFailure(_ error: Error) -> AppSessionState {
        let message = error.localizedDescription
        if message.localizedCaseInsensitiveContains("permission") || message.localizedCaseInsensitiveContains("declined") {
            return .permissionRequired(message)
        }
        return .failed(message)
    }

    private func checkpointRecovery() async {
        guard state == .recording, var recovery = activeRecovery else { return }
        recovery.updatedAt = Date()
        activeRecovery = recovery
        do {
            try await store.writeRecovery(recovery)
        } catch {
            statusMessage = "Could not update recovery metadata: \(error.localizedDescription)"
        }
    }

    private func handleCaptureFailure(_ message: String) async {
        state = .failed(message)
        statusMessage = "Capture stopped; recovery audio was retained"
        stopTimer()
        do {
            try await capture.stop()
        } catch {
            statusMessage = "Capture failed and could not stop cleanly: \(error.localizedDescription)"
        }
        await persistRecoveryFailure(message)
    }

    private func persistRecoveryFailure(_ message: String) async {
        guard var recovery = activeRecovery else { return }
        recovery.updatedAt = Date()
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

    private func refreshLibrary() async throws {
        history = try await store.loadSessions()
        let excludedIDs = activeRecovery.map { Set([$0.session.id]) } ?? []
        recoveries = try await store.loadRecoveries(excluding: excludedIDs)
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
            dateText: session.startedAt.formatted(date: .abbreviated, time: .shortened)
        )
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

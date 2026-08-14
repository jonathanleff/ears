import AppKit
import EarsCore
import Foundation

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

    let store = SessionStore()
    let tracker = FrontmostApplicationTracker()
    private let capture = AudioCaptureService()
    private let hotkey = GlobalHotkey()
    private let postProcessor: any TranscriptPostProcessor = NoOpTranscriptPostProcessor()
    private var transcriber: LocalTranscriptionService
    private var modelFolder: URL?
    private var timer: Timer?
    private var editSaveTask: Task<Void, Never>?
    private var audioURLs: (microphone: URL, system: URL)?

    var targetApplicationName: String { tracker.target?.localizedName ?? "Previous App" }
    var isRecording: Bool { state == .recording }
    var canStart: Bool { state == .idle || state == .ready || isFailureState }
    var canInsert: Bool { state == .ready && !editedTranscript.isEmpty }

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
            history = try await store.loadSessions()
            recoveries = try await store.loadRecoveries()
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

        Task {
            do {
                try await transcriber.load(modelFolder: modelFolder)
                await transcriber.reset()
                let urls = try await store.audioURLs(for: session.id)
                audioURLs = urls
                try await store.writeRecovery(RecoveryRecord(
                    session: session,
                    microphoneAudioPath: urls.microphone.path,
                    systemAudioPath: urls.system.path
                ))
                try await capture.start(microphoneURL: urls.microphone, systemURL: urls.system) { [weak self] chunk in
                    Task { await self?.ingest(chunk) }
                } failureHandler: { [weak self] message in
                    Task { @MainActor in self?.state = .failed(message) }
                }
                state = .recording
                statusMessage = "Recording system audio and microphone"
                startTimer()
            } catch {
                state = permissionOrFailure(error)
                statusMessage = error.localizedDescription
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
                try await store.save(session)
                try await store.removeRecovery(for: session.id)
                currentSession = session
                visibleSegments = segments
                editedTranscript = processed
                history = try await store.loadSessions()
                recoveries = try await store.loadRecoveries()
                audioURLs = nil
                state = .ready
                statusMessage = "Review, edit, then insert"
            } catch {
                state = .failed(error.localizedDescription)
                statusMessage = "Finalization failed; recovery audio was retained"
            }
        }
    }

    func saveEdits() {
        guard var session = currentSession else { return }
        session.userEdits = editedTranscript
        currentSession = session
        editSaveTask?.cancel()
        editSaveTask = Task { [store] in
            try? await Task.sleep(for: .milliseconds(300))
            guard !Task.isCancelled else { return }
            try? await store.save(session)
        }
    }

    func copyTranscript() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(editedTranscript, forType: .string)
        statusMessage = "Transcript copied"
    }

    func insertTranscript() {
        let target = tracker.target
        Task {
            do {
                try await TextInsertionService.insert(editedTranscript, into: target)
                statusMessage = "Inserted into \(target?.localizedName ?? "application")"
            } catch {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(editedTranscript, forType: .string)
                state = .failed("\(error.localizedDescription) The transcript was copied instead.")
            }
        }
    }

    func selectHistory(_ session: TranscriptSession) {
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
            Task { try? await store.save(cleanedSession) }
        }
    }

    func deleteRecovery(_ record: RecoveryRecord) {
        Task {
            try? await store.removeRecovery(for: record.session.id)
            recoveries = (try? await store.loadRecoveries()) ?? []
        }
    }

    func recover(_ record: RecoveryRecord) {
        guard let modelFolder else {
            state = .modelUnavailable("Download the local model before recovering this session.")
            return
        }
        state = .finalizing
        statusMessage = "Recovering interrupted transcript…"
        Task {
            do {
                try await transcriber.load(modelFolder: modelFolder)
                let segments = try await transcriber.recover(
                    microphoneURL: URL(fileURLWithPath: record.microphoneAudioPath),
                    systemURL: URL(fileURLWithPath: record.systemAudioPath)
                )
                var session = record.session
                session.endedAt = record.updatedAt
                session.status = .ready
                session.segments = segments
                session.userEdits = TranscriptFormatter.format(segments)
                try await store.save(session)
                try await store.removeRecovery(for: session.id)
                currentSession = session
                visibleSegments = segments
                editedTranscript = session.userEdits ?? ""
                history = try await store.loadSessions()
                recoveries = try await store.loadRecoveries()
                state = .ready
                statusMessage = "Recovered transcript ready for review"
            } catch {
                state = .failed(error.localizedDescription)
                statusMessage = "Recovery failed; audio was retained"
            }
        }
    }

    private func ingest(_ chunk: AudioChunk) async {
        do {
            if let segments = try await transcriber.ingest(chunk) {
                visibleSegments = segments
            }
        } catch {
            statusMessage = "Live transcription delayed: \(error.localizedDescription)"
        }
    }

    private func startTimer() {
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.elapsed += 1 }
        }
    }

    private func stopTimer() {
        timer?.invalidate()
        timer = nil
    }

    private func permissionOrFailure(_ error: Error) -> AppSessionState {
        let message = error.localizedDescription
        if message.localizedCaseInsensitiveContains("permission") || message.localizedCaseInsensitiveContains("declined") {
            return .permissionRequired(message)
        }
        return .failed(message)
    }
}

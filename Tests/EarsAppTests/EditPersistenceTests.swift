import EarsCore
import Foundation
import Testing
@testable import Ears

@MainActor
private func eventually(_ predicate: () -> Bool) async throws {
    for _ in 0..<300 {
        if predicate() { return }
        try await Task.sleep(for: .milliseconds(10))
    }
    #expect(predicate())
}

@MainActor
@Test func editsSurviveNavigationRapidSwitchingAndRestart() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let store = SessionStore(baseURL: root)
    let a = TranscriptSession(status: .ready, userEdits: "old A")
    let b = TranscriptSession(status: .ready, userEdits: "old B")
    try await store.save(a)
    try await store.save(b)
    let model = AppModel(sessionStore: store, automaticallyBootstrap: false)
    try await model.refreshLibrary()
    model.selectHistory(a)
    model.setTranscriptFromEditor("new A")
    model.selectHistory(b)
    model.setTranscriptFromEditor("new B")
    model.selectHistory(a)
    #expect(model.editedTranscript == "new A")
    try await model.refreshLibrary()
    #expect(model.history.first { $0.id == a.id }?.userEdits == "new A")
    try await model.flushTranscriptEdits()
    model.selectHistory(b)
    model.selectHistory(a) // Even this stale argument must not reload old text.
    #expect(model.editedTranscript == "new A")
    #expect(try await store.session(id: a.id)?.userEdits == "new A")
    #expect(try await store.session(id: b.id)?.userEdits == "new B")
    let restarted = AppModel(sessionStore: store, automaticallyBootstrap: false)
    try await restarted.refreshLibrary()
    restarted.selectHistory(a)
    #expect(restarted.editedTranscript == "new A")
}

private actor DelayedEditWrite {
    private var continuation: CheckedContinuation<Void, Never>?
    private(set) var entered = false
    func write(_ store: SessionStore, id: UUID, text: String) async throws -> TranscriptSession {
        if !entered {
            entered = true
            await withCheckedContinuation { continuation = $0 }
        }
        return try await store.updateTranscript(id: id, userEdits: text)
    }
    func resume() { continuation?.resume(); continuation = nil }
}

@MainActor
@Test func olderSaveCannotOvertakeNewerRevision() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let store = SessionStore(baseURL: root)
    let session = TranscriptSession(status: .ready, userEdits: "original")
    try await store.save(session)
    let delayed = DelayedEditWrite()
    let model = AppModel(sessionStore: store, automaticallyBootstrap: false, persistTranscriptEdits: { id, text in
        try await delayed.write(store, id: id, text: text)
    })
    model.selectHistory(session)
    model.setTranscriptFromEditor("first")
    for _ in 0..<100 {
        if await delayed.entered { break }
        try await Task.sleep(for: .milliseconds(10))
    }
    #expect(await delayed.entered)
    model.setTranscriptFromEditor("second")
    await delayed.resume()
    try await model.flushTranscriptEdits()
    #expect(model.editedTranscript == "second")
    #expect(try await store.session(id: session.id)?.userEdits == "second")
}

@MainActor
@Test func failedSaveRetainsDraftAndPreventsQuitUntilRetry() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let store = SessionStore(baseURL: root)
    let session = TranscriptSession(status: .ready, userEdits: "original")
    try await store.save(session)
    let model = AppModel(sessionStore: store, automaticallyBootstrap: false)
    model.selectHistory(session)
    model.setTranscriptFromEditor("pending")
    let sessionsURL = await store.sessionsURL
    try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: sessionsURL.path)
    #expect(await model.prepareToQuit() == false)
    #expect(model.editSaveErrors[session.id] != nil)
    #expect(model.editedTranscript == "pending")
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: sessionsURL.path)
    #expect(await model.prepareToQuit())
    #expect(try await store.session(id: session.id)?.userEdits == "pending")
}

@MainActor
@Test func deletionWaitsForAutosaveAndDoesNotResurrectSession() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let store = SessionStore(baseURL: root)
    let session = TranscriptSession(status: .ready, userEdits: "original")
    try await store.save(session)
    let model = AppModel(sessionStore: store, automaticallyBootstrap: false)
    model.selectHistory(session)
    model.setTranscriptFromEditor("pending")
    #expect(model.delete(sessionIDs: [session.id], recoveryIDs: []))
    try await eventually { model.currentSession == nil }
    try await model.flushTranscriptEdits()
    #expect(try await store.session(id: session.id) == nil)
}

@MainActor
@Test func programmaticEditorChangesDoNotScheduleSaves() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let store = SessionStore(baseURL: root)
    let session = TranscriptSession(status: .ready, userEdits: "saved")
    try await store.save(session)
    let model = AppModel(sessionStore: store, automaticallyBootstrap: false)
    model.selectHistory(session)
    model.editedTranscript = "programmatic presentation"
    try await model.flushTranscriptEdits()
    #expect(try await store.session(id: session.id)?.userEdits == "saved")
}

@MainActor
@Test func libraryFailuresPreserveActiveRecording() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let store = SessionStore(baseURL: root)
    let active = TranscriptSession(status: .recording)
    let interrupted = TranscriptSession(status: .recording)
    let urls = try await store.audioURLs(for: interrupted.id)
    try Data("audio".utf8).write(to: urls.microphone)
    try await store.writeRecovery(RecoveryRecord(session: interrupted, microphoneAudioPath: urls.microphone.path, systemAudioPath: urls.system.path, audioActivityState: .meaningful))
    let model = AppModel(sessionStore: store, automaticallyBootstrap: false)
    model.currentSession = active
    model.state = .recording
    let recoveryURL = await store.recoveryURL
    try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: recoveryURL.path)
    defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: recoveryURL.path) }
    #expect(model.delete(sessionIDs: [], recoveryIDs: [interrupted.id]))
    try await eventually { model.libraryError != nil }
    #expect(model.isRecording)
    #expect(!model.canStart)
    #expect(model.currentSession?.id == active.id)
    model.dismissLibraryError()
    model.renameSession(interrupted, to: "")
    try await eventually { model.libraryError != nil }
    #expect(model.isRecording)
    #expect(!model.canStart)
    #expect(model.currentSession?.id == active.id)
}

@MainActor
@Test func speakerChangesFlushAndPreservePendingBodyEdits() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let store = SessionStore(baseURL: root)
    let segment = TranscriptSegment(source: .others, startOffset: 0, endOffset: 2, text: "original body", isFinal: true, speakerAssignment: SpeakerAssignment(speakerID: "remote-1", confidence: .high))
    var session = TranscriptSession(status: .ready, segments: [segment])
    session.speakerNames = ["remote-1": "Alex"]
    try await store.save(session)
    let model = AppModel(sessionStore: store, automaticallyBootstrap: false)
    model.selectHistory(session)
    model.setTranscriptFromEditor(model.editedTranscript.replacingOccurrences(of: "original body", with: "corrected body"))
    model.renameSpeaker("remote-1", to: "Sam")
    try await eventually { !model.isRenamingSpeaker }
    #expect(model.editedTranscript.contains("Sam"))
    #expect(model.editedTranscript.contains("corrected body"))
    model.setDiarizationEnabled(false)
    try await eventually { !model.isUpdatingDiarization }
    let hidden = model.editedTranscript
    #expect(hidden.contains("corrected body"))
    model.selectHistory(session)
    #expect(model.editedTranscript == hidden)
    model.setDiarizationEnabled(true)
    try await eventually { !model.isUpdatingDiarization }
    #expect(model.editedTranscript.contains("Sam"))
    #expect(try await store.session(id: session.id)?.userEdits == model.editedTranscript)
}

@MainActor
@Test func pendingSavedSessionEditsSurviveTransitionToRecording() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let store = SessionStore(baseURL: root)
    let session = TranscriptSession(status: .ready, userEdits: "old")
    try await store.save(session)
    let model = AppModel(sessionStore: store, automaticallyBootstrap: false)
    model.selectHistory(session)
    model.setTranscriptFromEditor("corrected")
    let recording = TranscriptSession(status: .recording)
    model.currentSession = recording
    model.editedTranscript = ""
    model.state = .recording
    try await model.flushTranscriptEdits()
    #expect(model.currentSession?.id == recording.id)
    #expect(model.editedTranscript.isEmpty)
    #expect(model.isRecording)
    #expect(try await store.session(id: session.id)?.userEdits == "corrected")
}

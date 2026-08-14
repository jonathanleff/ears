import Foundation
import Testing
@testable import EarsCore

@Test func atomicSessionPersistenceAndEditing() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let store = SessionStore(baseURL: root)
    let segment = TranscriptSegment(source: .me, startOffset: 0, endOffset: 1, text: "Original", isFinal: true)
    let session = TranscriptSession(status: .ready, segments: [segment], userEdits: "Edited")

    try await store.save(session)
    let loaded = try await store.loadSessions()
    #expect(loaded.count == 1)
    #expect(loaded[0].id == session.id)
    #expect(loaded[0].status == session.status)
    #expect(loaded[0].segments == session.segments)
    #expect(loaded[0].userEdits == session.userEdits)
    #expect(abs(loaded[0].startedAt.timeIntervalSince(session.startedAt)) < 0.001)

    let textURL = root.appendingPathComponent("Sessions/\(session.id.uuidString).txt")
    #expect(try String(contentsOf: textURL, encoding: .utf8) == "Edited")
}

@Test func recoveryRetentionCleanup() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let store = SessionStore(baseURL: root)
    let session = TranscriptSession(status: .interrupted)
    let urls = try await store.audioURLs(for: session.id)
    _ = FileManager.default.createFile(atPath: urls.microphone.path, contents: Data())
    _ = FileManager.default.createFile(atPath: urls.system.path, contents: Data())
    try await store.writeRecovery(RecoveryRecord(
        session: session,
        microphoneAudioPath: urls.microphone.path,
        systemAudioPath: urls.system.path,
        updatedAt: Date(timeIntervalSince1970: 0)
    ))

    try await store.purgeExpiredRecoveries(now: Date(timeIntervalSince1970: 90_000), maxAge: 86_400)
    #expect(!FileManager.default.fileExists(atPath: urls.microphone.deletingLastPathComponent().path))
}

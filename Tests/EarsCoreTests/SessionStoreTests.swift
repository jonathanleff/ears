import AVFoundation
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

@Test func coachingMutationUpdatesSavedSessionAndRecoveryManifest() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let store = SessionStore(baseURL: root)
    let coaching = CoachingRecord(
        consentedAt: Date(),
        provider: CoachingProviderIdentity(name: "Claude Code", configuredModel: nil, actualModel: nil)
    )
    let session = TranscriptSession(status: .recording, coaching: coaching)
    try await store.save(session)
    _ = try await store.audioURLs(for: session.id)
    try await store.writeRecovery(RecoveryRecord(
        session: session,
        microphoneAudioPath: "microphone.caf",
        systemAudioPath: "system.caf"
    ))

    #expect(try await store.updateCoachingEverywhere(id: session.id, coaching: nil))

    #expect(try await store.session(id: session.id)?.coaching == nil)
    let manifestURL = root
        .appendingPathComponent("Recovery", isDirectory: true)
        .appendingPathComponent(session.id.uuidString, isDirectory: true)
        .appendingPathComponent("recovery.json")
    let decoder = JSONDecoder()
    decoder.dateDecodingStrategy = .secondsSince1970
    let recovery = try decoder.decode(RecoveryRecord.self, from: Data(contentsOf: manifestURL))
    #expect(recovery.session.coaching == nil)
}

// TS-D1: Successful finalization keeps deleting both recovery channels when debug retention is disabled.
@Test func successfulRecoveryDeletesAllAudioWhenDiarizationDebugRetentionIsDisabled() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let store = SessionStore(baseURL: root)
    let session = TranscriptSession(status: .ready)
    let urls = try await store.audioURLs(for: session.id)
    try Data("microphone".utf8).write(to: urls.microphone)
    try Data("system".utf8).write(to: urls.system)

    try await store.completeRecovery(for: session.id, retainingSystemAudio: false)

    #expect(!FileManager.default.fileExists(atPath: urls.microphone.deletingLastPathComponent().path))
    #expect(!FileManager.default.fileExists(atPath: await store.retainedSystemAudioURL(for: session.id).path))
}

// TS-D2: Debug retention moves only the remote/system channel out of Recovery.
@Test func successfulRecoveryRetainsOnlySystemAudioWhenDiarizationDebugRetentionIsEnabled() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let store = SessionStore(baseURL: root)
    let session = TranscriptSession(status: .ready)
    let urls = try await store.audioURLs(for: session.id)
    try Data("microphone".utf8).write(to: urls.microphone)
    try Data("system".utf8).write(to: urls.system)

    try await store.completeRecovery(for: session.id, retainingSystemAudio: true)

    let retainedURL = await store.retainedSystemAudioURL(for: session.id)
    #expect(try Data(contentsOf: retainedURL) == Data("system".utf8))
    #expect(!FileManager.default.fileExists(atPath: urls.microphone.deletingLastPathComponent().path))
    #expect(!FileManager.default.fileExists(atPath: root.appendingPathComponent("Sessions/\(session.id.uuidString).microphone.caf").path))
}

@Test func incompleteRecoveryRetainsMicrophoneWhenDiarizationDebugRetentionIsDisabled() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let store = SessionStore(baseURL: root)
    let session = TranscriptSession(status: .ready)
    let urls = try await store.audioURLs(for: session.id)
    try Data("microphone".utf8).write(to: urls.microphone)
    try Data("system".utf8).write(to: urls.system)

    try await store.completeRecovery(
        for: session.id,
        retainingSystemAudio: false,
        preserveMicrophoneAudio: true
    )

    #expect(try Data(contentsOf: await store.retainedMicrophoneAudioURL(for: session.id)) == Data("microphone".utf8))
    #expect(!FileManager.default.fileExists(atPath: root.appendingPathComponent("Recovery/\(session.id.uuidString)").path))
}

// TS-D2b: Missing system audio never causes the microphone channel to be retained as a substitute.
@Test func diarizationDebugRetentionNeverSubstitutesMicrophoneAudio() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let store = SessionStore(baseURL: root)
    let session = TranscriptSession(status: .ready)
    let urls = try await store.audioURLs(for: session.id)
    try Data("microphone".utf8).write(to: urls.microphone)

    try await store.completeRecovery(for: session.id, retainingSystemAudio: true)

    #expect(!FileManager.default.fileExists(atPath: await store.retainedSystemAudioURL(for: session.id).path))
    #expect(!FileManager.default.fileExists(atPath: urls.microphone.deletingLastPathComponent().path))
}

@Test func incompleteRecoveryIsPreservedWhenStartupCleansCompletedSessions() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let store = SessionStore(baseURL: root)
    let interrupted = TranscriptSession(status: .interrupted)
    let urls = try await store.audioURLs(for: interrupted.id)
    try Data("microphone".utf8).write(to: urls.microphone)
    try Data("system".utf8).write(to: urls.system)
    try await store.writeRecovery(RecoveryRecord(
        session: interrupted,
        microphoneAudioPath: urls.microphone.path,
        systemAudioPath: urls.system.path,
        audioActivityState: .meaningful,
        microphoneCaptureState: .incomplete
    ))
    var completed = interrupted
    completed.status = .ready
    try await store.save(completed)

    let recoveries = try await store.loadRecoveries(retainingAllCapturedAudioForCompletedSessions: false)

    #expect(recoveries.isEmpty)
    #expect(try Data(contentsOf: await store.retainedMicrophoneAudioURL(for: interrupted.id)) == Data("microphone".utf8))
    #expect(!FileManager.default.fileExists(atPath: urls.microphone.deletingLastPathComponent().path))
}

// TS-D3: Startup cleanup of an already-saved session honors the debug retention setting.
@Test func completedRecoveryCleanupHonorsDiarizationDebugRetention() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let store = SessionStore(baseURL: root)
    let interrupted = TranscriptSession(status: .interrupted)
    let urls = try await store.audioURLs(for: interrupted.id)
    try Data("microphone".utf8).write(to: urls.microphone)
    try Data("system".utf8).write(to: urls.system)
    try await store.writeRecovery(RecoveryRecord(
        session: interrupted,
        microphoneAudioPath: urls.microphone.path,
        systemAudioPath: urls.system.path,
        audioActivityState: .meaningful
    ))
    var completed = interrupted
    completed.status = .ready
    try await store.save(completed)

    let recoveries = try await store.loadRecoveries(retainingAllCapturedAudioForCompletedSessions: true)

    #expect(recoveries.isEmpty)
    #expect(try Data(contentsOf: await store.retainedSystemAudioURL(for: completed.id)) == Data("system".utf8))
    // Both tracks are kept, so a session recorded in the wrong mode stays recoverable.
    #expect(try Data(contentsOf: await store.retainedMicrophoneAudioURL(for: completed.id)) == Data("microphone".utf8))
    #expect(!FileManager.default.fileExists(atPath: urls.microphone.deletingLastPathComponent().path))
}

// TS-D3b: A crash during retention transfer cannot orphan sensitive audio in a hidden staging file.
@Test func completedRecoveryCleanupReconcilesInterruptedDiarizationAudioTransfer() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let store = SessionStore(baseURL: root)
    let interrupted = TranscriptSession(status: .interrupted)
    let urls = try await store.audioURLs(for: interrupted.id)
    try Data("microphone".utf8).write(to: urls.microphone)
    try await store.writeRecovery(RecoveryRecord(
        session: interrupted,
        microphoneAudioPath: urls.microphone.path,
        systemAudioPath: urls.system.path,
        audioActivityState: .meaningful
    ))
    let stagingURL = root.appendingPathComponent(
        "Sessions/.\(interrupted.id.uuidString).diarization-interrupted.caf"
    )
    try Data("system".utf8).write(to: stagingURL)
    var completed = interrupted
    completed.status = .ready
    try await store.save(completed)

    let recoveries = try await store.loadRecoveries(retainingAllCapturedAudioForCompletedSessions: true)

    #expect(recoveries.isEmpty)
    #expect(try Data(contentsOf: await store.retainedSystemAudioURL(for: completed.id)) == Data("system".utf8))
    #expect(!FileManager.default.fileExists(atPath: stagingURL.path))
    #expect(!FileManager.default.fileExists(atPath: urls.microphone.deletingLastPathComponent().path))
}

// TS-D4: Deleting a saved session also removes its retained audio and diarization report.
@Test func sessionDeletionRemovesDiarizationDebugArtifacts() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let store = SessionStore(baseURL: root)
    let session = TranscriptSession(status: .ready)
    try await store.save(session)
    let urls = try await store.audioURLs(for: session.id)
    try Data("system".utf8).write(to: urls.system)
    try await store.completeRecovery(for: session.id, retainingSystemAudio: true)
    let report = DiarizationDiagnosticReport(
        isAuthoritative: true,
        warning: nil,
        ranges: [DiarizationRange(speakerID: "remote-1", startOffset: 0, endOffset: 1, qualityScore: 0.9)]
    )
    try await store.saveDiarizationDiagnostics(report, for: session.id)
    let staleStagingURL = root.appendingPathComponent(
        "Sessions/.\(session.id.uuidString).diarization-stale.caf"
    )
    try Data("stale system".utf8).write(to: staleStagingURL)

    try await store.deleteSessions(ids: [session.id])

    #expect(!FileManager.default.fileExists(atPath: await store.retainedSystemAudioURL(for: session.id).path))
    #expect(!FileManager.default.fileExists(atPath: staleStagingURL.path))
    #expect(try await store.diarizationDiagnostics(for: session.id) == nil)
}

@Test func legacyModelsDecodeWithoutTitlesOrRecoveryMetadata() throws {
    let sessionJSON = #"{"id":"00000000-0000-0000-0000-000000000001","startedAt":0,"status":"ready","segments":[]}"#.data(using: .utf8)!
    let recoveryJSON = #"{"session":{"id":"00000000-0000-0000-0000-000000000001","startedAt":0,"status":"interrupted","segments":[]},"microphoneAudioPath":"/tmp/mic.caf","systemAudioPath":"/tmp/system.caf","updatedAt":100}"#.data(using: .utf8)!
    let decoder = JSONDecoder()
    decoder.dateDecodingStrategy = .secondsSince1970

    let session = try decoder.decode(TranscriptSession.self, from: sessionJSON)
    let recovery = try decoder.decode(RecoveryRecord.self, from: recoveryJSON)

    #expect(session.title == nil)
    #expect(session.diarizationEnabled == false)
    #expect(recovery.audioActivityState == .unknown)
    #expect(recovery.failureReason == nil)
    #expect(recovery.expiresAt == Date(timeIntervalSince1970: 86_500))
}

// TS-B3: A post-call speaker-label toggle persists JSON and text together.
@Test func sessionStoreTogglesDiarizationWithoutDiscardingEdits() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let store = SessionStore(baseURL: root)
    let assignment = SpeakerAssignment(speakerID: "remote-1", confidence: .high)
    let session = TranscriptSession(
        status: .ready,
        segments: [
            TranscriptSegment(
                source: .others,
                startOffset: 2,
                endOffset: 3,
                text: "Original",
                isFinal: true,
                speakerAssignment: assignment
            ),
        ],
        userEdits: "[00:02] Speaker 1: Edited body",
        speakerNames: ["remote-1": "Speaker 1"],
        diarizationEnabled: true
    )
    try await store.save(session)

    let disabled = try await store.setDiarizationEnabled(
        false,
        for: session.id,
        currentUserEdits: session.userEdits
    )

    #expect(disabled.diarizationEnabled == false)
    #expect(disabled.userEdits == "[00:02] Others: Edited body")
    #expect(try await store.session(id: session.id)?.diarizationEnabled == false)
    let textURL = root.appendingPathComponent("Sessions/\(session.id.uuidString).txt")
    #expect(try String(contentsOf: textURL, encoding: .utf8) == "[00:02] Others: Edited body")
}

@Test func generatedSessionTitleUsesDateAndCleanOpeningText() {
    let session = TranscriptSession(
        startedAt: Date(timeIntervalSince1970: 0),
        status: .ready,
        segments: [
            TranscriptSegment(source: .me, startOffset: 2, endOffset: 3, text: "second", isFinal: true),
            TranscriptSegment(source: .others, startOffset: 0, endOffset: 1, text: "<|0.00|> Opening   words", isFinal: true),
        ]
    )

    #expect(SessionTitleGenerator.generate(for: session, dateText: "Jan 1, 1970, 12:00 AM") == "Jan 1, 1970, 12:00 AM — Opening words second")
    #expect(SessionTitleGenerator.generate(for: TranscriptSession(status: .ready), dateText: "Jan 1") == "Jan 1 — Session")

    let longText = String(repeating: "word ", count: 30)
    let longSession = TranscriptSession(status: .ready, segments: [
        TranscriptSegment(source: .me, startOffset: 0, endOffset: 1, text: longText, isFinal: true),
    ])
    let title = SessionTitleGenerator.generate(for: longSession, dateText: "Jan 1")
    #expect(title.hasSuffix("…"))
    #expect(title.dropFirst("Jan 1 — ".count).count <= 60)

    let longWord = String(repeating: "x", count: 80)
    let longWordSession = TranscriptSession(status: .ready, segments: [
        TranscriptSegment(source: .me, startOffset: 0, endOffset: 1, text: longWord, isFinal: true),
    ])
    let longWordTitle = SessionTitleGenerator.generate(for: longWordSession, dateText: "Jan 1")
    #expect(longWordTitle == "Jan 1 — \(String(repeating: "x", count: 59))…")
}

@Test func sessionRenameAndDeletionPersistAcrossBothFiles() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let store = SessionStore(baseURL: root)
    let session = TranscriptSession(status: .ready, userEdits: "Transcript")

    try await store.save(session)
    let renamed = try await store.renameSession(id: session.id, title: "  Weekly sync  ")
    #expect(renamed.title == "Weekly sync")
    #expect(try await store.session(id: session.id)?.title == "Weekly sync")

    try await store.deleteSessions(ids: [session.id])
    try await store.deleteSessions(ids: [session.id])
    #expect(try await store.session(id: session.id) == nil)
    #expect(!FileManager.default.fileExists(atPath: root.appendingPathComponent("Sessions/\(session.id.uuidString).json").path))
    #expect(!FileManager.default.fileExists(atPath: root.appendingPathComponent("Sessions/\(session.id.uuidString).txt").path))
}

// TS-55-8: Renaming a speaker updates every label while preserving transcript body edits.
@Test func speakerRenamePersistsAcrossSessionWithoutDiscardingEdits() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let store = SessionStore(baseURL: root)
    let assignment = SpeakerAssignment(speakerID: "remote-1", confidence: .high)
    let session = TranscriptSession(
        status: .ready,
        segments: [
            TranscriptSegment(source: .others, startOffset: 0, endOffset: 1, text: "Original", isFinal: true, speakerAssignment: assignment),
            TranscriptSegment(source: .others, startOffset: 2, endOffset: 3, text: "Again", isFinal: true, speakerAssignment: assignment),
        ],
        userEdits: "[00:00] Speaker 1: Manually edited\n[00:02] Speaker 1?: Again"
    )
    try await store.save(session)

    let renamed = try await store.renameSpeaker(sessionID: session.id, speakerID: "remote-1", to: "Jos\u{00E9}")

    #expect(renamed.speakerNames["remote-1"] == "Jos\u{00E9}")
    #expect(renamed.userEdits == "[00:00] Jos\u{00E9}: Manually edited\n[00:02] Jos\u{00E9}?: Again")
    #expect(try await store.session(id: session.id)?.speakerNames["remote-1"] == "Jos\u{00E9}")
    let text = try String(contentsOf: root.appendingPathComponent("Sessions/\(session.id.uuidString).txt"), encoding: .utf8)
    #expect(text.contains("Manually edited"))
    #expect(text.contains("Jos\u{00E9}?:"))
}

// TS-55-9: Empty and colliding speaker names are rejected.
@Test func speakerRenameValidatesNames() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let store = SessionStore(baseURL: root)
    let session = TranscriptSession(status: .ready, speakerNames: ["remote-1": "Alice", "remote-2": "Bob"])
    try await store.save(session)

    await #expect(throws: SessionStoreError.emptySpeakerName) {
        try await store.renameSpeaker(sessionID: session.id, speakerID: "remote-1", to: "   ")
    }
    await #expect(throws: SessionStoreError.duplicateSpeakerName) {
        try await store.renameSpeaker(sessionID: session.id, speakerID: "remote-1", to: "bob")
    }
    await #expect(throws: SessionStoreError.reservedSpeakerName) {
        try await store.renameSpeaker(sessionID: session.id, speakerID: "remote-1", to: "mE")
    }
}

// An automatic session's sole microphone speaker is Me and can take the name back after a rename.
@Test func soleMicrophoneSpeakerMayBeNamedMe() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let store = SessionStore(baseURL: root)
    let session = TranscriptSession(
        status: .ready,
        segments: [
            TranscriptSegment(
                source: .me, startOffset: 0, endOffset: 1, text: "Hello", isFinal: true,
                speakerAssignment: SpeakerAssignment(speakerID: "me", confidence: .high)
            ),
        ],
        speakerNames: ["me": "Me", "remote-1": "Dana"],
        captureTopology: .automatic
    )
    try await store.save(session)

    let renamed = try await store.renameSpeaker(sessionID: session.id, speakerID: "me", to: "Jonathan")
    #expect(renamed.userEdits == "[00:00] Jonathan: Hello")
    let restored = try await store.renameSpeaker(sessionID: session.id, speakerID: "me", to: "Me")
    #expect(restored.userEdits == "[00:00] Me: Hello")
    await #expect(throws: SessionStoreError.reservedSpeakerName) {
        try await store.renameSpeaker(sessionID: session.id, speakerID: "remote-1", to: "me")
    }
    #expect(SessionStore.isReservedSpeakerName("Me", for: "remote-1"))
    #expect(!SessionStore.isReservedSpeakerName("Me", for: "me"))
}

// On a shared microphone the user can name their own room speaker Me, once per session.
@Test func roomSpeakerMayBeNamedMeOnce() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let store = SessionStore(baseURL: root)
    let session = TranscriptSession(
        status: .ready,
        segments: [
            TranscriptSegment(
                source: .me, startOffset: 0, endOffset: 1, text: "Mine", isFinal: true,
                speakerAssignment: SpeakerAssignment(speakerID: "room-1", confidence: .high)
            ),
            TranscriptSegment(
                source: .me, startOffset: 2, endOffset: 3, text: "Theirs", isFinal: true,
                speakerAssignment: SpeakerAssignment(speakerID: "room-2", confidence: .high)
            ),
        ],
        speakerNames: ["room-1": "Speaker 1", "room-2": "Speaker 2"],
        captureTopology: .automatic
    )
    try await store.save(session)

    let renamed = try await store.renameSpeaker(sessionID: session.id, speakerID: "room-1", to: "Me")
    #expect(renamed.userEdits == "[00:00] Me: Mine\n[00:02] Speaker 2: Theirs")
    await #expect(throws: SessionStoreError.duplicateSpeakerName) {
        try await store.renameSpeaker(sessionID: session.id, speakerID: "room-2", to: "me")
    }
    // Renaming away from "Me" rewrites only that speaker's lines.
    let moved = try await store.renameSpeaker(sessionID: session.id, speakerID: "room-1", to: "Jonathan")
    #expect(moved.userEdits == "[00:00] Jonathan: Mine\n[00:02] Speaker 2: Theirs")
}

// With speaker labels hidden a rename changes the name only; showing labels renders it.
@Test func renamingWhileLabelsAreHiddenLeavesTheTranscriptAlone() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let store = SessionStore(baseURL: root)
    let session = TranscriptSession(
        status: .ready,
        segments: [
            TranscriptSegment(
                source: .me, startOffset: 0, endOffset: 1, text: "Mine", isFinal: true,
                speakerAssignment: SpeakerAssignment(speakerID: "me", confidence: .high)
            ),
            TranscriptSegment(
                source: .me, startOffset: 2, endOffset: 3, text: "Unknown", isFinal: true,
                speakerAssignment: SpeakerAssignment(speakerID: nil, confidence: .low, isUnknown: true)
            ),
        ],
        speakerNames: ["me": "Me"],
        captureTopology: .automatic
    )
    try await store.save(session)
    let hidden = try await store.setDiarizationEnabled(false, for: session.id)
    #expect(hidden.userEdits == "[00:00] Me: Mine\n[00:02] Me: Unknown")

    let renamed = try await store.renameSpeaker(sessionID: session.id, speakerID: "me", to: "Jon")
    #expect(renamed.userEdits == hidden.userEdits)

    let shown = try await store.setDiarizationEnabled(true, for: session.id)
    #expect(shown.userEdits == "[00:00] Jon: Mine\n[00:02] Unknown Speaker?: Unknown")
}

// TS-55-17: A rename atomically includes edits still pending in the ready-state editor.
@Test func speakerRenameIncludesPendingBodyEdits() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let store = SessionStore(baseURL: root)
    let session = TranscriptSession(
        status: .ready,
        userEdits: "[00:00] Speaker 1: Stored body",
        speakerNames: ["remote-1": "Speaker 1"]
    )
    try await store.save(session)

    let renamed = try await store.renameSpeaker(
        sessionID: session.id,
        speakerID: "remote-1",
        to: "Ada",
        currentUserEdits: "[00:00] Speaker 1: Unsaved body edit"
    )

    #expect(renamed.userEdits == "[00:00] Ada: Unsaved body edit")
    #expect(try String(contentsOf: root.appendingPathComponent("Sessions/\(session.id.uuidString).txt"), encoding: .utf8) == renamed.userEdits)
}

// TS-55-21: Session-aware names are used when a persisted transcript has no manual edits.
@Test func sessionStoreFormatsSpeakerNamesWithoutUserEdits() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let store = SessionStore(baseURL: root)
    let session = TranscriptSession(
        status: .ready,
        segments: [TranscriptSegment(
            source: .others,
            startOffset: 0,
            endOffset: 1,
            text: "Hello",
            isFinal: true,
            speakerAssignment: SpeakerAssignment(speakerID: "remote-1", confidence: .high)
        )],
        speakerNames: ["remote-1": "Ada"]
    )

    try await store.save(session)

    let text = try String(contentsOf: root.appendingPathComponent("Sessions/\(session.id.uuidString).txt"), encoding: .utf8)
    #expect(text == "[00:00] Ada: Hello")
}

// TS-55-29: A failed text replacement rolls the JSON side of a speaker rename back.
@Test func speakerRenameRollsBackJSONWhenTextCommitFails() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let store = SessionStore(baseURL: root)
    let session = TranscriptSession(
        status: .ready,
        userEdits: "[00:00] Speaker 1: Body",
        speakerNames: ["remote-1": "Speaker 1"]
    )
    try await store.save(session)
    let textURL = root.appendingPathComponent("Sessions/\(session.id.uuidString).txt")
    try FileManager.default.removeItem(at: textURL)
    try FileManager.default.createDirectory(at: textURL, withIntermediateDirectories: false)

    await #expect(throws: (any Error).self) {
        try await store.renameSpeaker(sessionID: session.id, speakerID: "remote-1", to: "Ada")
    }

    #expect(try await store.session(id: session.id)?.speakerNames["remote-1"] == "Speaker 1")
}

@Test func mixedBulkDeletionRemovesOnlySelectedData() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let store = SessionStore(baseURL: root)
    let deletedSession = TranscriptSession(status: .ready, userEdits: "Delete")
    let keptSession = TranscriptSession(status: .ready, userEdits: "Keep")
    let recoverySession = TranscriptSession(status: .interrupted)

    try await store.save(deletedSession)
    try await store.save(keptSession)
    let recoveryURLs = try await store.audioURLs(for: recoverySession.id)
    try await store.writeRecovery(RecoveryRecord(
        session: recoverySession,
        microphoneAudioPath: recoveryURLs.microphone.path,
        systemAudioPath: recoveryURLs.system.path,
        audioActivityState: .meaningful
    ))

    try await store.delete(sessionIDs: [deletedSession.id], recoveryIDs: [recoverySession.id])
    try await store.delete(sessionIDs: [deletedSession.id], recoveryIDs: [recoverySession.id])

    #expect(try await store.session(id: deletedSession.id) == nil)
    #expect(try await store.session(id: keptSession.id) != nil)
    #expect(!FileManager.default.fileExists(atPath: recoveryURLs.microphone.deletingLastPathComponent().path))
}

@Test func recoveryLoadingCleansEmptyExpiredAndAlreadyCompletedRecords() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let store = SessionStore(baseURL: root)
    let now = Date(timeIntervalSince1970: 200_000)

    func write(_ state: RecoveryAudioActivityState, updatedAt: Date, alsoSave: Bool = false) async throws -> TranscriptSession {
        let session = TranscriptSession(status: .interrupted)
        let urls = try await store.audioURLs(for: session.id)
        try await store.writeRecovery(RecoveryRecord(
            session: session,
            microphoneAudioPath: urls.microphone.path,
            systemAudioPath: urls.system.path,
            updatedAt: updatedAt,
            audioActivityState: state
        ))
        if alsoSave {
            var completed = session
            completed.status = .ready
            try await store.save(completed)
        }
        return session
    }

    let empty = try await write(.empty, updatedAt: now)
    let expired = try await write(.meaningful, updatedAt: now.addingTimeInterval(-86_401))
    let duplicate = try await write(.meaningful, updatedAt: now, alsoSave: true)
    let meaningful = try await write(.meaningful, updatedAt: now)
    let unknown = try await write(.unknown, updatedAt: now)

    let loaded = try await store.loadRecoveries(now: now)
    let loadedIDs = Set(loaded.map(\.session.id))

    #expect(loadedIDs == [meaningful.id, unknown.id])
    for removed in [empty, expired, duplicate] {
        #expect(!FileManager.default.fileExists(atPath: root.appendingPathComponent("Recovery/\(removed.id.uuidString)").path))
    }
}

@Test func recoveryFailureReasonAndExpiryRoundTrip() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let store = SessionStore(baseURL: root)
    let session = TranscriptSession(status: .interrupted)
    let urls = try await store.audioURLs(for: session.id)
    let updatedAt = Date(timeIntervalSince1970: 1_000)
    try await store.writeRecovery(RecoveryRecord(
        session: session,
        microphoneAudioPath: urls.microphone.path,
        systemAudioPath: urls.system.path,
        updatedAt: updatedAt,
        audioActivityState: .meaningful,
        failureReason: "Decoder failed"
    ))

    let loaded = try #require(await store.loadRecoveries(now: updatedAt).first)
    #expect(loaded.failureReason == "Decoder failed")
    #expect(loaded.expiresAt == updatedAt.addingTimeInterval(86_400))
}

@Test func retryFailureDoesNotMakeOldRecoveryAudioLookNewer() {
    let capturedAt = Date(timeIntervalSince1970: 1_000)
    var record = RecoveryRecord(
        session: TranscriptSession(status: .interrupted),
        microphoneAudioPath: "/tmp/mic.caf",
        systemAudioPath: "/tmp/system.caf",
        updatedAt: capturedAt,
        audioActivityState: .meaningful
    )

    record.markRecoveryFailed("Decoder failed")

    #expect(record.updatedAt == capturedAt)
    #expect(record.expiresAt == capturedAt.addingTimeInterval(86_400))
    #expect(record.failureReason == "Decoder failed")
}

@Test func deletionSummaryNamesEveryDataTypeBeingRemoved() {
    #expect(LibraryDeletionSummary(sessionCount: 1, recoveryCount: 0).confirmationMessage == "This permanently removes 1 saved transcript. This cannot be undone.")
    #expect(LibraryDeletionSummary(sessionCount: 0, recoveryCount: 2).confirmationMessage == "This permanently removes temporary audio for 2 interrupted sessions. This cannot be undone.")
    #expect(LibraryDeletionSummary(sessionCount: 2, recoveryCount: 1).confirmationMessage == "This permanently removes 2 saved transcripts and temporary audio for 1 interrupted session. This cannot be undone.")
}

@Test func fieldSpecificTranscriptUpdatePreservesRenameAndCannotResurrectDeletion() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let store = SessionStore(baseURL: root)
    let session = TranscriptSession(title: "Original", status: .ready, userEdits: "Old text")
    try await store.save(session)

    _ = try await store.renameSession(id: session.id, title: "Renamed")
    let edited = try await store.updateTranscript(id: session.id, userEdits: "New text")
    #expect(edited.title == "Renamed")
    #expect(edited.userEdits == "New text")

    try await store.deleteSessions(ids: [session.id])
    do {
        _ = try await store.updateTranscript(id: session.id, userEdits: "Stale text")
        Issue.record("A delayed edit recreated a deleted session")
    } catch let error as SessionStoreError {
        #expect(error == .sessionNotFound(session.id))
    }
    #expect(try await store.session(id: session.id) == nil)
}

@Test func staleEmptyManifestWithAudibleAudioIsRecoveredInsteadOfDeleted() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let store = SessionStore(baseURL: root)
    let session = TranscriptSession(status: .interrupted)
    let urls = try await store.audioURLs(for: session.id)
    try writeAudio(samples: Array(repeating: 0.01, count: 16_000), to: urls.microphone)
    try await store.writeRecovery(RecoveryRecord(
        session: session,
        microphoneAudioPath: urls.microphone.path,
        systemAudioPath: urls.system.path,
        audioActivityState: .empty
    ))

    let loaded = try await store.loadRecoveries()

    #expect(loaded.map(\.session.id) == [session.id])
    #expect(loaded[0].audioActivityState == .meaningful)
    #expect(FileManager.default.fileExists(atPath: urls.microphone.path))
}

@Test func shortDetectorPositiveBurstCannotBeDilutedDuringRecoveryInspection() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let store = SessionStore(baseURL: root)
    let session = TranscriptSession(status: .interrupted)
    let urls = try await store.audioURLs(for: session.id)
    let burst = Array(repeating: Float(0.0011), count: 1_024)
    #expect(AudioActivityDetector.hasAudibleSignal(burst))
    try writeAudio(samples: burst + Array(repeating: 0, count: 14_976), to: urls.microphone)
    try await store.writeRecovery(RecoveryRecord(
        session: session,
        microphoneAudioPath: urls.microphone.path,
        systemAudioPath: urls.system.path,
        audioActivityState: .empty
    ))

    let loaded = try await store.loadRecoveries()

    #expect(loaded.map(\.session.id) == [session.id])
    #expect(loaded[0].audioActivityState == .meaningful)
}

@Test func activeRecoveryIsExcludedWithoutCleanupOrExpiry() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let store = SessionStore(baseURL: root)
    let session = TranscriptSession(status: .recording)
    let urls = try await store.audioURLs(for: session.id)
    let oldDate = Date(timeIntervalSince1970: 0)
    try await store.writeRecovery(RecoveryRecord(
        session: session,
        microphoneAudioPath: urls.microphone.path,
        systemAudioPath: urls.system.path,
        updatedAt: oldDate,
        audioActivityState: .empty
    ))

    let loaded = try await store.loadRecoveries(now: Date(timeIntervalSince1970: 200_000), excluding: [session.id])

    #expect(loaded.isEmpty)
    #expect(FileManager.default.fileExists(atPath: urls.microphone.deletingLastPathComponent().path))
}

@Test func corruptCompletedSessionDoesNotHideOrDestroyRecovery() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let store = SessionStore(baseURL: root)
    let session = TranscriptSession(status: .interrupted)
    let urls = try await store.audioURLs(for: session.id)
    try await store.writeRecovery(RecoveryRecord(
        session: session,
        microphoneAudioPath: urls.microphone.path,
        systemAudioPath: urls.system.path,
        audioActivityState: .meaningful
    ))
    try await store.prepareDirectories()
    try Data("not json".utf8).write(to: root.appendingPathComponent("Sessions/\(session.id.uuidString).json"))

    let loaded = try await store.loadRecoveries()

    #expect(loaded.map(\.session.id) == [session.id])
    #expect(FileManager.default.fileExists(atPath: urls.microphone.deletingLastPathComponent().path))
}

@Test func completedSessionRepairsTextBeforeRecoveryAudioIsDiscarded() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let store = SessionStore(baseURL: root)
    let session = TranscriptSession(status: .ready, userEdits: "Recovered text")
    try await store.save(session)
    let textURL = root.appendingPathComponent("Sessions/\(session.id.uuidString).txt")
    try FileManager.default.removeItem(at: textURL)
    let urls = try await store.audioURLs(for: session.id)
    try await store.writeRecovery(RecoveryRecord(
        session: session,
        microphoneAudioPath: urls.microphone.path,
        systemAudioPath: urls.system.path,
        audioActivityState: .meaningful
    ))

    #expect(try await store.loadRecoveries().isEmpty)
    #expect(try String(contentsOf: textURL, encoding: .utf8) == "Recovered text")
    #expect(!FileManager.default.fileExists(atPath: urls.microphone.deletingLastPathComponent().path))
}

@Test func appStateBlocksHistorySelectionDuringActiveWork() {
    #expect(AppSessionState.idle.allowsHistorySelection)
    #expect(AppSessionState.ready.allowsHistorySelection)
    #expect(!AppSessionState.preparing.allowsHistorySelection)
    #expect(!AppSessionState.recording.allowsHistorySelection)
    #expect(!AppSessionState.finalizing.allowsHistorySelection)
}

@Test func recoveryOperationRegistrySerializesRecoveryAndDeletion() {
    let recoveryID = UUID()
    var operations = RecoveryOperationRegistry()

    let firstRecovery = operations.beginRecovery(recoveryID)
    let duplicateRecovery = operations.beginRecovery(recoveryID)
    let deletionDuringRecovery = operations.beginDeletion([recoveryID])
    #expect(firstRecovery)
    #expect(!duplicateRecovery)
    #expect(!deletionDuringRecovery)
    operations.endRecovery(recoveryID)

    let firstDeletion = operations.beginDeletion([recoveryID])
    let duplicateDeletion = operations.beginDeletion([recoveryID])
    let recoveryDuringDeletion = operations.beginRecovery(recoveryID)
    #expect(firstDeletion)
    #expect(!duplicateDeletion)
    #expect(!recoveryDuringDeletion)
    operations.endDeletion([recoveryID])

    let recoveryAfterDeletion = operations.beginRecovery(recoveryID)
    #expect(recoveryAfterDeletion)
}

@Test func loadSessionsDeduplicatesMatchingIDsAcrossFiles() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let store = SessionStore(baseURL: root)
    let session = TranscriptSession(status: .ready, userEdits: "One")
    try await store.save(session)
    let originalURL = root.appendingPathComponent("Sessions/\(session.id.uuidString).json")
    let duplicateURL = root.appendingPathComponent("Sessions/duplicate.json")
    try FileManager.default.copyItem(at: originalURL, to: duplicateURL)

    let loaded = try await store.loadSessions()

    #expect(loaded.filter { $0.id == session.id }.count == 1)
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

@Test func recoveryAudioInspectorMeasuresSegmentRMS() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let url = root.appendingPathComponent("diagnostic.caf")
    try writeAudio(samples: Array(repeating: 0.25, count: 16_000), to: url)

    let rms = RecoveryAudioInspector.rms(at: url, startOffset: 0.2, endOffset: 0.8)

    #expect(abs(rms - 0.25) < 0.001)
}

// TSK-207: Per-track activity scans distinguish a silent system track from an audible microphone.
@Test func recoveryAudioInspectorScansIndividualTracks() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let silent = root.appendingPathComponent("system.caf")
    let audible = root.appendingPathComponent("microphone.caf")
    try writeAudio(samples: Array(repeating: 0, count: 16_000), to: silent)
    try writeAudio(samples: Array(repeating: 0.25, count: 16_000), to: audible)

    let mixed = root.appendingPathComponent("mixed.caf")
    try writeAudio(samples: Array(repeating: 0, count: 3 * 16_384) + Array(repeating: 0.25, count: 2 * 16_384), to: mixed)

    #expect(!RecoveryAudioInspector.hasMeaningfulAudio(atPath: silent.path))
    #expect(RecoveryAudioInspector.hasMeaningfulAudio(atPath: audible.path))
    #expect(!RecoveryAudioInspector.hasMeaningfulAudio(atPath: root.appendingPathComponent("missing.caf").path))
    #expect(RecoveryAudioInspector.audibleDuration(atPath: silent.path) == 0)
    #expect(RecoveryAudioInspector.audibleDuration(atPath: audible.path) == 1)
    let expectedMixedSeconds: TimeInterval = 2 * 16_384 / 16_000
    #expect(RecoveryAudioInspector.audibleDuration(atPath: mixed.path) == expectedMixedSeconds)
    #expect(RecoveryAudioInspector.audibleDuration(atPath: root.appendingPathComponent("missing.caf").path) == 0)
}

// The early-stop rule reads WHEN a track last carried sound, not just how much,
// so the offset and duration it depends on need asserting directly.
@Test func audibleProfileReportsWhenATrackLastCarriedSound() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let chunk: TimeInterval = 16_384 / 16_000
    let tolerance: TimeInterval = 0.0001

    // One audible chunk, then four silent ones: a remote feed that died early.
    let earlyStop = root.appendingPathComponent("early.caf")
    try writeAudio(
        samples: Array(repeating: 0.25, count: 16_384) + Array(repeating: 0, count: 4 * 16_384),
        to: earlyStop
    )
    let early = RecoveryAudioInspector.audibleProfile(atPath: earlyStop.path)

    #expect(abs(early.audibleSeconds - chunk) < tolerance)
    #expect(abs(early.lastAudibleOffset - chunk) < tolerance)
    #expect(abs(early.duration - 5 * chunk) < tolerance)
    #expect(early.lastAudibleOffset < early.duration * CaptureTopologyAdvisor.systemEarlyStopFraction)

    // Sound all the way through must never read as an early stop.
    let throughout = root.appendingPathComponent("throughout.caf")
    try writeAudio(samples: Array(repeating: 0.25, count: 5 * 16_384), to: throughout)
    let full = RecoveryAudioInspector.audibleProfile(atPath: throughout.path)

    #expect(abs(full.lastAudibleOffset - full.duration) < tolerance)
    #expect(full.lastAudibleOffset >= full.duration * CaptureTopologyAdvisor.systemEarlyStopFraction)

    // A silent track has no last audible moment but still has a length.
    let silent = root.appendingPathComponent("silent.caf")
    try writeAudio(samples: Array(repeating: 0, count: 2 * 16_384), to: silent)
    let quiet = RecoveryAudioInspector.audibleProfile(atPath: silent.path)

    #expect(quiet.audibleSeconds == 0)
    #expect(quiet.lastAudibleOffset == 0)
    #expect(abs(quiet.duration - 2 * chunk) < tolerance)

    // Sentinels: a missing track is silent, an unreadable non-empty one is fully
    // audible, so an unreadable file can never be mistaken for silence.
    #expect(RecoveryAudioInspector.audibleProfile(atPath: root.appendingPathComponent("missing.caf").path) == .empty)
    let unreadable = root.appendingPathComponent("unreadable.caf")
    try Data("not audio at all".utf8).write(to: unreadable)
    #expect(RecoveryAudioInspector.audibleProfile(atPath: unreadable.path) == .unreadable)
    #expect(RecoveryAudioInspector.audibleDuration(atPath: unreadable.path) == .infinity)
}

// The rerouted cleanup in loadRecoveries must keep both tracks for an in-person
// session too, not just the call-mode case covered above.
@Test func completedRecoveryCleanupKeepsBothTracksForInPersonSessions() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let store = SessionStore(baseURL: root)
    let interrupted = TranscriptSession(status: .interrupted, captureTopology: .inPerson)
    let urls = try await store.audioURLs(for: interrupted.id)
    try Data("microphone".utf8).write(to: urls.microphone)
    try Data("system".utf8).write(to: urls.system)
    try await store.writeRecovery(RecoveryRecord(
        session: interrupted,
        microphoneAudioPath: urls.microphone.path,
        systemAudioPath: urls.system.path,
        audioActivityState: .meaningful
    ))
    var completed = interrupted
    completed.status = .ready
    try await store.save(completed)

    let recoveries = try await store.loadRecoveries(retainingAllCapturedAudioForCompletedSessions: true)

    #expect(recoveries.isEmpty)
    #expect(try Data(contentsOf: await store.retainedMicrophoneAudioURL(for: completed.id)) == Data("microphone".utf8))
    #expect(try Data(contentsOf: await store.retainedSystemAudioURL(for: completed.id)) == Data("system".utf8))
    #expect(!FileManager.default.fileExists(atPath: urls.microphone.deletingLastPathComponent().path))
}

// TSK-207: Renaming an in-person speaker rewrites the microphone-sourced prefixes.
@Test func sessionStoreRenamesInPersonSpeakers() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let store = SessionStore(baseURL: root)
    let session = TranscriptSession(
        status: .ready,
        segments: [
            TranscriptSegment(
                source: .me, startOffset: 0, endOffset: 1, text: "Room", isFinal: true,
                speakerAssignment: SpeakerAssignment(speakerID: "remote-1", confidence: .high)
            ),
        ],
        speakerNames: ["remote-1": "Speaker 1"],
        captureTopology: .inPerson,
        expectedSpeakerCount: 2
    )
    try await store.save(session)

    let renamed = try await store.renameSpeaker(sessionID: session.id, speakerID: "remote-1", to: "Priya")

    #expect(renamed.speakerNames["remote-1"] == "Priya")
    #expect(renamed.userEdits == "[00:00] Priya: Room")
    #expect(renamed.captureTopology == .inPerson)
}

// A merge folds one speaker into another: their segments, names and lines.
@Test func speakerMergeReassignsSegmentsAndRelabelsLines() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let store = SessionStore(baseURL: root)
    let session = TranscriptSession(
        status: .ready,
        segments: [
            TranscriptSegment(
                source: .others, startOffset: 0, endOffset: 1, text: "One", isFinal: true,
                speakerAssignment: SpeakerAssignment(speakerID: "remote-1", confidence: .high)
            ),
            TranscriptSegment(
                source: .others, startOffset: 2, endOffset: 3, text: "Two", isFinal: true,
                speakerAssignment: SpeakerAssignment(speakerID: "remote-3", confidence: .high)
            ),
            TranscriptSegment(
                source: .others, startOffset: 4, endOffset: 5, text: "Three", isFinal: true,
                speakerAssignment: SpeakerAssignment(speakerID: "remote-3", confidence: .low)
            ),
            TranscriptSegment(
                source: .others, startOffset: 6, endOffset: 7, text: "Four", isFinal: true,
                speakerAssignment: SpeakerAssignment(speakerID: "remote-2", confidence: .high)
            ),
        ],
        userEdits: "[00:00] Ada: One\n[00:02] Speaker 3: Two edited\n[00:04] Speaker 3?: Three\n[00:06] Bo: Four",
        speakerNames: ["remote-1": "Ada", "remote-2": "Bo", "remote-3": "Speaker 3"]
    )
    try await store.save(session)

    let merged = try await store.mergeSpeaker(sessionID: session.id, speakerID: "remote-3", into: "remote-1")

    let assignedIDs: [String?] = merged.segments.map { $0.speakerAssignment?.speakerID }
    #expect(assignedIDs == ["remote-1", "remote-1", "remote-1", "remote-2"])
    #expect(merged.speakerNames == ["remote-1": "Ada", "remote-2": "Bo"])
    #expect(merged.userEdits == "[00:00] Ada: One\n[00:02] Ada: Two edited\n[00:04] Ada?: Three\n[00:06] Bo: Four")
    #expect(try await store.session(id: session.id) == merged)
    let text = try String(contentsOf: root.appendingPathComponent("Sessions/\(session.id.uuidString).txt"), encoding: .utf8)
    #expect(text == merged.userEdits)
}

// With labels hidden nothing is rewritten, and the target's name shows once they return.
@Test func speakerMergeWithLabelsHiddenShowsTargetWhenShown() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let store = SessionStore(baseURL: root)
    let session = TranscriptSession(
        status: .ready,
        segments: [
            TranscriptSegment(
                source: .others, startOffset: 0, endOffset: 1, text: "One", isFinal: true,
                speakerAssignment: SpeakerAssignment(speakerID: "remote-1", confidence: .high)
            ),
            TranscriptSegment(
                source: .others, startOffset: 2, endOffset: 3, text: "Two", isFinal: true,
                speakerAssignment: SpeakerAssignment(speakerID: "remote-2", confidence: .high)
            ),
        ],
        speakerNames: ["remote-1": "Ada", "remote-2": "Speaker 2"]
    )
    try await store.save(session)
    let hidden = try await store.setDiarizationEnabled(false, for: session.id)
    #expect(hidden.userEdits == "[00:00] Others: One\n[00:02] Others: Two")

    let merged = try await store.mergeSpeaker(sessionID: session.id, speakerID: "remote-2", into: "remote-1")
    #expect(merged.userEdits == hidden.userEdits)

    let shown = try await store.setDiarizationEnabled(true, for: session.id)
    #expect(shown.userEdits == "[00:00] Ada: One\n[00:02] Ada: Two")
}

// A speaker named like the unassigned lines is merged line by line, so those lines keep their label.
@Test func speakerMergeOfFallbackNamedSpeakerLeavesUnassignedLines() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let store = SessionStore(baseURL: root)
    let session = TranscriptSession(
        status: .ready,
        segments: [
            TranscriptSegment(source: .me, startOffset: 0, endOffset: 1, text: "Unassigned", isFinal: true),
            TranscriptSegment(
                source: .me, startOffset: 2, endOffset: 3, text: "Mine", isFinal: true,
                speakerAssignment: SpeakerAssignment(speakerID: "me", confidence: .high)
            ),
            TranscriptSegment(
                source: .me, startOffset: 4, endOffset: 5, text: "Also mine", isFinal: true,
                speakerAssignment: SpeakerAssignment(speakerID: "room-1", confidence: .high)
            ),
        ],
        speakerNames: ["me": "Me", "room-1": "Jon"],
        captureTopology: .automatic
    )
    try await store.save(session)
    let before = TranscriptFormatter.format(session)

    let merged = try await store.mergeSpeaker(sessionID: session.id, speakerID: "me", into: "room-1")

    #expect(merged.speakerNames == ["room-1": "Jon"])
    let beforeLines = before.components(separatedBy: "\n")
    let lines = merged.userEdits?.components(separatedBy: "\n") ?? []
    #expect(lines[0] == beforeLines[0])
    #expect(lines[1] == "[00:02] Jon: Mine")
    #expect(lines[2] == "[00:04] Jon: Also mine")
}

@Test func speakerMergeValidatesSpeakers() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let store = SessionStore(baseURL: root)
    let session = TranscriptSession(status: .ready, speakerNames: ["remote-1": "Alice", "remote-2": "Bob"])
    try await store.save(session)

    await #expect(throws: SessionStoreError.cannotMergeSpeakerIntoItself) {
        try await store.mergeSpeaker(sessionID: session.id, speakerID: "remote-1", into: "remote-1")
    }
    await #expect(throws: SessionStoreError.speakerNotFound("remote-9")) {
        try await store.mergeSpeaker(sessionID: session.id, speakerID: "remote-9", into: "remote-1")
    }
    await #expect(throws: SessionStoreError.speakerNotFound("remote-9")) {
        try await store.mergeSpeaker(sessionID: session.id, speakerID: "remote-1", into: "remote-9")
    }
}

// Undoing a merge gives the speaker back their segments, name and lines, keeping edits made since.
@Test func speakerUnmergeRestoresTheMergedSpeaker() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let store = SessionStore(baseURL: root)
    let session = TranscriptSession(
        status: .ready,
        segments: [
            TranscriptSegment(
                source: .others, startOffset: 0, endOffset: 1, text: "One", isFinal: true,
                speakerAssignment: SpeakerAssignment(speakerID: "remote-1", confidence: .high)
            ),
            TranscriptSegment(
                source: .others, startOffset: 2, endOffset: 3, text: "Two", isFinal: true,
                speakerAssignment: SpeakerAssignment(speakerID: "remote-3", confidence: .low)
            ),
        ],
        speakerNames: ["remote-1": "Ada", "remote-3": "Cy"]
    )
    try await store.save(session)
    let merge = SpeakerMerge(merging: "remote-3", into: "remote-1", in: session)
    let merged = try await store.mergeSpeaker(sessionID: session.id, speakerID: "remote-3", into: "remote-1")
    #expect(merged.userEdits == "[00:00] Ada: One\n[00:02] Ada?: Two")

    let restored = try await store.unmergeSpeaker(
        sessionID: session.id,
        merge,
        currentUserEdits: "[00:00] Ada: One edited\n[00:02] Ada?: Two edited"
    )

    #expect(restored.segments == session.segments)
    #expect(restored.speakerNames == session.speakerNames)
    #expect(restored.userEdits == "[00:00] Ada: One edited\n[00:02] Cy?: Two edited")
    #expect(try await store.session(id: session.id) == restored)
}

@Test func speakerUnmergeRefusesOnceTheSpeakersChanged() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let store = SessionStore(baseURL: root)
    let session = TranscriptSession(
        status: .ready,
        segments: [
            TranscriptSegment(
                source: .others, startOffset: 0, endOffset: 1, text: "One", isFinal: true,
                speakerAssignment: SpeakerAssignment(speakerID: "remote-1", confidence: .high)
            ),
            TranscriptSegment(
                source: .others, startOffset: 2, endOffset: 3, text: "Two", isFinal: true,
                speakerAssignment: SpeakerAssignment(speakerID: "remote-2", confidence: .high)
            ),
        ],
        speakerNames: ["remote-1": "Ada", "remote-2": "Bo"]
    )
    try await store.save(session)
    let merge = SpeakerMerge(merging: "remote-2", into: "remote-1", in: session)
    try await store.mergeSpeaker(sessionID: session.id, speakerID: "remote-2", into: "remote-1")

    // The merged speaker's name went to someone else.
    try await store.renameSpeaker(sessionID: session.id, speakerID: "remote-1", to: "Bo")
    await #expect(throws: SessionStoreError.duplicateSpeakerName) {
        try await store.unmergeSpeaker(sessionID: session.id, merge)
    }

    // The segments are no longer the target's, as after speakers are analysed again.
    var reanalysed = try #require(try await store.session(id: session.id))
    reanalysed.speakerNames = ["remote-1": "Ada"]
    reanalysed.segments[1].speakerAssignment?.speakerID = "remote-4"
    try await store.save(reanalysed)
    await #expect(throws: SessionStoreError.speakerMergeCannotBeUndone) {
        try await store.unmergeSpeaker(sessionID: session.id, merge)
    }
}

// Two speakers' lines that start in the same second each keep their own label through a merge and its undo.
@Test func speakerUnmergeKeepsLinesThatShareASecondApart() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let store = SessionStore(baseURL: root)
    let session = TranscriptSession(
        status: .ready,
        segments: [
            TranscriptSegment(
                source: .others, startOffset: 12.2, endOffset: 12.6, text: "target says hi", isFinal: true,
                speakerAssignment: SpeakerAssignment(speakerID: "remote-1", confidence: .high)
            ),
            TranscriptSegment(
                source: .others, startOffset: 12.8, endOffset: 13, text: "source says yo", isFinal: true,
                speakerAssignment: SpeakerAssignment(speakerID: "remote-2", confidence: .high)
            ),
        ],
        speakerNames: ["remote-1": "Alice", "remote-2": "Bob"]
    )
    try await store.save(session)
    let merge = SpeakerMerge(merging: "remote-2", into: "remote-1", in: session)
    try await store.mergeSpeaker(sessionID: session.id, speakerID: "remote-2", into: "remote-1")

    let restored = try await store.unmergeSpeaker(sessionID: session.id, merge)
    #expect(restored.userEdits == "[00:12] Alice: target says hi\n[00:12] Bob: source says yo")
}

// Merging the microphone's own speaker into another tells unassigned microphone lines apart from "Me".
@Test func speakerMergeRelabelsUnassignedMicrophoneLinesWhoseLabelChanges() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let store = SessionStore(baseURL: root)
    let session = TranscriptSession(
        status: .ready,
        segments: [
            TranscriptSegment(
                source: .me, startOffset: 1, endOffset: 2, text: "mine", isFinal: true,
                speakerAssignment: SpeakerAssignment(speakerID: "me", confidence: .high)
            ),
            TranscriptSegment(source: .me, startOffset: 3, endOffset: 4, text: "unassigned", isFinal: true),
            TranscriptSegment(
                source: .others, startOffset: 5, endOffset: 6, text: "theirs", isFinal: true,
                speakerAssignment: SpeakerAssignment(speakerID: "remote-1", confidence: .high)
            ),
        ],
        speakerNames: ["me": "Me", "remote-1": "Speaker 1"],
        captureTopology: .automatic
    )
    try await store.save(session)
    #expect(TranscriptFormatter.format(session) == "[00:01] Me: mine\n[00:03] Me: unassigned\n[00:05] Speaker 1: theirs")
    let merge = SpeakerMerge(merging: "me", into: "remote-1", in: session)

    let merged = try await store.mergeSpeaker(sessionID: session.id, speakerID: "me", into: "remote-1")
    #expect(merged.userEdits == TranscriptFormatter.format(merged))
    #expect(merged.userEdits == "[00:01] Speaker 1: mine\n[00:03] Speaker: unassigned\n[00:05] Speaker 1: theirs")

    let restored = try await store.unmergeSpeaker(sessionID: session.id, merge)
    #expect(restored.userEdits == TranscriptFormatter.format(session))

    // With labels hidden too, so showing them later finds every line.
    try await store.setDiarizationEnabled(false, for: session.id)
    try await store.mergeSpeaker(sessionID: session.id, speakerID: "me", into: "remote-1")
    let shown = try await store.setDiarizationEnabled(true, for: session.id)
    #expect(shown.userEdits == TranscriptFormatter.format(shown))
}

// A deleted line cannot hand its neighbour's line, in the same second under the same label, to the wrong speaker.
@Test func speakerRelabelsSkipADeletedLineRatherThanTakeItsNeighbours() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let store = SessionStore(baseURL: root)
    let session = TranscriptSession(
        status: .ready,
        segments: [
            TranscriptSegment(
                source: .others, startOffset: 5.1, endOffset: 5.3, text: "bob", isFinal: true,
                speakerAssignment: SpeakerAssignment(speakerID: "remote-2", confidence: .high)
            ),
            TranscriptSegment(
                source: .others, startOffset: 5.5, endOffset: 5.9, text: "alice", isFinal: true,
                speakerAssignment: SpeakerAssignment(speakerID: "remote-1", confidence: .high)
            ),
        ],
        speakerNames: ["remote-1": "Alice", "remote-2": "Bob"]
    )
    try await store.save(session)
    let merge = SpeakerMerge(merging: "remote-2", into: "remote-1", in: session)
    try await store.mergeSpeaker(sessionID: session.id, speakerID: "remote-2", into: "remote-1")

    let restored = try await store.unmergeSpeaker(sessionID: session.id, merge, currentUserEdits: "[00:05] Alice: alice")
    #expect(restored.userEdits == "[00:05] Alice: alice")

    // The same holds for a rename of a speaker who shares the microphone's label.
    let automatic = TranscriptSession(
        status: .ready,
        segments: [
            TranscriptSegment(source: .me, startOffset: 5.1, endOffset: 5.3, text: "unassigned", isFinal: true),
            TranscriptSegment(
                source: .me, startOffset: 5.5, endOffset: 5.9, text: "mine", isFinal: true,
                speakerAssignment: SpeakerAssignment(speakerID: "me", confidence: .high)
            ),
        ],
        speakerNames: ["me": "Me"],
        captureTopology: .automatic
    )
    try await store.save(automatic)
    let renamed = try await store.renameSpeaker(
        sessionID: automatic.id, speakerID: "me", to: "Jon", currentUserEdits: "[00:05] Me: mine"
    )
    #expect(renamed.userEdits == "[00:05] Jon: mine")
}

// An edited line is relabeled in its place, not passed over for a later line with its original words.
@Test func speakerLabelsToggleRelabelsAnEditedLineInPlace() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let store = SessionStore(baseURL: root)
    let session = TranscriptSession(
        status: .ready,
        segments: [
            TranscriptSegment(
                source: .others, startOffset: 5.1, endOffset: 5.2, text: "Yeah.", isFinal: true,
                speakerAssignment: SpeakerAssignment(speakerID: "remote-1", confidence: .high)
            ),
            TranscriptSegment(
                source: .others, startOffset: 5.4, endOffset: 5.5, text: "No.", isFinal: true,
                speakerAssignment: SpeakerAssignment(speakerID: "remote-2", confidence: .high)
            ),
            TranscriptSegment(
                source: .others, startOffset: 5.7, endOffset: 5.8, text: "Yeah.", isFinal: true,
                speakerAssignment: SpeakerAssignment(speakerID: "remote-1", confidence: .high)
            ),
        ]
    )
    try await store.save(session)
    let hidden = try await store.setDiarizationEnabled(false, for: session.id)
    #expect(hidden.userEdits == "[00:05] Others: Yeah.\n[00:05] Others: No.\n[00:05] Others: Yeah.")
    try await store.updateTranscript(id: session.id, userEdits: "[00:05] Others: Yeah!\n[00:05] Others: No.\n[00:05] Others: Yeah.")

    let shown = try await store.setDiarizationEnabled(true, for: session.id)
    #expect(shown.userEdits == "[00:05] Speaker 1: Yeah!\n[00:05] Speaker 2: No.\n[00:05] Speaker 1: Yeah.")
}

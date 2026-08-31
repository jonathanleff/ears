import Foundation
import Testing
@testable import EarsCore

@Test func callContextNormalizesAndLimitsTheTranscriptionSurface() {
    let context = CallContext(
        participantNames: [" Alice ", "alice", "José", " Jose ", ""],
        vocabulary: [" WhisperKit ", "whisperkit", " Ears "],
        meetingPurpose: " Planning ",
        desiredOutcomes: " Decide launch date ",
        instructions: " Challenge assumptions "
    )

    #expect(context.normalized.participantNames == ["Alice", "José", "Jose"])
    #expect(context.normalized.vocabulary == ["WhisperKit", "Ears"])
    #expect(context.transcriptionPrompt == "Alice, José, Jose, WhisperKit, Ears")
    #expect(context.transcriptionPrompt?.contains("launch") == false)
    #expect(context.transcriptionPrompt?.contains("assumptions") == false)
    #expect(context.summary == "Planning")
}

@Test func callContextEntryTextParsesEachVisualLineAsASeparateEntry() {
    #expect(CallContext.entries(from: "Jake\nSam\nPriya") == ["Jake", "Sam", "Priya"])
    #expect(CallContext.entries(from: "Jake, Sam\nPriya") == ["Jake", " Sam", "Priya"])
    #expect(CallContext.entries(from: "\n\n") == [])
}

@Test func appliedContextRoundTripsAndLegacySessionsDecodeWithoutIt() throws {
    let templateID = UUID()
    let applied = AppliedCallContext(
        context: CallContext(participantNames: ["Mina"], meetingPurpose: "Interview"),
        appliedAt: Date(timeIntervalSince1970: 42),
        source: .savedTemplate(id: templateID, name: "Customer interview")
    )
    let session = TranscriptSession(status: .ready, appliedCallContext: applied)
    let encoder = JSONEncoder()
    encoder.dateEncodingStrategy = .secondsSince1970
    let decoder = JSONDecoder()
    decoder.dateDecodingStrategy = .secondsSince1970

    let decoded = try decoder.decode(TranscriptSession.self, from: encoder.encode(session))
    #expect(decoded.appliedCallContext == applied)
    #expect(decoded.appliedCallContext?.schemaVersion == 1)

    let legacy = """
    {"id":"\(UUID().uuidString)","startedAt":0,"status":"ready","segments":[]}
    """
    #expect(try decoder.decode(TranscriptSession.self, from: Data(legacy.utf8)).appliedCallContext == nil)
}

@Test func contextSnapshotPersistsWithSessionsAndRecoveries() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let store = SessionStore(baseURL: root)
    let applied = AppliedCallContext(
        context: CallContext(vocabulary: ["XCODA"]),
        source: .oneSession
    )
    let session = TranscriptSession(status: .interrupted, appliedCallContext: applied)
    let urls = try await store.audioURLs(for: session.id)
    try Data("audio".utf8).write(to: urls.microphone)
    try Data("audio".utf8).write(to: urls.system)
    try await store.writeRecovery(RecoveryRecord(
        session: session,
        microphoneAudioPath: urls.microphone.path,
        systemAudioPath: urls.system.path,
        audioActivityState: .meaningful
    ))

    let recoveredContext = try await store.loadRecoveries().first?.session.appliedCallContext
    #expect(recoveredContext?.context == applied.context)
    #expect(recoveredContext?.source == applied.source)
    try await store.save(session)
    let storedContext = try await store.session(id: session.id)?.appliedCallContext
    #expect(storedContext?.context == applied.context)
    #expect(storedContext?.source == applied.source)

    try await store.delete(sessionIDs: [session.id], recoveryIDs: [session.id])
    #expect(try await store.session(id: session.id) == nil)
    #expect(!FileManager.default.fileExists(atPath: urls.microphone.deletingLastPathComponent().path))
}

@Test func templateStoreSupportsAtomicCRUDAndValidation() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let store = CallContextTemplateStore(baseURL: root)
    let created = CallContextTemplate(name: " Customer ", context: CallContext(participantNames: ["Ava"]))
    let saved = try await store.save(created)

    #expect(saved.name == "Customer")
    #expect(try await store.loadTemplates().map(\.id) == [created.id])

    var updated = saved
    updated.context.vocabulary = ["Ears"]
    _ = try await store.save(updated)
    #expect(try await store.loadTemplates().first?.context.vocabulary == ["Ears"])

    await #expect(throws: CallContextTemplateStoreError.duplicateName) {
        _ = try await store.save(CallContextTemplate(name: "customer", context: CallContext()))
    }

    try await store.delete(id: created.id)
    #expect(try await store.loadTemplates().isEmpty)
}

@Test func structuredExportsOmitAppliedCallContext() throws {
    let session = TranscriptSession(
        status: .ready,
        appliedCallContext: AppliedCallContext(
            context: CallContext(
                participantNames: ["Private Person"],
                instructions: "Private instruction"
            ),
            source: .oneSession
        )
    )

    let payload = try DefaultTranscriptExporter().makePayload(
        format: .structuredJSON,
        session: session,
        editedText: "Exported transcript"
    )
    let json = try #require(String(data: payload.data, encoding: .utf8))

    #expect(!json.contains("appliedCallContext"))
    #expect(!json.contains("Private Person"))
    #expect(!json.contains("Private instruction"))
}

@Test func deletionConfirmationDisclosesAttachedContextRemoval() {
    let summary = LibraryDeletionSummary(sessionCount: 1, recoveryCount: 1, contextCount: 2)
    #expect(summary.confirmationMessage.contains("call context attached to 2 items"))
}

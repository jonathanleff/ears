import Foundation
import Testing
@testable import EarsCore

// TS-1: Coaching records persist with sessions while legacy sessions remain readable.
@Test func coachingRecordRoundTripsAndLegacySessionDefaultsToNil() throws {
    let evidence = CoachingEvidence(
        startOffset: 12.5,
        endOffset: 15,
        source: .others,
        speakerName: "Taylor",
        quote: "We should ship Friday."
    )
    let suggestion = LiveCoachingSuggestion(
        category: .unclearCommitment,
        message: "Confirm who owns the Friday shipment.",
        evidence: [evidence]
    )
    let analysis = PostCallAnalysis(
        summary: [CoachingFinding(kind: .fact, text: "A Friday shipment was discussed.", evidence: [evidence])],
        decisions: [],
        actionItems: [],
        unresolvedQuestions: [],
        risks: [],
        feedback: []
    )
    let record = CoachingRecord(
        consentedAt: Date(timeIntervalSince1970: 10),
        provider: CoachingProviderIdentity(name: "Claude Code", configuredModel: "sonnet", actualModel: "claude-sonnet-4"),
        liveSuggestions: [suggestion],
        postCallAnalysis: analysis,
        lastTransmissionAt: Date(timeIntervalSince1970: 20)
    )
    let session = TranscriptSession(status: .ready, coaching: record)
    let data = try JSONEncoder().encode(session)
    #expect(try JSONDecoder().decode(TranscriptSession.self, from: data).coaching == record)

    let legacy = """
    {"id":"00000000-0000-0000-0000-000000000001","startedAt":0,"status":"ready","segments":[]}
    """
    #expect(try JSONDecoder().decode(TranscriptSession.self, from: Data(legacy.utf8)).coaching == nil)
}

// TS-2: Coaching updates are field-specific and clearing does not remove transcript edits.
@Test func sessionStoreUpdatesAndClearsCoachingWithoutOverwritingTranscript() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let store = SessionStore(baseURL: root)
    var session = TranscriptSession(status: .ready, userEdits: "Original")
    try await store.save(session)
    _ = try await store.updateTranscript(id: session.id, userEdits: "Edited")

    let record = CoachingRecord(
        consentedAt: Date(),
        provider: CoachingProviderIdentity(name: "Claude Code", configuredModel: nil, actualModel: nil)
    )
    session = try await store.updateCoaching(id: session.id, coaching: record)
    #expect(session.userEdits == "Edited")
    #expect(session.coaching == record)

    session = try await store.clearCoaching(id: session.id)
    #expect(session.userEdits == "Edited")
    #expect(session.coaching == nil)
}

@Test func recoveryCoachingUpdatesAreFieldSpecificAndClearDurably() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let store = SessionStore(baseURL: root)
    let session = TranscriptSession(status: .recording, userEdits: "Keep me")
    let recoveryTimestamp = Date(timeIntervalSince1970: 123_456)
    let recovery = RecoveryRecord(
        session: session,
        microphoneAudioPath: "microphone.caf",
        systemAudioPath: "system.caf",
        updatedAt: recoveryTimestamp,
        audioActivityState: .meaningful,
        failureReason: "Keep this diagnostic",
        microphoneCaptureState: .incomplete
    )
    _ = try await store.audioURLs(for: session.id)
    try await store.writeRecovery(recovery)
    let coaching = CoachingRecord(
        consentedAt: Date(),
        provider: CoachingProviderIdentity(name: "Claude Code", configuredModel: nil, actualModel: nil)
    )

    let updated = try #require(try await store.updateRecoveryCoaching(id: session.id, coaching: coaching))
    #expect(updated.session.userEdits == "Keep me")
    #expect(updated.failureReason == "Keep this diagnostic")
    #expect(updated.microphoneCaptureState == .incomplete)
    #expect(updated.session.coaching == coaching)
    #expect(updated.updatedAt == recoveryTimestamp)

    let cleared = try #require(try await store.updateRecoveryCoaching(id: session.id, coaching: nil))
    #expect(cleared.session.coaching == nil)
    #expect(cleared.failureReason == "Keep this diagnostic")
    #expect(cleared.updatedAt == recoveryTimestamp)
}

// TS-3: Transcript exports never include retained coaching content.
@Test func transcriptExportsOmitCoachingData() throws {
    let secret = "COACHING_ONLY_SECRET"
    let session = TranscriptSession(
        status: .ready,
        segments: [TranscriptSegment(source: .me, startOffset: 0, endOffset: 1, text: "Hello", isFinal: true)],
        coaching: CoachingRecord(
            consentedAt: Date(),
            provider: CoachingProviderIdentity(name: "Claude Code", configuredModel: nil, actualModel: nil),
            liveSuggestions: [LiveCoachingSuggestion(category: .followUp, message: secret, evidence: [])]
        )
    )
    let exporter = DefaultTranscriptExporter()
    for format in TranscriptExportFormat.allCases {
        guard format != .googleDoc else { continue }
        let payload = try exporter.makePayload(format: format, session: session, editedText: "Hello")
        #expect(!String(decoding: payload.data, as: UTF8.self).contains(secret))
    }
}

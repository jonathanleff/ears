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
    #expect(CallContext.entries(from: "Jake, Sam\nPriya") == ["Jake", "Sam", "Priya"])
    #expect(CallContext.entries(from: "\n\n") == [])
}

@Test func callContextEntryCapAppliesAfterBlankAndDuplicateRemoval() {
    let duplicates = Array(repeating: "Ada", count: CallContext.maximumEntryCount)
    let text = (duplicates + ["", "Grace"]).joined(separator: "\n")

    #expect(CallContext.entries(from: text) == ["Ada", "Grace"])
}

@Test func callContextTrimsBeforeApplyingFieldLimits() {
    let leadingWhitespace = String(repeating: " ", count: 256)
    let maximumLengthEntry = String(repeating: "x", count: CallContext.maximumEntryUnicodeScalarCount)
    let context = CallContext(
        participantNames: [leadingWhitespace + "Ada"],
        meetingPurpose: leadingWhitespace + "Planning"
    ).normalized

    #expect(context.participantNames == ["Ada"])
    #expect(context.meetingPurpose == "Planning")
    #expect(CallContext.entries(from: " " + maximumLengthEntry) == [maximumLengthEntry])
}

@Test func callContextUsesConsistentUnicodeCaseInsensitiveDeduplication() async throws {
    let context = CallContext(participantNames: ["Σ", "ς", "ß", "SS"]).normalized

    #expect(context.participantNames == ["Σ", "ß"])

    let directory = FileManager.default.temporaryDirectory
        .appendingPathComponent(UUID().uuidString, isDirectory: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let store = CallContextTemplateStore(baseURL: directory)
    _ = try await store.save(CallContextTemplate(name: "Straße", context: CallContext(participantNames: ["Ada"])))
    await #expect(throws: CallContextTemplateStoreError.duplicateName) {
        _ = try await store.save(CallContextTemplate(name: "STRASSE", context: CallContext(participantNames: ["Grace"])))
    }
}

@Test func callContextBoundsEntryCountsAndLengthsBeforePersistenceOrPrompting() throws {
    let oversizedEntry = String(repeating: "x", count: CallContext.maximumEntryUnicodeScalarCount * 2)
    let entries = Array(
        repeating: oversizedEntry,
        count: CallContext.maximumEntryCount + 20
    )
    let oversizedText = entries.enumerated().map { "\($0.offset)-\($0.element)" }.joined(separator: "\n")
    let rawContext = CallContext(
        participantNames: entries.enumerated().map { "\($0.offset)-\($0.element)" },
        vocabulary: entries.enumerated().map { "term-\($0.offset)-\($0.element)" },
        meetingPurpose: String(repeating: "p", count: CallContext.maximumStructuredTextUnicodeScalarCount + 500),
        desiredOutcomes: String(repeating: "o", count: CallContext.maximumStructuredTextUnicodeScalarCount + 500),
        instructions: String(repeating: "i", count: CallContext.maximumStructuredTextUnicodeScalarCount + 500)
    )
    let context = rawContext.normalized
    let persistedContext = try JSONDecoder().decode(
        CallContext.self,
        from: JSONEncoder().encode(rawContext)
    )

    let parsedEntries = CallContext.entries(from: oversizedText)
    #expect(parsedEntries.count == CallContext.maximumEntryCount)
    #expect(parsedEntries.allSatisfy { $0.unicodeScalars.count <= CallContext.maximumEntryUnicodeScalarCount })
    #expect(context.participantNames.count == CallContext.maximumEntryCount)
    #expect(context.vocabulary.count == CallContext.maximumEntryCount)
    #expect(context.participantNames.allSatisfy { $0.unicodeScalars.count <= CallContext.maximumEntryUnicodeScalarCount })
    #expect(context.vocabulary.allSatisfy { $0.unicodeScalars.count <= CallContext.maximumEntryUnicodeScalarCount })
    #expect(context.meetingPurpose.unicodeScalars.count == CallContext.maximumStructuredTextUnicodeScalarCount)
    #expect(context.desiredOutcomes.unicodeScalars.count == CallContext.maximumStructuredTextUnicodeScalarCount)
    #expect(context.instructions.unicodeScalars.count == CallContext.maximumStructuredTextUnicodeScalarCount)
    #expect(persistedContext == context)
}

@Test func callContextBoundsSingleGraphemesWithManyUnicodeScalars() {
    let combiningSequence = "a" + String(repeating: "\u{0301}", count: 100_000)
    let context = CallContext(
        participantNames: [combiningSequence],
        meetingPurpose: combiningSequence
    ).normalized
    let parsed = CallContext.entries(from: combiningSequence)

    #expect(context.participantNames[0].unicodeScalars.count == CallContext.maximumEntryUnicodeScalarCount)
    #expect(context.meetingPurpose.unicodeScalars.count == CallContext.maximumStructuredTextUnicodeScalarCount)
    #expect(parsed[0].unicodeScalars.count == CallContext.maximumEntryUnicodeScalarCount)
    #expect(context.participantNames[0].utf8.count <= CallContext.maximumEntryUnicodeScalarCount * 4)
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

    let appliedData = try encoder.encode(applied)
    var appliedObject = try #require(
        JSONSerialization.jsonObject(with: appliedData) as? [String: Any]
    )
    appliedObject["schemaVersion"] = 2
    let futureAppliedData = try JSONSerialization.data(withJSONObject: appliedObject)
    #expect(throws: DecodingError.self) {
        _ = try decoder.decode(AppliedCallContext.self, from: futureAppliedData)
    }

    appliedObject["schemaVersion"] = AppliedCallContext.currentSchemaVersion
    var nestedContext = try #require(appliedObject["context"] as? [String: Any])
    nestedContext["schemaVersion"] = 2
    appliedObject["context"] = nestedContext
    let futureNestedData = try JSONSerialization.data(withJSONObject: appliedObject)
    #expect(throws: DecodingError.self) {
        _ = try decoder.decode(AppliedCallContext.self, from: futureNestedData)
    }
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

@Test func templateStoreBoundsNamesCountsAndDocumentReads() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let store = CallContextTemplateStore(baseURL: root)
    let oversizedName = String(
        repeating: "x",
        count: CallContextTemplate.maximumNameUnicodeScalarCount + 1
    )

    await #expect(throws: CallContextTemplateStoreError.nameTooLong) {
        _ = try await store.save(CallContextTemplate(
            name: oversizedName,
            context: CallContext(participantNames: ["Ada"])
        ))
    }

    for index in 0..<CallContextTemplateStore.maximumTemplateCount {
        _ = try await store.save(CallContextTemplate(
            name: "Template \(index)",
            context: CallContext(participantNames: ["Person \(index)"])
        ))
    }
    await #expect(throws: CallContextTemplateStoreError.templateLimitReached) {
        _ = try await store.save(CallContextTemplate(
            name: "One too many",
            context: CallContext(participantNames: ["Grace"])
        ))
    }

    try Data(#"{"schemaVersion":2,"templates":[]}"#.utf8)
        .write(to: await store.templatesURL, options: .atomic)
    await #expect(throws: CallContextTemplateStoreError.unsupportedSchemaVersion(2)) {
        _ = try await store.loadTemplates()
    }

    try Data(repeating: 0x20, count: CallContextTemplateStore.maximumDocumentByteCount + 1)
        .write(to: await store.templatesURL, options: .atomic)
    await #expect(throws: CallContextTemplateStoreError.documentTooLarge) {
        _ = try await store.loadTemplates()
    }
}

@Test func templateStoreRejectsSemanticallyInvalidDocuments() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let store = CallContextTemplateStore(baseURL: root)
    _ = try await store.save(CallContextTemplate(
        name: "First",
        context: CallContext(participantNames: ["Ada"])
    ))
    _ = try await store.save(CallContextTemplate(
        name: "Second",
        context: CallContext(participantNames: ["Grace"])
    ))
    let templatesURL = await store.templatesURL
    let validData = try Data(contentsOf: templatesURL)
    let validDocument = try #require(
        JSONSerialization.jsonObject(with: validData) as? [String: Any]
    )

    func mutatedDocument(
        _ mutation: (inout [[String: Any]]) throws -> Void
    ) throws -> Data {
        var document = validDocument
        var templates = try #require(document["templates"] as? [[String: Any]])
        try mutation(&templates)
        document["templates"] = templates
        return try JSONSerialization.data(withJSONObject: document)
    }

    try mutatedDocument { $0[0]["schemaVersion"] = 2 }
        .write(to: templatesURL, options: .atomic)
    await #expect(throws: CallContextTemplateStoreError.unsupportedTemplateSchemaVersion(2)) {
        _ = try await store.loadTemplates()
    }

    try mutatedDocument {
        var context = try #require($0[0]["context"] as? [String: Any])
        context["schemaVersion"] = 2
        $0[0]["context"] = context
    }.write(to: templatesURL, options: .atomic)
    await #expect(throws: CallContextTemplateStoreError.unsupportedContextSchemaVersion(2)) {
        _ = try await store.loadTemplates()
    }

    try mutatedDocument { $0[0]["name"] = "   " }
        .write(to: templatesURL, options: .atomic)
    await #expect(throws: CallContextTemplateStoreError.invalidStoredTemplateName) {
        _ = try await store.loadTemplates()
    }

    try mutatedDocument { $0[1]["id"] = $0[0]["id"] }
        .write(to: templatesURL, options: .atomic)
    await #expect(throws: CallContextTemplateStoreError.duplicateStoredTemplateID) {
        _ = try await store.loadTemplates()
    }

    try mutatedDocument { $0[1]["name"] = "FIRST" }
        .write(to: templatesURL, options: .atomic)
    await #expect(throws: CallContextTemplateStoreError.duplicateStoredTemplateName) {
        _ = try await store.loadTemplates()
    }

    try mutatedDocument { templates in
        templates = Array(
            repeating: templates[0],
            count: CallContextTemplateStore.maximumTemplateCount + 1
        )
    }.write(to: templatesURL, options: .atomic)
    do {
        _ = try await store.loadTemplates()
        Issue.record("Oversized template arrays must fail during bounded decoding")
    } catch {
        #expect(error is DecodingError)
    }

    try mutatedDocument {
        var context = try #require($0[0]["context"] as? [String: Any])
        context["participantNames"] = Array(
            repeating: "",
            count: CallContext.maximumEntryCount + 1
        )
        $0[0]["context"] = context
    }.write(to: templatesURL, options: .atomic)
    do {
        _ = try await store.loadTemplates()
        Issue.record("Oversized context arrays must fail during bounded decoding")
    } catch {
        #expect(error is DecodingError)
    }
}

@Test func everyExportFormatOmitsAppliedCallContext() throws {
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

    for format in TranscriptExportFormat.allCases {
        let payload = try DefaultTranscriptExporter().makePayload(
            format: format,
            session: session,
            editedText: "Exported transcript"
        )
        let exported = try #require(String(data: payload.data, encoding: .utf8))

        #expect(!exported.contains("appliedCallContext"))
        #expect(!exported.contains("Private Person"))
        #expect(!exported.contains("Private instruction"))
    }
}

@Test func deletionConfirmationDisclosesAttachedContextRemoval() {
    let summary = LibraryDeletionSummary(sessionCount: 1, recoveryCount: 1, contextCount: 2)
    #expect(summary.confirmationMessage.contains("call context attached to 2 items"))
}

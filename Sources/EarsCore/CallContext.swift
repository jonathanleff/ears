import Foundation

private func caseInsensitiveKey(_ value: String) -> String {
    value.folding(options: [.caseInsensitive], locale: Locale(identifier: "en_US_POSIX"))
}

public struct CallContext: Codable, Hashable, Sendable {
    public static let currentSchemaVersion = 1
    public static let maximumEntryCount = 128
    public static let maximumEntryUnicodeScalarCount = 128
    public static let maximumStructuredTextUnicodeScalarCount = 8_000
    public static let maximumListTextUnicodeScalarCount = 65_536

    public private(set) var schemaVersion: Int
    public var participantNames: [String]
    public var vocabulary: [String]
    public var meetingPurpose: String
    public var desiredOutcomes: String
    public var instructions: String

    public init(
        participantNames: [String] = [],
        vocabulary: [String] = [],
        meetingPurpose: String = "",
        desiredOutcomes: String = "",
        instructions: String = ""
    ) {
        schemaVersion = Self.currentSchemaVersion
        self.participantNames = participantNames
        self.vocabulary = vocabulary
        self.meetingPurpose = meetingPurpose
        self.desiredOutcomes = desiredOutcomes
        self.instructions = instructions
    }

    public var normalized: CallContext {
        CallContext(
            participantNames: Self.normalizedEntries(participantNames),
            vocabulary: Self.normalizedEntries(vocabulary),
            meetingPurpose: Self.normalizedStructuredText(meetingPurpose),
            desiredOutcomes: Self.normalizedStructuredText(desiredOutcomes),
            instructions: Self.normalizedStructuredText(instructions)
        )
    }

    public var isEmpty: Bool {
        let value = normalized
        return value.participantNames.isEmpty
            && value.vocabulary.isEmpty
            && value.meetingPurpose.isEmpty
            && value.desiredOutcomes.isEmpty
            && value.instructions.isEmpty
    }

    /// Text intentionally limited to the two fields allowed to influence Whisper decoding.
    public var transcriptionPrompt: String? {
        let value = normalized
        let parts = value.participantNames + value.vocabulary
        return parts.isEmpty ? nil : parts.joined(separator: ", ")
    }

    public var summary: String {
        let value = normalized
        if !value.meetingPurpose.isEmpty { return value.meetingPurpose }
        if let first = value.participantNames.first {
            let remainder = value.participantNames.count - 1
            return remainder == 0 ? first : "\(first) + \(remainder)"
        }
        if let first = value.vocabulary.first {
            let remainder = value.vocabulary.count - 1
            return remainder == 0 ? first : "\(first) + \(remainder) terms"
        }
        if !value.desiredOutcomes.isEmpty { return value.desiredOutcomes }
        if !value.instructions.isEmpty { return "Custom instructions" }
        return "None"
    }

    public static func entries(from text: String) -> [String] {
        let entries = bounded(text, maximumUnicodeScalarCount: maximumListTextUnicodeScalarCount)
            .split(whereSeparator: { $0 == "\n" || $0 == "," })
            .map(String.init)
        return normalizedEntries(entries)
    }

    private static func normalizedEntries(_ entries: [String]) -> [String] {
        var seen: Set<String> = []
        var normalized: [String] = []
        for entry in entries {
            guard normalized.count < maximumEntryCount else { break }
            let cleaned = bounded(
                entry,
                maximumUnicodeScalarCount: maximumListTextUnicodeScalarCount
            ).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !cleaned.isEmpty else { continue }
            let boundedEntry = bounded(
                cleaned,
                maximumUnicodeScalarCount: maximumEntryUnicodeScalarCount
            )
            let key = caseInsensitiveKey(boundedEntry)
            guard seen.insert(key).inserted else { continue }
            normalized.append(boundedEntry)
        }
        return normalized
    }

    private static func normalizedStructuredText(_ text: String) -> String {
        let cleaned = bounded(
            text,
            maximumUnicodeScalarCount: maximumListTextUnicodeScalarCount
        ).trimmingCharacters(in: .whitespacesAndNewlines)
        return String(cleaned.unicodeScalars.prefix(maximumStructuredTextUnicodeScalarCount))
    }

    private static func bounded(_ text: String, maximumUnicodeScalarCount: Int) -> String {
        String(text.unicodeScalars.prefix(maximumUnicodeScalarCount))
    }

    private enum CodingKeys: String, CodingKey {
        case schemaVersion
        case participantNames
        case vocabulary
        case meetingPurpose
        case desiredOutcomes
        case instructions
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let decodedVersion = try container.decodeIfPresent(Int.self, forKey: .schemaVersion) ?? 1
        self = CallContext(
            participantNames: try Self.decodeBoundedEntries(
                from: container,
                forKey: .participantNames
            ),
            vocabulary: try Self.decodeBoundedEntries(
                from: container,
                forKey: .vocabulary
            ),
            meetingPurpose: try container.decodeIfPresent(String.self, forKey: .meetingPurpose) ?? "",
            desiredOutcomes: try container.decodeIfPresent(String.self, forKey: .desiredOutcomes) ?? "",
            instructions: try container.decodeIfPresent(String.self, forKey: .instructions) ?? ""
        ).normalized
        schemaVersion = decodedVersion
    }

    private static func decodeBoundedEntries(
        from container: KeyedDecodingContainer<CodingKeys>,
        forKey key: CodingKeys
    ) throws -> [String] {
        guard container.contains(key) else { return [] }
        var values = try container.nestedUnkeyedContainer(forKey: key)
        var entries: [String] = []
        while !values.isAtEnd {
            guard entries.count < maximumEntryCount else {
                throw DecodingError.dataCorruptedError(
                    in: values,
                    debugDescription: "Call context lists cannot exceed \(maximumEntryCount) stored entries."
                )
            }
            entries.append(try values.decode(String.self))
        }
        return entries
    }

    public func encode(to encoder: Encoder) throws {
        let value = normalized
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(schemaVersion, forKey: .schemaVersion)
        try container.encode(value.participantNames, forKey: .participantNames)
        try container.encode(value.vocabulary, forKey: .vocabulary)
        try container.encode(value.meetingPurpose, forKey: .meetingPurpose)
        try container.encode(value.desiredOutcomes, forKey: .desiredOutcomes)
        try container.encode(value.instructions, forKey: .instructions)
    }
}

public struct CallContextTemplate: Identifiable, Codable, Hashable, Sendable {
    public static let currentSchemaVersion = 1
    public static let maximumNameUnicodeScalarCount = 128

    public private(set) var schemaVersion: Int
    public let id: UUID
    public var name: String
    public let createdAt: Date
    public var updatedAt: Date
    public var context: CallContext

    public init(
        id: UUID = UUID(),
        name: String,
        createdAt: Date = Date(),
        updatedAt: Date = Date(),
        context: CallContext
    ) {
        schemaVersion = Self.currentSchemaVersion
        self.id = id
        self.name = name
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.context = context.normalized
    }
}

public struct AppliedCallContext: Codable, Hashable, Sendable {
    public static let currentSchemaVersion = 1

    public struct Source: Codable, Hashable, Sendable {
        public enum Kind: String, Codable, Hashable, Sendable {
            case oneSession
            case savedTemplate
        }

        public let kind: Kind
        public let templateID: UUID?
        public let templateName: String?

        public static let oneSession = Source(kind: .oneSession, templateID: nil, templateName: nil)

        public static func savedTemplate(id: UUID, name: String) -> Source {
            Source(kind: .savedTemplate, templateID: id, templateName: name)
        }
    }

    public private(set) var schemaVersion: Int
    public let context: CallContext
    public let appliedAt: Date
    public let source: Source

    public init(context: CallContext, appliedAt: Date = Date(), source: Source) {
        schemaVersion = Self.currentSchemaVersion
        self.context = context.normalized
        self.appliedAt = appliedAt
        self.source = source
    }

    private enum CodingKeys: String, CodingKey {
        case schemaVersion
        case context
        case appliedAt
        case source
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let decodedVersion = try container.decodeIfPresent(Int.self, forKey: .schemaVersion) ?? 1
        guard decodedVersion == Self.currentSchemaVersion else {
            throw DecodingError.dataCorruptedError(
                forKey: .schemaVersion,
                in: container,
                debugDescription: "Applied call context schema version \(decodedVersion) is not supported."
            )
        }
        let decodedContext = try container.decode(CallContext.self, forKey: .context)
        guard decodedContext.schemaVersion == CallContext.currentSchemaVersion else {
            throw DecodingError.dataCorruptedError(
                forKey: .context,
                in: container,
                debugDescription: "Nested call context schema version \(decodedContext.schemaVersion) is not supported."
            )
        }
        schemaVersion = decodedVersion
        context = decodedContext
        appliedAt = try container.decode(Date.self, forKey: .appliedAt)
        source = try container.decode(Source.self, forKey: .source)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(schemaVersion, forKey: .schemaVersion)
        try container.encode(context, forKey: .context)
        try container.encode(appliedAt, forKey: .appliedAt)
        try container.encode(source, forKey: .source)
    }
}

public enum CallContextTemplateStoreError: LocalizedError, Equatable {
    case emptyName
    case nameTooLong
    case duplicateName
    case templateLimitReached
    case documentTooLarge
    case unsupportedSchemaVersion(Int)
    case unsupportedTemplateSchemaVersion(Int)
    case unsupportedContextSchemaVersion(Int)
    case invalidStoredTemplateName
    case duplicateStoredTemplateName
    case duplicateStoredTemplateID
    case notFound(UUID)

    public var errorDescription: String? {
        switch self {
        case .emptyName: "A template name cannot be empty."
        case .nameTooLong: "A template name cannot exceed 128 Unicode scalar values."
        case .duplicateName: "Template names must be unique."
        case .templateLimitReached: "You can save up to 100 call context templates."
        case .documentTooLarge: "Saved call context templates exceed the 16 MB storage limit."
        case let .unsupportedSchemaVersion(version):
            "Call context template schema version \(version) is not supported."
        case let .unsupportedTemplateSchemaVersion(version):
            "Call context template item schema version \(version) is not supported."
        case let .unsupportedContextSchemaVersion(version):
            "Call context schema version \(version) is not supported."
        case .invalidStoredTemplateName: "A stored template has an invalid name."
        case .duplicateStoredTemplateName: "Stored template names must be unique."
        case .duplicateStoredTemplateID: "Stored template identifiers must be unique."
        case let .notFound(id): "Template \(id.uuidString) was not found."
        }
    }
}

public actor CallContextTemplateStore {
    private static let currentDocumentSchemaVersion = 1
    public static let maximumTemplateCount = 100
    public static let maximumDocumentByteCount = 16 * 1_024 * 1_024

    private struct Document: Codable {
        var schemaVersion: Int
        var templates: [CallContextTemplate]

        private enum CodingKeys: String, CodingKey {
            case schemaVersion
            case templates
        }

        init(schemaVersion: Int, templates: [CallContextTemplate]) {
            self.schemaVersion = schemaVersion
            self.templates = templates
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            schemaVersion = try container.decode(Int.self, forKey: .schemaVersion)
            var storedTemplates = try container.nestedUnkeyedContainer(forKey: .templates)
            var decodedTemplates: [CallContextTemplate] = []
            while !storedTemplates.isAtEnd {
                guard decodedTemplates.count < CallContextTemplateStore.maximumTemplateCount else {
                    throw DecodingError.dataCorruptedError(
                        in: storedTemplates,
                        debugDescription: "Template documents cannot exceed \(CallContextTemplateStore.maximumTemplateCount) entries."
                    )
                }
                decodedTemplates.append(try storedTemplates.decode(CallContextTemplate.self))
            }
            templates = decodedTemplates
        }

        func encode(to encoder: Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(schemaVersion, forKey: .schemaVersion)
            try container.encode(templates, forKey: .templates)
        }
    }

    public let directoryURL: URL
    public let templatesURL: URL

    public init(baseURL: URL? = nil) {
        let root = baseURL ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Ears", isDirectory: true)
        directoryURL = root.appendingPathComponent("CallContext", isDirectory: true)
        templatesURL = directoryURL.appendingPathComponent("templates.json")
    }

    public func loadTemplates() throws -> [CallContextTemplate] {
        guard FileManager.default.fileExists(atPath: templatesURL.path) else { return [] }
        let file = try FileHandle(forReadingFrom: templatesURL)
        defer { try? file.close() }
        let data = try file.read(upToCount: Self.maximumDocumentByteCount + 1) ?? Data()
        guard data.count <= Self.maximumDocumentByteCount else {
            throw CallContextTemplateStoreError.documentTooLarge
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        let document = try decoder.decode(Document.self, from: data)
        guard document.schemaVersion == Self.currentDocumentSchemaVersion else {
            throw CallContextTemplateStoreError.unsupportedSchemaVersion(document.schemaVersion)
        }
        let templates = document.templates
        guard templates.count <= Self.maximumTemplateCount else {
            throw CallContextTemplateStoreError.templateLimitReached
        }
        try validateStoredTemplates(templates)
        return templates.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    @discardableResult
    public func save(_ template: CallContextTemplate) throws -> CallContextTemplate {
        var templates = try loadTemplates()
        let cleanedName = template.name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanedName.isEmpty else { throw CallContextTemplateStoreError.emptyName }
        guard cleanedName.unicodeScalars.count <= CallContextTemplate.maximumNameUnicodeScalarCount else {
            throw CallContextTemplateStoreError.nameTooLong
        }
        let cleanedNameKey = caseInsensitiveKey(cleanedName)
        guard !templates.contains(where: {
            $0.id != template.id && caseInsensitiveKey($0.name) == cleanedNameKey
        }) else { throw CallContextTemplateStoreError.duplicateName }

        var saved = template
        saved.name = cleanedName
        saved.context = saved.context.normalized
        saved.updatedAt = Date()
        if let index = templates.firstIndex(where: { $0.id == saved.id }) {
            templates[index] = saved
        } else {
            guard templates.count < Self.maximumTemplateCount else {
                throw CallContextTemplateStoreError.templateLimitReached
            }
            templates.append(saved)
        }
        try write(templates)
        return saved
    }

    public func delete(id: UUID) throws {
        var templates = try loadTemplates()
        guard let index = templates.firstIndex(where: { $0.id == id }) else {
            throw CallContextTemplateStoreError.notFound(id)
        }
        templates.remove(at: index)
        try write(templates)
    }

    public func quarantineUnreadableDocument() throws -> URL? {
        guard FileManager.default.fileExists(atPath: templatesURL.path) else { return nil }
        let quarantineURL = directoryURL.appendingPathComponent(
            "templates-unreadable-\(UUID().uuidString).json"
        )
        try FileManager.default.moveItem(at: templatesURL, to: quarantineURL)
        return quarantineURL
    }

    private func validateStoredTemplates(_ templates: [CallContextTemplate]) throws {
        var ids: Set<UUID> = []
        var names: Set<String> = []
        for template in templates {
            guard template.schemaVersion == CallContextTemplate.currentSchemaVersion else {
                throw CallContextTemplateStoreError.unsupportedTemplateSchemaVersion(
                    template.schemaVersion
                )
            }
            guard template.context.schemaVersion == CallContext.currentSchemaVersion else {
                throw CallContextTemplateStoreError.unsupportedContextSchemaVersion(
                    template.context.schemaVersion
                )
            }
            let cleanedName = template.name.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !cleanedName.isEmpty,
                  cleanedName == template.name,
                  cleanedName.unicodeScalars.count <= CallContextTemplate.maximumNameUnicodeScalarCount else {
                throw CallContextTemplateStoreError.invalidStoredTemplateName
            }
            guard ids.insert(template.id).inserted else {
                throw CallContextTemplateStoreError.duplicateStoredTemplateID
            }
            guard names.insert(caseInsensitiveKey(cleanedName)).inserted else {
                throw CallContextTemplateStoreError.duplicateStoredTemplateName
            }
        }
    }

    private func write(_ templates: [CallContextTemplate]) throws {
        try FileManager.default.createDirectory(at: directoryURL, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .secondsSince1970
        let document = Document(
            schemaVersion: Self.currentDocumentSchemaVersion,
            templates: templates
        )
        let data = try encoder.encode(document)
        guard data.count <= Self.maximumDocumentByteCount else {
            throw CallContextTemplateStoreError.documentTooLarge
        }
        try data.write(to: templatesURL, options: .atomic)
    }
}

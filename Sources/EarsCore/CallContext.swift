import Foundation

public struct CallContext: Codable, Hashable, Sendable {
    public static let currentSchemaVersion = 1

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
            meetingPurpose: meetingPurpose.trimmingCharacters(in: .whitespacesAndNewlines),
            desiredOutcomes: desiredOutcomes.trimmingCharacters(in: .whitespacesAndNewlines),
            instructions: instructions.trimmingCharacters(in: .whitespacesAndNewlines)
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
        text.split(whereSeparator: { $0 == "\n" || $0 == "," }).map(String.init)
    }

    private static func normalizedEntries(_ entries: [String]) -> [String] {
        var seen: Set<String> = []
        return entries.compactMap { entry in
            let cleaned = entry.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !cleaned.isEmpty else { return nil }
            let key = cleaned.lowercased()
            guard seen.insert(key).inserted else { return nil }
            return cleaned
        }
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
        schemaVersion = try container.decodeIfPresent(Int.self, forKey: .schemaVersion) ?? 1
        participantNames = try container.decodeIfPresent([String].self, forKey: .participantNames) ?? []
        vocabulary = try container.decodeIfPresent([String].self, forKey: .vocabulary) ?? []
        meetingPurpose = try container.decodeIfPresent(String.self, forKey: .meetingPurpose) ?? ""
        desiredOutcomes = try container.decodeIfPresent(String.self, forKey: .desiredOutcomes) ?? ""
        instructions = try container.decodeIfPresent(String.self, forKey: .instructions) ?? ""
    }
}

public struct CallContextTemplate: Identifiable, Codable, Hashable, Sendable {
    public static let currentSchemaVersion = 1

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
}

public enum CallContextTemplateStoreError: LocalizedError, Equatable {
    case emptyName
    case duplicateName
    case notFound(UUID)

    public var errorDescription: String? {
        switch self {
        case .emptyName: "A template name cannot be empty."
        case .duplicateName: "Template names must be unique."
        case let .notFound(id): "Template \(id.uuidString) was not found."
        }
    }
}

public actor CallContextTemplateStore {
    private struct Document: Codable {
        var schemaVersion: Int
        var templates: [CallContextTemplate]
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
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        return try decoder.decode(Document.self, from: Data(contentsOf: templatesURL)).templates
            .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    @discardableResult
    public func save(_ template: CallContextTemplate) throws -> CallContextTemplate {
        var templates = try loadTemplates()
        let cleanedName = template.name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanedName.isEmpty else { throw CallContextTemplateStoreError.emptyName }
        guard !templates.contains(where: {
            $0.id != template.id && $0.name.caseInsensitiveCompare(cleanedName) == .orderedSame
        }) else { throw CallContextTemplateStoreError.duplicateName }

        var saved = template
        saved.name = cleanedName
        saved.context = saved.context.normalized
        saved.updatedAt = Date()
        if let index = templates.firstIndex(where: { $0.id == saved.id }) {
            templates[index] = saved
        } else {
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

    private func write(_ templates: [CallContextTemplate]) throws {
        try FileManager.default.createDirectory(at: directoryURL, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .secondsSince1970
        let document = Document(schemaVersion: 1, templates: templates)
        try encoder.encode(document).write(to: templatesURL, options: .atomic)
    }
}

import Foundation

public enum TranscriptExportFormat: String, CaseIterable, Sendable {
    case plainText
    case markdown
    case structuredJSON
    case googleDoc

    public var displayName: String {
        switch self {
        case .plainText: "Plain Text"
        case .markdown: "Markdown"
        case .structuredJSON: "Structured JSON"
        case .googleDoc: "Google Docs"
        }
    }
}

public struct TranscriptExportPayload: Equatable, Sendable {
    public let data: Data
    public let contentType: String
    public let suggestedFilename: String

    public init(data: Data, contentType: String, suggestedFilename: String) {
        self.data = data
        self.contentType = contentType
        self.suggestedFilename = suggestedFilename
    }
}

public protocol TranscriptExporting: Sendable {
    func makePayload(
        format: TranscriptExportFormat,
        session: TranscriptSession,
        editedText: String
    ) throws -> TranscriptExportPayload
}

public struct TranscriptExportDocument: Codable, Equatable, Sendable {
    public struct SessionMetadata: Codable, Equatable, Sendable {
        public let id: UUID
        public let title: String
        public let startedAt: Date
        public let endedAt: Date?
        public let status: SessionStatus
    }

    public let schemaVersion: Int
    public let session: SessionMetadata
    public let editedText: String
    public let segments: [TranscriptSegment]
}

public struct DefaultTranscriptExporter: TranscriptExporting {
    public init() {}

    public func makePayload(
        format: TranscriptExportFormat,
        session: TranscriptSession,
        editedText: String
    ) throws -> TranscriptExportPayload {
        let title = displayTitle(for: session)
        let stem = ExportFilenameSanitizer.sanitize(title)

        switch format {
        case .plainText:
            return TranscriptExportPayload(
                data: Data(editedText.utf8),
                contentType: "text/plain; charset=utf-8",
                suggestedFilename: "\(stem).txt"
            )
        case .markdown:
            let markdown = markdownDocument(title: title, session: session, editedText: editedText)
            return TranscriptExportPayload(
                data: Data(markdown.utf8),
                contentType: "text/markdown; charset=utf-8",
                suggestedFilename: "\(stem).md"
            )
        case .structuredJSON:
            let document = TranscriptExportDocument(
                schemaVersion: 1,
                session: .init(
                    id: session.id,
                    title: title,
                    startedAt: session.startedAt,
                    endedAt: session.endedAt,
                    status: session.status
                ),
                editedText: editedText,
                segments: session.segments
            )
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .secondsSince1970
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
            return TranscriptExportPayload(
                data: try encoder.encode(document),
                contentType: "application/json; charset=utf-8",
                suggestedFilename: "\(stem).json"
            )
        case .googleDoc:
            return TranscriptExportPayload(
                data: Data(editedText.utf8),
                contentType: "text/plain; charset=utf-8",
                suggestedFilename: title
            )
        }
    }

    private func displayTitle(for session: TranscriptSession) -> String {
        let title = session.title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return title.isEmpty ? "Session" : title
    }

    private func markdownDocument(title: String, session: TranscriptSession, editedText: String) -> String {
        var metadata = ["- Started: \(iso8601(session.startedAt))"]
        if let endedAt = session.endedAt {
            metadata.append("- Ended: \(iso8601(endedAt))")
        }
        return "# \(title)\n\n\(metadata.joined(separator: "\n"))\n\n## Transcript\n\n\(editedText)"
    }

    private func iso8601(_ date: Date) -> String {
        ISO8601DateFormatter().string(from: date)
    }
}

public enum ExportFilenameSanitizer {
    public static func sanitize(_ title: String) -> String {
        let forbidden = CharacterSet(charactersIn: "/\\:*?\"<>|")
        let scalars = title.unicodeScalars.compactMap { scalar -> String? in
            if CharacterSet.controlCharacters.contains(scalar) { return nil }
            if forbidden.contains(scalar) { return "-" }
            return String(scalar)
        }
        var result = scalars.joined()
        while result.contains("--") { result = result.replacingOccurrences(of: "--", with: "-") }
        result = result.trimmingCharacters(in: CharacterSet(charactersIn: " .-\n\r\t"))
        if result.count > 80 { result = String(result.prefix(80)) }
        return result.isEmpty ? "Transcript" : result
    }
}

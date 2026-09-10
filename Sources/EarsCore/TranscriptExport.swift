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
        let stem = TranscriptFilename.prefixed(
            ExportFilenameSanitizer.sanitize(title),
            date: session.startedAt
        )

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
                suggestedFilename: TranscriptFilename.prefixed(title, date: session.startedAt)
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

public struct TranscriptFolderSync: Sendable {
    /// Where a session's Markdown copy ended up, plus the filename to remember so a
    /// later rename can move that same file instead of orphaning it.
    public struct WriteResult: Equatable, Sendable {
        public let url: URL
        public let filename: String

        public init(url: URL, filename: String) {
            self.url = url
            self.filename = filename
        }
    }

    private let exporter: any TranscriptExporting

    public init(exporter: any TranscriptExporting = DefaultTranscriptExporter()) {
        self.exporter = exporter
    }

    /// - Parameters:
    ///   - previousFilename: the name last written for this session, so a retitled
    ///     session moves its existing file rather than leaving a stale copy behind.
    ///   - reservedFilenames: names owned by other sessions, which this write must not take.
    @discardableResult
    public func write(
        session: TranscriptSession,
        editedText: String,
        to folderURL: URL,
        previousFilename: String? = nil,
        reservedFilenames: Set<String> = []
    ) throws -> WriteResult {
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: folderURL.path, isDirectory: &isDirectory),
              isDirectory.boolValue else {
            throw TranscriptFolderSyncError.folderUnavailable(folderURL.path)
        }
        let payload = try exporter.makePayload(
            format: .markdown,
            session: session,
            editedText: editedText
        )
        let existing = existingFilename(
            for: session,
            in: folderURL,
            previousFilename: previousFilename
        )
        let filename = availableFilename(
            base: TranscriptFilename.syncStem(for: session),
            in: folderURL,
            ownedBySession: existing,
            reservedFilenames: reservedFilenames
        )
        let destination = folderURL.appendingPathComponent(filename)
        // Move before writing so Google Drive for desktop sees a rename and keeps the
        // file's identity and version history instead of a delete plus a new upload.
        if let existing, existing != filename {
            let source = folderURL.appendingPathComponent(existing)
            try? FileManager.default.removeItem(at: destination)
            try? FileManager.default.moveItem(at: source, to: destination)
        }
        try payload.data.write(to: destination, options: .atomic)
        return WriteResult(url: destination, filename: filename)
    }

    /// The session's current file: the remembered name when it is still on disk,
    /// otherwise a legacy id-keyed name left by an earlier version of Ears.
    private func existingFilename(
        for session: TranscriptSession,
        in folderURL: URL,
        previousFilename: String?
    ) -> String? {
        let candidates = [previousFilename].compactMap { $0 }
            + TranscriptFilename.legacySyncFilenames(for: session)
        return candidates.first {
            FileManager.default.fileExists(atPath: folderURL.appendingPathComponent($0).path)
        }
    }

    /// `base.md`, or `base 2.md`, `base 3.md`… when another session already holds the name.
    private func availableFilename(
        base: String,
        in folderURL: URL,
        ownedBySession: String?,
        reservedFilenames: Set<String>
    ) -> String {
        var suffix = 1
        while true {
            let candidate = suffix == 1 ? "\(base).md" : "\(base) \(suffix).md"
            if candidate == ownedBySession { return candidate }
            let taken = reservedFilenames.contains(candidate)
                || FileManager.default.fileExists(atPath: folderURL.appendingPathComponent(candidate).path)
            if !taken { return candidate }
            suffix += 1
        }
    }
}

public enum TranscriptFolderSyncError: LocalizedError, Equatable {
    case folderUnavailable(String)

    public var errorDescription: String? {
        switch self {
        case let .folderUnavailable(path):
            "The transcript sync folder is unavailable: \(path)"
        }
    }
}

public enum TranscriptFilename {
    /// Prefixes a transcript name with the session's start date in ISO `YYYY-MM-DD`
    /// form so exports and synced files sort chronologically.
    public static func prefixed(_ name: String, date: Date) -> String {
        "\(isoDay(date)) \(name)"
    }

    /// Date-prefixed, filesystem-safe stem for a session's synced Markdown copy.
    public static func syncStem(for session: TranscriptSession) -> String {
        let title = session.title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let stem = ExportFilenameSanitizer.sanitize(title.isEmpty ? "Session" : title)
        // Generated titles already open with the session date; don't repeat it.
        guard !stem.hasPrefix(isoDay(session.startedAt)) else { return stem }
        return prefixed(stem, date: session.startedAt)
    }

    /// Id-keyed names written before synced copies followed the transcript title.
    public static func legacySyncFilenames(for session: TranscriptSession) -> [String] {
        let stem = "Transcript [\(session.id.uuidString.lowercased())]"
        return [prefixed(stem, date: session.startedAt) + ".md", stem + ".md"]
    }

    /// `YYYY-MM-DD HH:mm` in local time. The 24-hour clock keeps names from the same
    /// day in chronological order when sorted alphabetically.
    public static func isoMinute(_ date: Date) -> String {
        date.formatted(
            Date.VerbatimFormatStyle(
                format: """
                \(year: .defaultDigits)-\(month: .twoDigits)-\(day: .twoDigits) \
                \(hour: .twoDigits(clock: .twentyFourHour, hourCycle: .zeroBased)):\(minute: .twoDigits)
                """,
                timeZone: .current,
                calendar: .current
            )
        )
    }

    public static func isoDay(_ date: Date) -> String {
        var formatter = Date.ISO8601FormatStyle(timeZone: .current)
        formatter = formatter.year().month().day().dateSeparator(.dash)
        return date.formatted(formatter)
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

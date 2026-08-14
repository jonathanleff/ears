import Foundation

public actor SessionStore {
    public let baseURL: URL
    public let sessionsURL: URL
    public let recoveryURL: URL

    public init(baseURL: URL? = nil) {
        let root = baseURL ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Ears", isDirectory: true)
        self.baseURL = root
        self.sessionsURL = root.appendingPathComponent("Sessions", isDirectory: true)
        self.recoveryURL = root.appendingPathComponent("Recovery", isDirectory: true)
    }

    public func prepareDirectories() throws {
        try FileManager.default.createDirectory(at: sessionsURL, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: recoveryURL, withIntermediateDirectories: true)
    }

    public func audioURLs(for id: UUID) throws -> (microphone: URL, system: URL) {
        try prepareDirectories()
        let directory = recoveryURL.appendingPathComponent(id.uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return (
            directory.appendingPathComponent("microphone.caf"),
            directory.appendingPathComponent("system.caf")
        )
    }

    public func writeRecovery(_ record: RecoveryRecord) throws {
        try prepareDirectories()
        let url = recoveryManifestURL(for: record.session.id)
        try atomicWrite(record, to: url)
    }

    public func save(_ session: TranscriptSession) throws {
        try prepareDirectories()
        let stem = session.id.uuidString
        try atomicWrite(session, to: sessionsURL.appendingPathComponent("\(stem).json"))
        let text = session.userEdits ?? TranscriptFormatter.format(session.segments)
        try atomicWrite(Data(text.utf8), to: sessionsURL.appendingPathComponent("\(stem).txt"))
    }

    public func loadSessions() throws -> [TranscriptSession] {
        try prepareDirectories()
        let urls = try FileManager.default.contentsOfDirectory(at: sessionsURL, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "json" }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        return urls.compactMap { try? decoder.decode(TranscriptSession.self, from: Data(contentsOf: $0)) }
            .sorted { $0.startedAt > $1.startedAt }
    }

    public func loadRecoveries(now: Date = Date()) throws -> [RecoveryRecord] {
        try prepareDirectories()
        try purgeExpiredRecoveries(now: now)
        let enumerator = FileManager.default.enumerator(at: recoveryURL, includingPropertiesForKeys: nil)
        var records: [RecoveryRecord] = []
        while let url = enumerator?.nextObject() as? URL {
            guard url.lastPathComponent == "recovery.json" else { continue }
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .secondsSince1970
            if let record = try? decoder.decode(RecoveryRecord.self, from: Data(contentsOf: url)) {
                records.append(record)
            }
        }
        return records.sorted { $0.updatedAt > $1.updatedAt }
    }

    public func removeRecovery(for id: UUID) throws {
        let directory = recoveryURL.appendingPathComponent(id.uuidString, isDirectory: true)
        if FileManager.default.fileExists(atPath: directory.path) {
            try FileManager.default.removeItem(at: directory)
        }
    }

    public func purgeExpiredRecoveries(now: Date = Date(), maxAge: TimeInterval = 86_400) throws {
        guard FileManager.default.fileExists(atPath: recoveryURL.path) else { return }
        let directories = try FileManager.default.contentsOfDirectory(
            at: recoveryURL,
            includingPropertiesForKeys: [.contentModificationDateKey],
            options: [.skipsHiddenFiles]
        )
        for directory in directories {
            let manifest = directory.appendingPathComponent("recovery.json")
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .secondsSince1970
            let recordDate = (try? decoder.decode(RecoveryRecord.self, from: Data(contentsOf: manifest)))?.updatedAt
            let values = try directory.resourceValues(forKeys: [.contentModificationDateKey])
            if let modified = recordDate ?? values.contentModificationDate, now.timeIntervalSince(modified) > maxAge {
                try FileManager.default.removeItem(at: directory)
            }
        }
    }

    private func recoveryManifestURL(for id: UUID) -> URL {
        recoveryURL.appendingPathComponent(id.uuidString, isDirectory: true)
            .appendingPathComponent("recovery.json")
    }

    private func atomicWrite<T: Encodable>(_ value: T, to url: URL) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .secondsSince1970
        try atomicWrite(encoder.encode(value), to: url)
    }

    private func atomicWrite(_ data: Data, to url: URL) throws {
        try data.write(to: url, options: .atomic)
    }
}

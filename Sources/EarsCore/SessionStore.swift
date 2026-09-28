import AVFoundation
import Foundation

public enum SessionStoreError: LocalizedError, Equatable {
    case sessionNotFound(UUID)
    case emptyTitle
    case emptySpeakerName
    case duplicateSpeakerName
    case reservedSpeakerName
    case cannotMergeSpeakerIntoItself
    case speakerNotFound(String)
    case speakerMergeCannotBeUndone

    public var errorDescription: String? {
        switch self {
        case let .sessionNotFound(id): "Session \(id.uuidString) was not found."
        case .emptyTitle: "A session title cannot be empty."
        case .emptySpeakerName: "A speaker name cannot be empty."
        case .duplicateSpeakerName: "Speaker names must be unique within a session."
        case .reservedSpeakerName: "Me is reserved for the microphone speaker."
        case .cannotMergeSpeakerIntoItself: "A speaker cannot be merged into itself."
        case let .speakerNotFound(id): "Speaker \(id) is not in this session."
        case .speakerMergeCannotBeUndone: "The speakers have changed since they were merged."
        }
    }
}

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

    public nonisolated static func isReservedSpeakerName(_ name: String) -> Bool {
        name.trimmingCharacters(in: .whitespacesAndNewlines)
            .caseInsensitiveCompare("Me") == .orderedSame
    }

    /// "Me" is reserved for the microphone. An automatic session's microphone
    /// speakers may take it: the sole voice already is that person, and when
    /// several people shared the microphone one of them is. Duplicate-name
    /// checks keep it to one speaker per session.
    public nonisolated static func isReservedSpeakerName(_ name: String, for speakerID: String) -> Bool {
        speakerID != SpeakerIDRegistry.meSpeakerID
            && !speakerID.hasPrefix("\(SpeakerIDRegistry.roomPrefix)-")
            && isReservedSpeakerName(name)
    }

    /// Labels that unassigned lines also show. A speaker whose current name is
    /// one of these is renamed line by line, so the unassigned lines keep theirs.
    public nonisolated static func sharesFallbackLabel(_ name: String) -> Bool {
        [AudioSource.me.displayName, AudioSource.others.displayName, "Speaker", "Unknown Speaker"]
            .contains { $0.caseInsensitiveCompare(name) == .orderedSame }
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

    @discardableResult
    public func updateRecoveryCoaching(
        id: UUID,
        coaching: CoachingRecord?
    ) throws -> RecoveryRecord? {
        let url = recoveryManifestURL(for: id)
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        var record = try decoder.decode(RecoveryRecord.self, from: Data(contentsOf: url))
        record.session.coaching = coaching
        try atomicWrite(record, to: url)
        return record
    }

    @discardableResult
    public func updateCoachingEverywhere(id: UUID, coaching: CoachingRecord?) throws -> Bool {
        var updated = false
        if try updateRecoveryCoaching(id: id, coaching: coaching) != nil {
            updated = true
        }
        if var existing = try session(id: id) {
            existing.coaching = coaching
            try save(existing)
            updated = true
        }
        return updated
    }

    public func save(_ session: TranscriptSession) throws {
        try prepareDirectories()
        var savedSession = session
        if savedSession.title?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty != false {
            let dateText = TranscriptFilename.isoMinute(savedSession.startedAt)
            savedSession.title = SessionTitleGenerator.generate(for: savedSession, dateText: dateText)
        }
        let stem = savedSession.id.uuidString
        let jsonURL = sessionsURL.appendingPathComponent("\(stem).json")
        let textURL = sessionsURL.appendingPathComponent("\(stem).txt")
        let previousJSON = try? Data(contentsOf: jsonURL)
        let text = savedSession.userEdits ?? TranscriptFormatter.format(savedSession)
        do {
            try atomicWrite(savedSession, to: jsonURL)
            try atomicWrite(Data(text.utf8), to: textURL)
        } catch {
            if let previousJSON {
                try? atomicWrite(previousJSON, to: jsonURL)
            } else {
                try? FileManager.default.removeItem(at: jsonURL)
            }
            throw error
        }
    }

    public func session(id: UUID) throws -> TranscriptSession? {
        let url = sessionsURL.appendingPathComponent("\(id.uuidString).json")
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        return try decoder.decode(TranscriptSession.self, from: Data(contentsOf: url))
    }

    public func saveDiagnostics(_ diagnostics: [SegmentDiagnostics], for id: UUID) throws {
        try prepareDirectories()
        try atomicWrite(diagnostics, to: diagnosticsURL(for: id))
    }

    public func saveCaptureDiagnostics(_ diagnostics: [AudioCaptureDiagnosticEvent], for id: UUID) throws {
        try prepareDirectories()
        try atomicWrite(diagnostics, to: captureDiagnosticsURL(for: id))
    }

    public func captureDiagnostics(for id: UUID) throws -> [AudioCaptureDiagnosticEvent]? {
        let url = captureDiagnosticsURL(for: id)
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        return try decoder.decode([AudioCaptureDiagnosticEvent].self, from: Data(contentsOf: url))
    }

    public func diagnostics(for id: UUID) throws -> [SegmentDiagnostics]? {
        let url = diagnosticsURL(for: id)
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        return try decoder.decode([SegmentDiagnostics].self, from: Data(contentsOf: url))
    }

    public func saveDiarizationDiagnostics(_ report: DiarizationDiagnosticReport, for id: UUID) throws {
        try prepareDirectories()
        try atomicWrite(report, to: diarizationDiagnosticsURL(for: id))
    }

    public func diarizationDiagnostics(for id: UUID) throws -> DiarizationDiagnosticReport? {
        let url = diarizationDiagnosticsURL(for: id)
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        return try JSONDecoder().decode(DiarizationDiagnosticReport.self, from: Data(contentsOf: url))
    }

    public func retainedSystemAudioURL(for id: UUID) -> URL {
        sessionsURL.appendingPathComponent("\(id.uuidString).diarization.caf")
    }

    @discardableResult
    public func renameSession(id: UUID, title: String) throws -> TranscriptSession {
        let cleanedTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanedTitle.isEmpty else { throw SessionStoreError.emptyTitle }
        guard var existing = try session(id: id) else { throw SessionStoreError.sessionNotFound(id) }
        existing.title = cleanedTitle
        try save(existing)
        return existing
    }

    @discardableResult
    public func updateTranscript(id: UUID, userEdits: String) throws -> TranscriptSession {
        guard var existing = try session(id: id) else { throw SessionStoreError.sessionNotFound(id) }
        existing.userEdits = userEdits
        try save(existing)
        return existing
    }

    @discardableResult
    public func updateCoaching(id: UUID, coaching: CoachingRecord) throws -> TranscriptSession {
        guard var existing = try session(id: id) else { throw SessionStoreError.sessionNotFound(id) }
        existing.coaching = coaching
        try save(existing)
        return existing
    }

    @discardableResult
    public func clearCoaching(id: UUID) throws -> TranscriptSession {
        guard var existing = try session(id: id) else { throw SessionStoreError.sessionNotFound(id) }
        existing.coaching = nil
        try save(existing)
        return existing
    }

    @discardableResult
    public func setDiarizationEnabled(
        _ enabled: Bool,
        for id: UUID,
        currentUserEdits: String? = nil
    ) throws -> TranscriptSession {
        guard var existing = try session(id: id) else { throw SessionStoreError.sessionNotFound(id) }
        guard existing.diarizationEnabled != enabled else { return existing }
        let currentTranscript = currentUserEdits ?? existing.userEdits ?? TranscriptFormatter.format(existing)
        existing.userEdits = TranscriptFormatter.settingDiarizationEnabled(
            enabled,
            in: currentTranscript,
            for: existing
        )
        existing.diarizationEnabled = enabled
        try save(existing)
        return existing
    }

    @discardableResult
    public func renameSpeaker(
        sessionID: UUID,
        speakerID: String,
        to name: String,
        currentUserEdits: String? = nil
    ) throws -> TranscriptSession {
        let cleanedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanedName.isEmpty else { throw SessionStoreError.emptySpeakerName }
        guard !Self.isReservedSpeakerName(cleanedName, for: speakerID) else {
            throw SessionStoreError.reservedSpeakerName
        }
        guard var existing = try session(id: sessionID) else { throw SessionStoreError.sessionNotFound(sessionID) }
        let collides = existing.speakerNames.contains { key, value in
            key != speakerID && value.caseInsensitiveCompare(cleanedName) == .orderedSame
        }
        guard !collides else { throw SessionStoreError.duplicateSpeakerName }

        let currentTranscript = currentUserEdits ?? existing.userEdits ?? TranscriptFormatter.format(existing)
        existing.userEdits = Self.relabelingSpeaker(speakerID, to: cleanedName, in: currentTranscript, for: existing)
        existing.speakerNames[speakerID] = cleanedName
        try save(existing)
        return existing
    }

    /// Folds one speaker into another: the source speaker's segments are
    /// reassigned to the target and their lines take the target's name, so
    /// the source speaker leaves the session. Body edits are kept.
    @discardableResult
    public func mergeSpeaker(
        sessionID: UUID,
        speakerID: String,
        into targetID: String,
        currentUserEdits: String? = nil
    ) throws -> TranscriptSession {
        guard speakerID != targetID else { throw SessionStoreError.cannotMergeSpeakerIntoItself }
        guard var existing = try session(id: sessionID) else { throw SessionStoreError.sessionNotFound(sessionID) }
        let assigned = Set(existing.segments.compactMap { $0.speakerAssignment?.speakerID })
        for id in [speakerID, targetID] where existing.speakerNames[id] == nil && !assigned.contains(id) {
            throw SessionStoreError.speakerNotFound(id)
        }

        let currentTranscript = currentUserEdits ?? existing.userEdits ?? TranscriptFormatter.format(existing)
        existing = existing.mergingSpeaker(speakerID, into: targetID, in: currentTranscript)
        try save(existing)
        return existing
    }

    /// Takes back a merge, while the session still has the merged speaker's
    /// segments and nobody has taken their name or ID since.
    @discardableResult
    public func unmergeSpeaker(
        sessionID: UUID,
        _ merge: SpeakerMerge,
        currentUserEdits: String? = nil
    ) throws -> TranscriptSession {
        guard var existing = try session(id: sessionID) else { throw SessionStoreError.sessionNotFound(sessionID) }
        let stillMerged = existing.segments.contains {
            merge.segmentIDs.contains($0.id) && $0.speakerAssignment?.speakerID == merge.targetID
        }
        let idTaken = existing.speakerNames[merge.speakerID] != nil
            || existing.segments.contains { $0.speakerAssignment?.speakerID == merge.speakerID }
        guard !idTaken, stillMerged || merge.segmentIDs.isEmpty else {
            throw SessionStoreError.speakerMergeCannotBeUndone
        }
        guard !existing.speakerNames.values.contains(where: {
            $0.caseInsensitiveCompare(merge.speakerName) == .orderedSame
        }) else {
            throw SessionStoreError.duplicateSpeakerName
        }
        let currentTranscript = currentUserEdits ?? existing.userEdits ?? TranscriptFormatter.format(existing)
        existing = existing.unmergingSpeaker(merge, in: currentTranscript)
        try save(existing)
        return existing
    }

    /// Rewrites one speaker's line labels to `newName`, as a rename or merge
    /// does. A speaker whose name unassigned lines also show, or whose labels
    /// are hidden, is relabeled line by line; otherwise every line showing the
    /// old name is, so lines whose timestamps the user edited follow too.
    public nonisolated static func relabelingSpeaker(
        _ speakerID: String,
        to newName: String,
        in transcript: String,
        for session: TranscriptSession
    ) -> String {
        let oldName = session.speakerNames[speakerID] ?? TranscriptFormatter.defaultSpeakerName(for: speakerID)
        if !session.diarizationEnabled || sharesFallbackLabel(oldName) {
            return TranscriptFormatter.renamingSpeaker(speakerID, to: newName, in: transcript, for: session)
        }
        return TranscriptFormatter.replacingSpeakerName(in: transcript, oldName: oldName, newName: newName)
    }

    public func loadSessions() throws -> [TranscriptSession] {
        try prepareDirectories()
        let urls = try FileManager.default.contentsOfDirectory(at: sessionsURL, includingPropertiesForKeys: nil)
            .filter {
                $0.pathExtension == "json"
                    && !$0.lastPathComponent.hasSuffix(".diagnostics.json")
                    && !$0.lastPathComponent.hasSuffix(".diarization.json")
                    && !$0.lastPathComponent.hasSuffix(".capture-diagnostics.json")
            }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        let decoded = urls.compactMap { try? decoder.decode(TranscriptSession.self, from: Data(contentsOf: $0)) }
        let deduplicated = Dictionary(decoded.map { ($0.id, $0) }, uniquingKeysWith: { lhs, rhs in
            lhs.startedAt >= rhs.startedAt ? lhs : rhs
        })
        return deduplicated.values
            .sorted { $0.startedAt > $1.startedAt }
    }

    public func loadRecoveries(
        now: Date = Date(),
        excluding excludedIDs: Set<UUID> = [],
        retainingAllCapturedAudioForCompletedSessions: Bool = false
    ) throws -> [RecoveryRecord] {
        try prepareDirectories()
        try purgeExpiredRecoveries(now: now, excluding: excludedIDs)
        let completedSessions = Dictionary(try loadSessions().map { ($0.id, $0) }, uniquingKeysWith: { lhs, _ in lhs })
        let enumerator = FileManager.default.enumerator(at: recoveryURL, includingPropertiesForKeys: nil)
        var records: [RecoveryRecord] = []
        while let url = enumerator?.nextObject() as? URL {
            guard url.lastPathComponent == "recovery.json" else { continue }
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .secondsSince1970
            if var record = try? decoder.decode(RecoveryRecord.self, from: Data(contentsOf: url)) {
                guard !excludedIDs.contains(record.session.id) else { continue }
                if let completedSession = completedSessions[record.session.id] {
                    try save(completedSession)
                    let retention = CaptureTopologyAdvisor.retention(
                        diarizedSources: completedSession.captureTopology.diarizedSources,
                        hasTranscriptionWarning: false,
                        hasDiarizationFailure: false,
                        retainDebugAudio: retainingAllCapturedAudioForCompletedSessions,
                        microphoneCaptureComplete: record.isMicrophoneCaptureComplete,
                        hasMismatch: false
                    )
                    try completeRecovery(
                        for: record.session.id,
                        retainingSystemAudio: retention.retainSystemAudio,
                        preserveMicrophoneAudio: retention.preserveMicrophoneAudio
                    )
                    continue
                }
                if record.audioActivityState == .empty {
                    if RecoveryAudioInspector.hasMeaningfulAudio(record) {
                        record.audioActivityState = .meaningful
                        try writeRecovery(record)
                    } else {
                        try removeRecovery(for: record.session.id)
                        continue
                    }
                }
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

    public func completeRecovery(
        for id: UUID,
        retainingSystemAudio: Bool,
        preserveMicrophoneAudio: Bool = false
    ) throws {
        guard retainingSystemAudio || preserveMicrophoneAudio else {
            try removeRecovery(for: id)
            return
        }
        try prepareDirectories()
        let directory = recoveryURL.appendingPathComponent(id.uuidString, isDirectory: true)
        let microphoneAudioURL = directory.appendingPathComponent("microphone.caf")
        let systemAudioURL = directory.appendingPathComponent("system.caf")
        let retainedMicrophoneURL = retainedMicrophoneAudioURL(for: id)
        let destination = retainedSystemAudioURL(for: id)
        let staleStagingURLs = try diarizationStagingURLs(for: id)
        if FileManager.default.fileExists(atPath: systemAudioURL.path) {
            if retainingSystemAudio {
                try removeIfPresent(destination)
                try FileManager.default.moveItem(at: systemAudioURL, to: destination)
            } else {
                try removeIfPresent(systemAudioURL)
            }
        } else if retainingSystemAudio && !FileManager.default.fileExists(atPath: destination.path),
                  let interruptedTransfer = staleStagingURLs.first {
            try FileManager.default.moveItem(at: interruptedTransfer, to: destination)
        }
        if FileManager.default.fileExists(atPath: microphoneAudioURL.path) {
            if preserveMicrophoneAudio {
                try removeIfPresent(retainedMicrophoneURL)
                try FileManager.default.moveItem(at: microphoneAudioURL, to: retainedMicrophoneURL)
            } else {
                try removeIfPresent(microphoneAudioURL)
            }
        }
        for staleURL in staleStagingURLs {
            try removeIfPresent(staleURL)
        }
        if FileManager.default.fileExists(atPath: directory.path) {
            try removeIfPresent(directory)
        }
    }

    public func deleteSessions(ids: Set<UUID>) throws {
        for id in ids {
            let stem = id.uuidString
            try removeIfPresent(sessionsURL.appendingPathComponent("\(stem).json"))
            try removeIfPresent(sessionsURL.appendingPathComponent("\(stem).txt"))
            try removeIfPresent(diagnosticsURL(for: id))
            try removeIfPresent(diarizationDiagnosticsURL(for: id))
            try removeIfPresent(captureDiagnosticsURL(for: id))
            try removeIfPresent(retainedSystemAudioURL(for: id))
            try removeIfPresent(retainedMicrophoneAudioURL(for: id))
            for staleURL in try diarizationStagingURLs(for: id) {
                try removeIfPresent(staleURL)
            }
        }
    }

    public func deleteRecoveries(ids: Set<UUID>) throws {
        for id in ids {
            try removeRecovery(for: id)
            try removeIfPresent(captureDiagnosticsURL(for: id))
            try removeIfPresent(retainedMicrophoneAudioURL(for: id))
        }
    }

    public func delete(sessionIDs: Set<UUID>, recoveryIDs: Set<UUID>) throws {
        try deleteSessions(ids: sessionIDs)
        try deleteRecoveries(ids: recoveryIDs)
    }

    public func purgeExpiredRecoveries(
        now: Date = Date(),
        maxAge: TimeInterval = RecoveryRecord.retentionInterval,
        excluding excludedIDs: Set<UUID> = []
    ) throws {
        guard FileManager.default.fileExists(atPath: recoveryURL.path) else { return }
        let directories = try FileManager.default.contentsOfDirectory(
            at: recoveryURL,
            includingPropertiesForKeys: [.contentModificationDateKey],
            options: [.skipsHiddenFiles]
        )
        for directory in directories {
            guard let id = UUID(uuidString: directory.lastPathComponent) else { continue }
            if excludedIDs.contains(id) { continue }
            let manifest = directory.appendingPathComponent("recovery.json")
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .secondsSince1970
            let recordDate = (try? decoder.decode(RecoveryRecord.self, from: Data(contentsOf: manifest)))?.updatedAt
            let values = try directory.resourceValues(forKeys: [.contentModificationDateKey])
            if let modified = recordDate ?? values.contentModificationDate, now.timeIntervalSince(modified) > maxAge {
                try removeIfPresent(captureDiagnosticsURL(for: id))
                try removeIfPresent(retainedMicrophoneAudioURL(for: id))
                try FileManager.default.removeItem(at: directory)
            }
        }
    }

    private func recoveryManifestURL(for id: UUID) -> URL {
        recoveryURL.appendingPathComponent(id.uuidString, isDirectory: true)
            .appendingPathComponent("recovery.json")
    }

    private func diagnosticsURL(for id: UUID) -> URL {
        sessionsURL.appendingPathComponent("\(id.uuidString).diagnostics.json")
    }

    private func captureDiagnosticsURL(for id: UUID) -> URL {
        sessionsURL.appendingPathComponent("\(id.uuidString).capture-diagnostics.json")
    }

    private func diarizationDiagnosticsURL(for id: UUID) -> URL {
        sessionsURL.appendingPathComponent("\(id.uuidString).diarization.json")
    }

    public func retainedMicrophoneAudioURL(for id: UUID) -> URL {
        sessionsURL.appendingPathComponent("\(id.uuidString).microphone.caf")
    }

    private func diarizationStagingURLs(for id: UUID) throws -> [URL] {
        guard FileManager.default.fileExists(atPath: sessionsURL.path) else { return [] }
        let prefix = ".\(id.uuidString).diarization-"
        return try FileManager.default.contentsOfDirectory(at: sessionsURL, includingPropertiesForKeys: nil)
            .filter { $0.lastPathComponent.hasPrefix(prefix) && $0.pathExtension == "caf" }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
    }

    private func removeIfPresent(_ url: URL) throws {
        if FileManager.default.fileExists(atPath: url.path) {
            try FileManager.default.removeItem(at: url)
        }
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


public enum RecoveryAudioInspector {
    public static func rms(at url: URL, startOffset: TimeInterval, endOffset: TimeInterval) -> Float {
        guard endOffset > startOffset,
              let file = try? AVAudioFile(forReading: url) else { return 0 }
        let sampleRate = file.processingFormat.sampleRate
        let startFrame = max(0, min(file.length, AVAudioFramePosition(startOffset * sampleRate)))
        let endFrame = max(startFrame, min(file.length, AVAudioFramePosition(endOffset * sampleRate)))
        guard endFrame > startFrame else { return 0 }
        file.framePosition = startFrame

        let capacity: AVAudioFrameCount = 16_384
        guard let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: capacity) else { return 0 }
        var sumOfSquares = Double.zero
        var sampleCount = 0
        while file.framePosition < endFrame {
            let remaining = AVAudioFrameCount(min(Int64(capacity), endFrame - file.framePosition))
            do {
                try file.read(into: buffer, frameCount: remaining)
            } catch {
                return 0
            }
            guard let channels = buffer.floatChannelData else { return 0 }
            for channelIndex in 0..<Int(buffer.format.channelCount) {
                for sample in UnsafeBufferPointer(start: channels[channelIndex], count: Int(buffer.frameLength)) {
                    sumOfSquares += Double(sample) * Double(sample)
                    sampleCount += 1
                }
            }
        }
        guard sampleCount > 0 else { return 0 }
        return Float(sqrt(sumOfSquares / Double(sampleCount)))
    }

    /// Runs the adaptive gate over an entire recovery file so whole-file
    /// transcription can reject candidates that fall on silence.
    public static func activityTimeline(at url: URL) -> AudioActivityTimeline? {
        guard let file = try? AVAudioFile(forReading: url) else { return nil }
        let sampleRate = file.processingFormat.sampleRate
        guard sampleRate > 0, file.length > 0 else { return nil }
        let chunkFrames = AVAudioFrameCount(max(1, Int(AudioActivityTimeline.chunkDuration * sampleRate)))
        guard let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: chunkFrames) else { return nil }
        var gate = AdaptiveAudioGate(sampleRate: Int(sampleRate))
        var timeline = AudioActivityTimeline()
        file.framePosition = 0
        while file.framePosition < file.length {
            let chunkStart = file.framePosition
            do {
                try file.read(into: buffer, frameCount: chunkFrames)
            } catch {
                return nil
            }
            guard buffer.frameLength > 0, let channels = buffer.floatChannelData else { break }
            let frameCount = Int(buffer.frameLength)
            let channelCount = Int(buffer.format.channelCount)
            var samples = [Float](repeating: 0, count: frameCount)
            for channelIndex in 0..<channelCount {
                let channel = UnsafeBufferPointer(start: channels[channelIndex], count: frameCount)
                for index in 0..<frameCount { samples[index] += channel[index] / Float(channelCount) }
            }
            let analysis = gate.analyze(samples)
            timeline.record(
                active: analysis.hasActivity,
                start: Double(chunkStart) / sampleRate,
                end: Double(chunkStart + AVAudioFramePosition(frameCount)) / sampleRate
            )
        }
        return timeline
    }

    public static func hasMeaningfulAudio(_ record: RecoveryRecord) -> Bool {
        [record.microphoneAudioPath, record.systemAudioPath]
            .contains { hasMeaningfulAudio(at: URL(fileURLWithPath: $0)) }
    }

    public static func hasReadableAudio(_ record: RecoveryRecord) -> Bool {
        [record.microphoneAudioPath, record.systemAudioPath].contains { path in
            guard FileManager.default.fileExists(atPath: path),
                  let file = try? AVAudioFile(forReading: URL(fileURLWithPath: path)) else { return false }
            return file.length > 0
        }
    }

    /// Whether a single recovery track contains any sample above the activity
    /// floor. Missing files are silent; unreadable non-empty files are assumed audible.
    public static func hasMeaningfulAudio(atPath path: String) -> Bool {
        hasMeaningfulAudio(at: URL(fileURLWithPath: path))
    }

    /// How much of a recovery track was audible, when its last audible moment
    /// was, and how long the track runs. The offset is what separates a remote
    /// feed that carried sound and then died from one that never carried any.
    public struct AudibleProfile: Equatable, Sendable {
        public let audibleSeconds: TimeInterval
        public let lastAudibleOffset: TimeInterval
        public let duration: TimeInterval

        public init(audibleSeconds: TimeInterval, lastAudibleOffset: TimeInterval, duration: TimeInterval) {
            self.audibleSeconds = audibleSeconds
            self.lastAudibleOffset = lastAudibleOffset
            self.duration = duration
        }

        public static let empty = AudibleProfile(audibleSeconds: 0, lastAudibleOffset: 0, duration: 0)

        /// A track that cannot be inspected but holds bytes is treated as fully
        /// audible, so an unreadable file never reads as silence.
        public static let unreadable = AudibleProfile(
            audibleSeconds: .infinity,
            lastAudibleOffset: .infinity,
            duration: .infinity
        )

        static func saturated(_ duration: TimeInterval) -> AudibleProfile {
            AudibleProfile(audibleSeconds: duration, lastAudibleOffset: duration, duration: duration)
        }
    }

    /// Walks a recovery track once and reports its audible profile.
    public static func audibleProfile(atPath path: String) -> AudibleProfile {
        let url = URL(fileURLWithPath: path)
        guard FileManager.default.fileExists(atPath: url.path) else { return .empty }
        guard let file = try? AVAudioFile(forReading: url) else {
            let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
            return size > 0 ? .unreadable : .empty
        }
        guard file.length > 0 else { return .empty }
        let sampleRate = file.processingFormat.sampleRate
        let capacity: AVAudioFrameCount = 16_384
        guard sampleRate > 0,
              let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: capacity) else {
            return .saturated(Double(file.length) / max(1, sampleRate))
        }
        let duration = Double(file.length) / sampleRate
        var audible: TimeInterval = 0
        var lastAudibleOffset: TimeInterval = 0
        while file.framePosition < file.length {
            let chunkStart = file.framePosition
            do {
                try file.read(into: buffer, frameCount: capacity)
            } catch {
                return .saturated(duration)
            }
            guard buffer.frameLength > 0 else { break }
            if bufferIsAudible(buffer) {
                audible += Double(buffer.frameLength) / sampleRate
                lastAudibleOffset = Double(chunkStart + AVAudioFramePosition(buffer.frameLength)) / sampleRate
            }
        }
        return AudibleProfile(audibleSeconds: audible, lastAudibleOffset: lastAudibleOffset, duration: duration)
    }

    /// Seconds of a recovery track whose ~1 s blocks carry signal above the
    /// activity floor. A notification chime or a stray blip contributes a
    /// second or two; a conversation contributes most of its length. Missing
    /// files are silent; unreadable non-empty files count as fully audible.
    public static func audibleDuration(atPath path: String) -> TimeInterval {
        audibleProfile(atPath: path).audibleSeconds
    }

    private static func bufferIsAudible(_ buffer: AVAudioPCMBuffer) -> Bool {
        let count = Int(buffer.frameLength)
        guard count > 0 else { return false }
        switch buffer.format.commonFormat {
        case .pcmFormatFloat32:
            guard let channel = buffer.floatChannelData?[0] else { return true }
            return AudioActivityDetector.hasAudibleSignal(Array(UnsafeBufferPointer(start: channel, count: count)))
        case .pcmFormatInt16:
            guard let channel = buffer.int16ChannelData?[0] else { return true }
            let scale = 1 / Float(Int16.max)
            return AudioActivityDetector.hasAudibleSignal(
                UnsafeBufferPointer(start: channel, count: count).map { Float($0) * scale }
            )
        default:
            return bufferHasMeaningfulAudio(buffer)
        }
    }

    private static func hasMeaningfulAudio(at url: URL) -> Bool {
        guard FileManager.default.fileExists(atPath: url.path) else { return false }
        guard let file = try? AVAudioFile(forReading: url) else {
            return (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize).map { $0 > 0 } ?? false
        }
        guard file.length > 0 else { return false }
        let capacity: AVAudioFrameCount = 16_384
        guard let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: capacity) else { return true }
        while file.framePosition < file.length {
            do {
                try file.read(into: buffer, frameCount: capacity)
            } catch {
                return true
            }
            if bufferHasMeaningfulAudio(buffer) { return true }
        }
        return false
    }

    private static func bufferHasMeaningfulAudio(_ buffer: AVAudioPCMBuffer) -> Bool {
        let count = Int(buffer.frameLength)
        guard count > 0 else { return false }
        switch buffer.format.commonFormat {
        case .pcmFormatFloat32:
            guard let channel = buffer.floatChannelData?[0] else { return true }
            return UnsafeBufferPointer(start: channel, count: count).contains {
                abs($0) >= AudioActivityDetector.minimumRMS
            }
        case .pcmFormatFloat64:
            return true
        case .pcmFormatInt16:
            guard let channel = buffer.int16ChannelData?[0] else { return true }
            let threshold = Int16(Float(Int16.max) * AudioActivityDetector.minimumRMS)
            return UnsafeBufferPointer(start: channel, count: count).contains { abs(Int($0)) >= Int(threshold) }
        case .pcmFormatInt32:
            guard let channel = buffer.int32ChannelData?[0] else { return true }
            let threshold = Int32(Float(Int32.max) * AudioActivityDetector.minimumRMS)
            return UnsafeBufferPointer(start: channel, count: count).contains { abs(Int64($0)) >= Int64(threshold) }
        case .otherFormat:
            return true
        @unknown default:
            return true
        }
    }
}

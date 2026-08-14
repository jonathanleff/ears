import Foundation

public enum AudioSource: String, Codable, CaseIterable, Sendable {
    case me
    case others

    public var displayName: String {
        switch self {
        case .me: "Me"
        case .others: "Others"
        }
    }
}

public enum SessionStatus: String, Codable, Sendable {
    case recording
    case interrupted
    case ready
    case failed
}

public struct TranscriptSegment: Identifiable, Codable, Hashable, Sendable {
    public var id: UUID
    public var source: AudioSource
    public var startOffset: TimeInterval
    public var endOffset: TimeInterval
    public var text: String
    public var isFinal: Bool

    public init(
        id: UUID = UUID(),
        source: AudioSource,
        startOffset: TimeInterval,
        endOffset: TimeInterval,
        text: String,
        isFinal: Bool
    ) {
        self.id = id
        self.source = source
        self.startOffset = startOffset
        self.endOffset = endOffset
        self.text = TranscriptSanitizer.clean(text)
        self.isFinal = isFinal
    }
}

public struct TranscriptSession: Identifiable, Codable, Hashable, Sendable {
    public var id: UUID
    public var startedAt: Date
    public var endedAt: Date?
    public var status: SessionStatus
    public var segments: [TranscriptSegment]
    public var userEdits: String?

    public init(
        id: UUID = UUID(),
        startedAt: Date = Date(),
        endedAt: Date? = nil,
        status: SessionStatus,
        segments: [TranscriptSegment] = [],
        userEdits: String? = nil
    ) {
        self.id = id
        self.startedAt = startedAt
        self.endedAt = endedAt
        self.status = status
        self.segments = segments
        self.userEdits = userEdits
    }
}

public enum AppSessionState: Equatable, Sendable {
    case idle
    case preparing
    case recording
    case finalizing
    case ready
    case permissionRequired(String)
    case modelUnavailable(String)
    case failed(String)

    public var label: String {
        switch self {
        case .idle: "Ready"
        case .preparing: "Preparing…"
        case .recording: "Recording"
        case .finalizing: "Finalizing…"
        case .ready: "Transcript ready"
        case .permissionRequired: "Permission required"
        case .modelUnavailable: "Model unavailable"
        case .failed: "Failed"
        }
    }
}

public struct RecoveryRecord: Codable, Sendable {
    public var session: TranscriptSession
    public var microphoneAudioPath: String
    public var systemAudioPath: String
    public var updatedAt: Date

    public init(session: TranscriptSession, microphoneAudioPath: String, systemAudioPath: String, updatedAt: Date = Date()) {
        self.session = session
        self.microphoneAudioPath = microphoneAudioPath
        self.systemAudioPath = systemAudioPath
        self.updatedAt = updatedAt
    }
}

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

/// Which capture tracks carry the people being diarized. New recordings are
/// `automatic`: both tracks are diarized, so remote participants on system
/// audio and everyone in the room on the microphone are separated in one
/// session. `remoteCall` and `inPerson` are the earlier single-track modes,
/// kept so sessions recorded with them decode and re-render unchanged. A
/// headphones-on remote call puts you on the microphone and everyone else on
/// system audio; an in-person meeting puts the whole room on the microphone.
public enum CaptureTopology: String, Codable, Sendable {
    case automatic
    case remoteCall
    case inPerson

    /// The tracks whose segments receive speaker assignments.
    public var diarizedSources: Set<AudioSource> {
        switch self {
        case .automatic: [.me, .others]
        case .remoteCall: [.others]
        case .inPerson: [.me]
        }
    }

    public func diarizes(_ source: AudioSource) -> Bool {
        diarizedSources.contains(source)
    }

    public var displayName: String {
        switch self {
        case .automatic: "Automatic"
        case .remoteCall: "Call"
        case .inPerson: "In person"
        }
    }
}

public enum SessionStatus: String, Codable, Sendable {
    case recording
    case interrupted
    case ready
    case failed
}

public enum DiarizationEngine: String, Codable, Hashable, Sendable, CaseIterable {
    /// Raw value pinned to the name used while the engine was a beta, so existing
    /// session files keep decoding.
    case sortformerHybrid = "experimentalSortformerHybrid"
    case fluidAudioVBx

    public static let defaultPreference: DiarizationEngine = .sortformerHybrid

    public var displayName: String {
        switch self {
        case .sortformerHybrid: "Sortformer hybrid"
        case .fluidAudioVBx: "Standard VBx"
        }
    }
}

public struct TranscriptWord: Codable, Hashable, Sendable {
    public var text: String
    public var startOffset: TimeInterval
    public var endOffset: TimeInterval
    public var probability: Float

    public init(text: String, startOffset: TimeInterval, endOffset: TimeInterval, probability: Float) {
        self.text = text
        self.startOffset = startOffset
        self.endOffset = endOffset
        self.probability = probability
    }
}

public enum SpeakerAssignmentConfidence: String, Codable, Hashable, Sendable {
    case high
    case low
}

public struct SpeakerAssignment: Codable, Hashable, Sendable {
    public var speakerID: String?
    public var confidence: SpeakerAssignmentConfidence
    public var isOverlapping: Bool
    public var isTentative: Bool
    public var isUnknown: Bool

    public init(
        speakerID: String?,
        confidence: SpeakerAssignmentConfidence,
        isOverlapping: Bool = false,
        isTentative: Bool = false,
        isUnknown: Bool = false
    ) {
        self.speakerID = speakerID
        self.confidence = confidence
        self.isOverlapping = isOverlapping
        self.isTentative = isTentative
        self.isUnknown = isUnknown
    }

    private enum CodingKeys: String, CodingKey {
        case speakerID
        case confidence
        case isOverlapping
        case isTentative
        case isUnknown
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        speakerID = try container.decodeIfPresent(String.self, forKey: .speakerID)
        confidence = try container.decode(SpeakerAssignmentConfidence.self, forKey: .confidence)
        isOverlapping = try container.decodeIfPresent(Bool.self, forKey: .isOverlapping) ?? false
        isTentative = try container.decodeIfPresent(Bool.self, forKey: .isTentative) ?? false
        isUnknown = try container.decodeIfPresent(Bool.self, forKey: .isUnknown) ?? false
    }
}

public struct TranscriptSegment: Identifiable, Codable, Hashable, Sendable {
    public var id: UUID
    public var source: AudioSource
    public var startOffset: TimeInterval
    public var endOffset: TimeInterval
    public var text: String
    public var isFinal: Bool
    public var confidence: TranscriptConfidence
    public var diagnostics: SegmentDiagnostics?
    public var words: [TranscriptWord]
    public var speakerAssignment: SpeakerAssignment?

    public init(
        id: UUID = UUID(),
        source: AudioSource,
        startOffset: TimeInterval,
        endOffset: TimeInterval,
        text: String,
        isFinal: Bool,
        confidence: TranscriptConfidence = .high,
        diagnostics: SegmentDiagnostics? = nil,
        words: [TranscriptWord] = [],
        speakerAssignment: SpeakerAssignment? = nil
    ) {
        self.id = id
        self.source = source
        self.startOffset = startOffset
        self.endOffset = endOffset
        self.text = TranscriptSanitizer.clean(text)
        self.isFinal = isFinal
        self.confidence = confidence
        self.diagnostics = diagnostics
        self.words = words
        self.speakerAssignment = speakerAssignment
    }

    private enum CodingKeys: String, CodingKey {
        case id
        case source
        case startOffset
        case endOffset
        case text
        case isFinal
        case confidence
        case diagnostics
        case words
        case speakerAssignment
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(UUID.self, forKey: .id)
        source = try container.decode(AudioSource.self, forKey: .source)
        startOffset = try container.decode(TimeInterval.self, forKey: .startOffset)
        endOffset = try container.decode(TimeInterval.self, forKey: .endOffset)
        text = TranscriptSanitizer.clean(try container.decode(String.self, forKey: .text))
        isFinal = try container.decode(Bool.self, forKey: .isFinal)
        confidence = try container.decodeIfPresent(TranscriptConfidence.self, forKey: .confidence) ?? .high
        diagnostics = try container.decodeIfPresent(SegmentDiagnostics.self, forKey: .diagnostics)
        words = try container.decodeIfPresent([TranscriptWord].self, forKey: .words) ?? []
        speakerAssignment = try container.decodeIfPresent(SpeakerAssignment.self, forKey: .speakerAssignment)
    }
}

public struct TranscriptSession: Identifiable, Codable, Hashable, Sendable {
    public var id: UUID
    public var title: String?
    public var startedAt: Date
    public var endedAt: Date?
    public var status: SessionStatus
    public var segments: [TranscriptSegment]
    public var userEdits: String?
    public var speakerNames: [String: String]
    public var diarizationEnabled: Bool
    public var diarizationEngine: DiarizationEngine?
    public var captureTopology: CaptureTopology
    /// Number of people in the room for legacy in-person sessions. FluidAudio's
    /// offline clusterer only honors an exact count; ignored for other topologies.
    public var expectedSpeakerCount: Int?
    public let appliedCallContext: AppliedCallContext?
    public var coaching: CoachingRecord?
    /// Seconds between the system track's first captured sample and the
    /// microphone's, when the capture recorded both. The echo filter uses it to
    /// tell speaker echo from the remote side playing your own voice back.
    public var microphoneStartDelay: TimeInterval?
    /// Speaker echo removed from the microphone transcript at finalization.
    public var speakerEcho: SpeakerEchoRecord?

    public init(
        id: UUID = UUID(),
        title: String? = nil,
        startedAt: Date = Date(),
        endedAt: Date? = nil,
        status: SessionStatus,
        segments: [TranscriptSegment] = [],
        userEdits: String? = nil,
        speakerNames: [String: String] = [:],
        diarizationEnabled: Bool = true,
        diarizationEngine: DiarizationEngine? = nil,
        captureTopology: CaptureTopology = .remoteCall,
        expectedSpeakerCount: Int? = nil,
        appliedCallContext: AppliedCallContext? = nil,
        coaching: CoachingRecord? = nil,
        microphoneStartDelay: TimeInterval? = nil,
        speakerEcho: SpeakerEchoRecord? = nil
    ) {
        self.id = id
        self.title = title
        self.startedAt = startedAt
        self.endedAt = endedAt
        self.status = status
        self.segments = segments
        self.userEdits = userEdits
        self.speakerNames = speakerNames
        self.diarizationEnabled = diarizationEnabled
        self.diarizationEngine = diarizationEngine
        self.captureTopology = captureTopology
        self.expectedSpeakerCount = expectedSpeakerCount
        self.appliedCallContext = appliedCallContext
        self.coaching = coaching
        self.microphoneStartDelay = microphoneStartDelay
        self.speakerEcho = speakerEcho
    }

    private enum CodingKeys: String, CodingKey {
        case id
        case title
        case startedAt
        case endedAt
        case status
        case segments
        case userEdits
        case speakerNames
        case diarizationEnabled
        case diarizationEngine
        case captureTopology
        case expectedSpeakerCount
        case appliedCallContext
        case coaching
        case microphoneStartDelay
        case speakerEcho
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(UUID.self, forKey: .id)
        title = try container.decodeIfPresent(String.self, forKey: .title)
        startedAt = try container.decode(Date.self, forKey: .startedAt)
        endedAt = try container.decodeIfPresent(Date.self, forKey: .endedAt)
        status = try container.decode(SessionStatus.self, forKey: .status)
        segments = try container.decodeIfPresent([TranscriptSegment].self, forKey: .segments) ?? []
        userEdits = try container.decodeIfPresent(String.self, forKey: .userEdits)
        speakerNames = try container.decodeIfPresent([String: String].self, forKey: .speakerNames) ?? [:]
        captureTopology = try container.decodeIfPresent(CaptureTopology.self, forKey: .captureTopology) ?? .remoteCall
        expectedSpeakerCount = try container.decodeIfPresent(Int.self, forKey: .expectedSpeakerCount)
        let topology = captureTopology
        diarizationEnabled = try container.decodeIfPresent(Bool.self, forKey: .diarizationEnabled)
            ?? segments.contains { topology.diarizes($0.source) && $0.speakerAssignment?.speakerID != nil }
        diarizationEngine = try container.decodeIfPresent(DiarizationEngine.self, forKey: .diarizationEngine)
        appliedCallContext = try container.decodeIfPresent(AppliedCallContext.self, forKey: .appliedCallContext)
        coaching = try container.decodeIfPresent(CoachingRecord.self, forKey: .coaching)
        microphoneStartDelay = try container.decodeIfPresent(TimeInterval.self, forKey: .microphoneStartDelay)
        speakerEcho = try container.decodeIfPresent(SpeakerEchoRecord.self, forKey: .speakerEcho)
    }
}

public enum RecoveryAudioActivityState: String, Codable, Sendable {
    case unknown
    case empty
    case meaningful
}

public enum RecoveryMicrophoneCaptureState: String, Codable, Sendable {
    case complete
    case incomplete
    case unknown
}

public struct AudioCaptureDiagnosticEvent: Codable, Equatable, Sendable {
    public enum Severity: String, Codable, Sendable {
        case info
        case warning
        case error
    }

    public enum Kind: String, Codable, Sendable {
        case engineConfigurationChanged
        case microphoneRouteChanged
        case engineStopped
        case callbackStarvation
        case timestampDiscontinuity
        case identitySnapshot
        case restartAttempt
        case restartSucceeded
        case restartFailed
        case unknown
    }

    public let timestamp: Date
    public let kind: Kind
    public let severity: Severity
    public let details: String

    public init(
        timestamp: Date = Date(),
        kind: Kind,
        severity: Severity,
        details: String
    ) {
        self.timestamp = timestamp
        self.kind = kind
        self.severity = severity
        self.details = details
    }
}

public struct LibraryDeletionSummary: Equatable, Sendable {
    public let sessionCount: Int
    public let recoveryCount: Int
    public let contextCount: Int

    public init(sessionCount: Int, recoveryCount: Int, contextCount: Int = 0) {
        self.sessionCount = sessionCount
        self.recoveryCount = recoveryCount
        self.contextCount = contextCount
    }

    public var confirmationMessage: String {
        let consequence: String
        switch (sessionCount, recoveryCount) {
        case (let sessions, 0):
            consequence = "\(sessions) saved transcript\(sessions == 1 ? "" : "s")"
        case (0, let recoveries):
            consequence = "temporary audio for \(recoveries) interrupted session\(recoveries == 1 ? "" : "s")"
        case let (sessions, recoveries):
            consequence = "\(sessions) saved transcript\(sessions == 1 ? "" : "s") and temporary audio for \(recoveries) interrupted session\(recoveries == 1 ? "" : "s")"
        }
        let contextConsequence = contextCount > 0
            ? " This also removes call context attached to \(contextCount) item\(contextCount == 1 ? "" : "s")."
            : ""
        return "This permanently removes \(consequence).\(contextConsequence) This cannot be undone."
    }
}

public struct RecoveryOperationRegistry: Equatable, Sendable {
    public private(set) var recoveringSessionID: UUID?
    public private(set) var deletingRecoveryIDs: Set<UUID> = []

    public init() {}

    public mutating func beginRecovery(_ id: UUID) -> Bool {
        guard recoveringSessionID == nil, !deletingRecoveryIDs.contains(id) else { return false }
        recoveringSessionID = id
        return true
    }

    public mutating func endRecovery(_ id: UUID) {
        if recoveringSessionID == id { recoveringSessionID = nil }
    }

    public mutating func beginDeletion(_ ids: Set<UUID>) -> Bool {
        guard deletingRecoveryIDs.isDisjoint(with: ids),
              recoveringSessionID.map({ !ids.contains($0) }) ?? true else { return false }
        deletingRecoveryIDs.formUnion(ids)
        return true
    }

    public mutating func endDeletion(_ ids: Set<UUID>) {
        deletingRecoveryIDs.subtract(ids)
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

    public var allowsHistorySelection: Bool {
        switch self {
        case .preparing, .recording, .finalizing: false
        default: true
        }
    }
}

public struct RecoveryRecord: Codable, Sendable {
    public static let retentionInterval: TimeInterval = 86_400

    public var session: TranscriptSession
    public var microphoneAudioPath: String
    public var systemAudioPath: String
    public var updatedAt: Date
    public var audioActivityState: RecoveryAudioActivityState
    public var failureReason: String?
    public var microphoneCaptureState: RecoveryMicrophoneCaptureState

    public var expiresAt: Date {
        updatedAt.addingTimeInterval(Self.retentionInterval)
    }

    public mutating func markRecoveryFailed(_ reason: String) {
        failureReason = reason
    }

    public mutating func markMicrophoneCaptureIncomplete(_ reason: String?) {
        microphoneCaptureState = .incomplete
        if let reason { failureReason = reason }
    }

    public var isMicrophoneCaptureComplete: Bool {
        microphoneCaptureState == .complete || microphoneCaptureState == .unknown
    }

    public init(
        session: TranscriptSession,
        microphoneAudioPath: String,
        systemAudioPath: String,
        updatedAt: Date = Date(),
        audioActivityState: RecoveryAudioActivityState = .unknown,
        failureReason: String? = nil,
        microphoneCaptureState: RecoveryMicrophoneCaptureState = .complete
    ) {
        self.session = session
        self.microphoneAudioPath = microphoneAudioPath
        self.systemAudioPath = systemAudioPath
        self.updatedAt = updatedAt
        self.audioActivityState = audioActivityState
        self.failureReason = failureReason
        self.microphoneCaptureState = microphoneCaptureState
    }

    private enum CodingKeys: String, CodingKey {
        case session
        case microphoneAudioPath
        case systemAudioPath
        case updatedAt
        case audioActivityState
        case failureReason
        case microphoneCaptureState
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        session = try container.decode(TranscriptSession.self, forKey: .session)
        microphoneAudioPath = try container.decode(String.self, forKey: .microphoneAudioPath)
        systemAudioPath = try container.decode(String.self, forKey: .systemAudioPath)
        updatedAt = try container.decode(Date.self, forKey: .updatedAt)
        audioActivityState = try container.decodeIfPresent(RecoveryAudioActivityState.self, forKey: .audioActivityState) ?? .unknown
        failureReason = try container.decodeIfPresent(String.self, forKey: .failureReason)
        microphoneCaptureState = try container.decodeIfPresent(
            RecoveryMicrophoneCaptureState.self,
            forKey: .microphoneCaptureState
        ) ?? .complete
    }
}

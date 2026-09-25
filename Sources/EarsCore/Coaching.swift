import Foundation

public struct CoachingProviderIdentity: Codable, Hashable, Sendable {
    public var name: String
    public var configuredModel: String?
    public var actualModel: String?

    public init(name: String, configuredModel: String?, actualModel: String?) {
        self.name = name
        self.configuredModel = configuredModel
        self.actualModel = actualModel
    }

    public var displayModel: String {
        actualModel ?? configuredModel ?? "CLI default"
    }
}

public struct CoachingEvidence: Identifiable, Codable, Hashable, Sendable {
    public var id: UUID
    public var startOffset: TimeInterval
    public var endOffset: TimeInterval
    public var source: AudioSource
    public var speakerName: String
    public var quote: String

    public init(
        id: UUID = UUID(),
        startOffset: TimeInterval,
        endOffset: TimeInterval,
        source: AudioSource,
        speakerName: String,
        quote: String
    ) {
        self.id = id
        self.startOffset = startOffset
        self.endOffset = endOffset
        self.source = source
        self.speakerName = speakerName
        self.quote = quote
    }
}

public enum LiveCoachingCategory: String, Codable, CaseIterable, Hashable, Sendable {
    case missedQuestion
    case unclearCommitment
    case followUp
    case pacing
    case goalAlignment

    public var displayName: String {
        switch self {
        case .missedQuestion: "Missed question"
        case .unclearCommitment: "Commitment"
        case .followUp: "Follow-up"
        case .pacing: "Pacing"
        case .goalAlignment: "Goal alignment"
        }
    }

    public var systemImage: String {
        switch self {
        case .missedQuestion: "questionmark.bubble"
        case .unclearCommitment: "checkmark.circle"
        case .followUp: "arrow.turn.down.right"
        case .pacing: "gauge.with.dots.needle.50percent"
        case .goalAlignment: "scope"
        }
    }
}

public struct LiveCoachingSuggestion: Identifiable, Codable, Hashable, Sendable {
    public var id: UUID
    public var category: LiveCoachingCategory
    public var message: String
    public var evidence: [CoachingEvidence]
    public var createdAt: Date

    public init(
        id: UUID = UUID(),
        category: LiveCoachingCategory,
        message: String,
        evidence: [CoachingEvidence],
        createdAt: Date = Date()
    ) {
        self.id = id
        self.category = category
        self.message = message
        self.evidence = evidence
        self.createdAt = createdAt
    }
}

public enum CoachingFindingKind: String, Codable, CaseIterable, Hashable, Sendable {
    case fact
    case inference
    case recommendation

    public var displayName: String { rawValue.capitalized }
}

public struct CoachingFinding: Identifiable, Codable, Hashable, Sendable {
    public var id: UUID
    public var kind: CoachingFindingKind
    public var text: String
    public var evidence: [CoachingEvidence]

    public init(
        id: UUID = UUID(),
        kind: CoachingFindingKind,
        text: String,
        evidence: [CoachingEvidence]
    ) {
        self.id = id
        self.kind = kind
        self.text = text
        self.evidence = evidence
    }
}

public struct PostCallAnalysis: Codable, Hashable, Sendable {
    public var summary: [CoachingFinding]
    public var decisions: [CoachingFinding]
    public var actionItems: [CoachingFinding]
    public var unresolvedQuestions: [CoachingFinding]
    public var risks: [CoachingFinding]
    public var feedback: [CoachingFinding]

    public init(
        summary: [CoachingFinding] = [],
        decisions: [CoachingFinding] = [],
        actionItems: [CoachingFinding] = [],
        unresolvedQuestions: [CoachingFinding] = [],
        risks: [CoachingFinding] = [],
        feedback: [CoachingFinding] = []
    ) {
        self.summary = summary
        self.decisions = decisions
        self.actionItems = actionItems
        self.unresolvedQuestions = unresolvedQuestions
        self.risks = risks
        self.feedback = feedback
    }

    public var isEmpty: Bool {
        summary.isEmpty && decisions.isEmpty && actionItems.isEmpty
            && unresolvedQuestions.isEmpty && risks.isEmpty && feedback.isEmpty
    }
}

public struct CoachingRecord: Codable, Hashable, Sendable {
    public static let maximumLiveSuggestionCount = 100

    public var consentedAt: Date
    public var provider: CoachingProviderIdentity
    public var liveSuggestions: [LiveCoachingSuggestion]
    public var postCallAnalysis: PostCallAnalysis?
    public var lastTransmissionAt: Date?

    public init(
        consentedAt: Date,
        provider: CoachingProviderIdentity,
        liveSuggestions: [LiveCoachingSuggestion] = [],
        postCallAnalysis: PostCallAnalysis? = nil,
        lastTransmissionAt: Date? = nil
    ) {
        self.consentedAt = consentedAt
        self.provider = provider
        self.liveSuggestions = Array(liveSuggestions.suffix(Self.maximumLiveSuggestionCount))
        self.postCallAnalysis = postCallAnalysis
        self.lastTransmissionAt = lastTransmissionAt
    }

    public mutating func append(_ suggestions: [LiveCoachingSuggestion]) {
        liveSuggestions = Array((liveSuggestions + suggestions).suffix(Self.maximumLiveSuggestionCount))
    }
}

public extension TranscriptSession {
    static let inPersonCoachingUnavailableReason = "Coaching is unavailable for in-person meetings."
    static let sharedMicrophoneCoachingUnavailableReason =
        "Several people spoke on the microphone. Rename yourself to Me to enable coaching."
    static let unanalysedMicrophoneCoachingUnavailableReason =
        "Speaker analysis failed on the microphone, so coaching cannot tell which lines are yours."

    /// Why coaching cannot tell which speaker is the user, or `nil` when it can.
    /// Coaching treats "Me" as the user. An automatic session's microphone is
    /// assumed to be the user while recording; once finalized, a microphone that
    /// carried several people qualifies only after one of them is named "Me".
    var coachingUnavailableReason: String? {
        switch captureTopology {
        case .remoteCall:
            return nil
        case .inPerson:
            return Self.inPersonCoachingUnavailableReason
        case .automatic:
            guard status == .ready else { return nil }
            // A failed microphone analysis leaves its lines anonymous "Speaker".
            if segments.contains(where: { $0.source == .me && $0.speakerAssignment?.isTentative == true }) {
                return Self.unanalysedMicrophoneCoachingUnavailableReason
            }
            let microphoneSpeakers = Set(segments.compactMap { segment in
                segment.source == .me ? segment.speakerAssignment?.speakerID : nil
            })
            guard microphoneSpeakers.contains(where: { $0 != SpeakerIDRegistry.meSpeakerID }) else { return nil }
            let userIsNamed = microphoneSpeakers.contains { speakerID in
                speakerNames[speakerID].map {
                    $0.caseInsensitiveCompare(AudioSource.me.displayName) == .orderedSame
                } ?? false
            }
            return userIsNamed ? nil : Self.sharedMicrophoneCoachingUnavailableReason
        }
    }
}

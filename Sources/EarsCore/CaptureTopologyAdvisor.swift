import Foundation

/// Finalize-time checks that compare the capture topology the user selected
/// against what the two tracks actually carried, and decide which recovery
/// audio to keep once the transcript is saved.
public enum CaptureTopologyAdvisor {
    public struct RetentionDecision: Equatable, Sendable {
        public let retainSystemAudio: Bool
        public let preserveMicrophoneAudio: Bool

        public init(retainSystemAudio: Bool, preserveMicrophoneAudio: Bool) {
            self.retainSystemAudio = retainSystemAudio
            self.preserveMicrophoneAudio = preserveMicrophoneAudio
        }
    }

    /// A track needs this much audible time before it counts as carrying a
    /// conversation; below it, a short test recording never triggers a warning.
    public static let meaningfulAudibleSeconds: TimeInterval = 20
    /// A "silent" track may still contain a stray blip or a notification chime.
    public static let silentTrackMaximumAudibleSeconds: TimeInterval = 5
    /// In-person: the system track must carry a real share of the room's
    /// audible time, not a video clip somebody played once.
    public static let inPersonSystemShareThreshold = 0.2

    public static let callModeMismatchWarning =
        "Recorded in call mode, but the system audio track was silent. This looks like an in-person meeting; choose In person before recording room meetings so speakers can be separated. Both audio tracks were kept so the session can be re-analyzed."
    public static let inPersonMismatchWarning =
        "Recorded in in-person mode, but the system audio track carried sound. Remote participants were not separated; choose Call for remote meetings. Both audio tracks were kept so the session can be re-analyzed."

    /// A warning when the selected topology disagrees with observed track
    /// energy, measured as audible seconds per track. This is what catches an
    /// in-person meeting recorded in call mode on the day, rather than weeks
    /// later when the transcript has no speakers.
    public static func mismatchWarning(
        topology: CaptureTopology,
        microphoneAudibleSeconds: TimeInterval,
        systemAudibleSeconds: TimeInterval
    ) -> String? {
        switch topology {
        case .remoteCall:
            let systemSilent = systemAudibleSeconds <= silentTrackMaximumAudibleSeconds
            let microphoneCarriesMeeting = microphoneAudibleSeconds >= meaningfulAudibleSeconds
            return systemSilent && microphoneCarriesMeeting ? callModeMismatchWarning : nil
        case .inPerson:
            let systemCarriesMeeting = systemAudibleSeconds >= meaningfulAudibleSeconds
                && systemAudibleSeconds >= microphoneAudibleSeconds * inPersonSystemShareThreshold
            return systemCarriesMeeting ? inPersonMismatchWarning : nil
        }
    }

    /// Whichever track was diarized is kept when debugging retention is on or
    /// a finalization warning fires. A topology mismatch keeps both tracks so
    /// the session can be re-diarized on the right one later. Incomplete
    /// microphone capture keeps the microphone regardless, as it does today.
    public static func retention(
        diarizedSource: AudioSource,
        hasTranscriptionWarning: Bool,
        hasDiarizationFailure: Bool,
        retainDebugAudio: Bool,
        microphoneCaptureComplete: Bool,
        hasMismatch: Bool
    ) -> RetentionDecision {
        let retainDiarizedTrack = hasTranscriptionWarning || hasDiarizationFailure || retainDebugAudio
        return RetentionDecision(
            retainSystemAudio: (retainDiarizedTrack && diarizedSource == .others) || hasMismatch,
            preserveMicrophoneAudio: !microphoneCaptureComplete
                || (retainDiarizedTrack && diarizedSource == .me)
                || hasMismatch
        )
    }
}

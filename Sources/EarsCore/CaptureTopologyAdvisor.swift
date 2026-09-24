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
    /// Call mode: a system track whose last audible moment falls inside this
    /// fraction of the capture stopped carrying the remote side early.
    public static let systemEarlyStopFraction = 0.25
    /// The early-stop check only applies to a capture long enough that a dead
    /// remote feed matters; a brief call legitimately ends after a few words.
    public static let earlyStopMinimumCaptureSeconds: TimeInterval = 5 * 60

    public static let callModeMismatchWarning =
        "Recorded in call mode, but the system audio track was silent. This looks like an in-person meeting; choose In person before recording room meetings so speakers can be separated. Both audio tracks were kept so the session can be re-analyzed."
    public static let inPersonMismatchWarning =
        "Recorded in in-person mode, but the system audio track carried sound. Remote participants were not separated; choose Call for remote meetings. Both audio tracks were kept so the session can be re-analyzed."
    public static let callModeEarlyStopWarning =
        "Recorded in call mode, but the system audio track went quiet early and stayed quiet, so anything remote participants said after that was never captured or separated. Check that the meeting audio was still playing through this Mac. Both audio tracks were kept so the session can be re-analyzed."

    /// A warning when the selected topology disagrees with observed track
    /// energy, measured as audible seconds per track. This is what catches an
    /// in-person meeting recorded in call mode on the day, rather than weeks
    /// later when the transcript has no speakers.
    ///
    /// `systemLastAudibleOffset` and `captureDurationSeconds` additionally
    /// catch a remote feed that carried sound and then died, which totals
    /// alone miss: 56 audible seconds inside the first two minutes of a
    /// 28-minute call clears the silence bar but separated nobody.
    public static func mismatchWarning(
        topology: CaptureTopology,
        microphoneAudibleSeconds: TimeInterval,
        systemAudibleSeconds: TimeInterval,
        systemLastAudibleOffset: TimeInterval? = nil,
        captureDurationSeconds: TimeInterval? = nil
    ) -> String? {
        switch topology {
        case .automatic:
            // Both tracks are diarized, so there is no wrong track to have chosen.
            return nil
        case .remoteCall:
            let microphoneCarriesMeeting = microphoneAudibleSeconds >= meaningfulAudibleSeconds
            guard microphoneCarriesMeeting else { return nil }
            if systemAudibleSeconds <= silentTrackMaximumAudibleSeconds { return callModeMismatchWarning }
            guard let systemLastAudibleOffset, let captureDurationSeconds,
                  systemLastAudibleOffset.isFinite, captureDurationSeconds.isFinite,
                  captureDurationSeconds >= earlyStopMinimumCaptureSeconds else { return nil }
            return systemLastAudibleOffset < captureDurationSeconds * systemEarlyStopFraction
                ? callModeEarlyStopWarning
                : nil
        case .inPerson:
            let systemCarriesMeeting = systemAudibleSeconds >= meaningfulAudibleSeconds
                && systemAudibleSeconds >= microphoneAudibleSeconds * inPersonSystemShareThreshold
            return systemCarriesMeeting ? inPersonMismatchWarning : nil
        }
    }

    /// `retainDebugAudio` keeps BOTH tracks. The diarized track is the one
    /// that already carries speaker labels, so recovering from a wrong capture
    /// mode needs the other one; keeping only the diarized track is what made
    /// the 2026-09-21 room meetings unrecoverable. A finalization warning
    /// still keeps the diarized tracks (both, for an automatic session), a
    /// topology mismatch keeps both, and incomplete microphone capture keeps
    /// the microphone regardless.
    public static func retention(
        diarizedSource: AudioSource,
        hasTranscriptionWarning: Bool,
        hasDiarizationFailure: Bool,
        retainDebugAudio: Bool,
        microphoneCaptureComplete: Bool,
        hasMismatch: Bool
    ) -> RetentionDecision {
        retention(
            diarizedSources: [diarizedSource],
            hasTranscriptionWarning: hasTranscriptionWarning,
            hasDiarizationFailure: hasDiarizationFailure,
            retainDebugAudio: retainDebugAudio,
            microphoneCaptureComplete: microphoneCaptureComplete,
            hasMismatch: hasMismatch
        )
    }

    public static func retention(
        diarizedSources: Set<AudioSource>,
        hasTranscriptionWarning: Bool,
        hasDiarizationFailure: Bool,
        retainDebugAudio: Bool,
        microphoneCaptureComplete: Bool,
        hasMismatch: Bool
    ) -> RetentionDecision {
        let retainDiarizedTrack = hasTranscriptionWarning || hasDiarizationFailure
        return RetentionDecision(
            retainSystemAudio: retainDebugAudio
                || (retainDiarizedTrack && diarizedSources.contains(.others))
                || hasMismatch,
            preserveMicrophoneAudio: retainDebugAudio
                || !microphoneCaptureComplete
                || (retainDiarizedTrack && diarizedSources.contains(.me))
                || hasMismatch
        )
    }
}

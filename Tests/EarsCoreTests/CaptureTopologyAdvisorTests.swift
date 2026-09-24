import Testing
@testable import EarsCore

// TSK-207: A call recorded with a silent system track is almost certainly an in-person meeting.
@Test func callModeWithSilentSystemTrackWarns() {
    let warning = CaptureTopologyAdvisor.mismatchWarning(
        topology: .remoteCall,
        microphoneAudibleSeconds: 75 * 60,
        systemAudibleSeconds: 0
    )
    // One stray blip on the system track (the 7E215D97 retreat session) is still silence.
    let strayBlip = CaptureTopologyAdvisor.mismatchWarning(
        topology: .remoteCall,
        microphoneAudibleSeconds: 84 * 60,
        systemAudibleSeconds: 3
    )

    #expect(warning == CaptureTopologyAdvisor.callModeMismatchWarning)
    #expect(warning?.contains("system audio track was silent") == true)
    #expect(strayBlip == CaptureTopologyAdvisor.callModeMismatchWarning)
}

// TSK-207: A short test recording or an empty call never counts as an in-person meeting.
@Test func callModeIgnoresShortOrEmptyRecordings() {
    #expect(CaptureTopologyAdvisor.mismatchWarning(topology: .remoteCall, microphoneAudibleSeconds: 10, systemAudibleSeconds: 0) == nil)
    #expect(CaptureTopologyAdvisor.mismatchWarning(topology: .remoteCall, microphoneAudibleSeconds: 0, systemAudibleSeconds: 0) == nil)
}

// TSK-207: An in-person session whose system track carried sound had remote participants nobody separated.
@Test func inPersonWithAudibleSystemTrackWarns() {
    let warning = CaptureTopologyAdvisor.mismatchWarning(
        topology: .inPerson,
        microphoneAudibleSeconds: 30 * 60,
        systemAudibleSeconds: 25 * 60
    )
    let silentRoomMicrophone = CaptureTopologyAdvisor.mismatchWarning(
        topology: .inPerson,
        microphoneAudibleSeconds: 0,
        systemAudibleSeconds: 22
    )

    #expect(warning == CaptureTopologyAdvisor.inPersonMismatchWarning)
    #expect(silentRoomMicrophone == CaptureTopologyAdvisor.inPersonMismatchWarning)
}

// TSK-207: A notification chime or a short video clip during a room meeting is not a remote participant.
@Test func inPersonIgnoresBriefSystemSounds() {
    #expect(CaptureTopologyAdvisor.mismatchWarning(topology: .inPerson, microphoneAudibleSeconds: 30 * 60, systemAudibleSeconds: 2) == nil)
    #expect(CaptureTopologyAdvisor.mismatchWarning(topology: .inPerson, microphoneAudibleSeconds: 30 * 60, systemAudibleSeconds: 90) == nil)
}

@Test func matchedTopologiesProduceNoWarning() {
    #expect(CaptureTopologyAdvisor.mismatchWarning(topology: .remoteCall, microphoneAudibleSeconds: 600, systemAudibleSeconds: 500) == nil)
    #expect(CaptureTopologyAdvisor.mismatchWarning(topology: .inPerson, microphoneAudibleSeconds: 600, systemAudibleSeconds: 0) == nil)
    #expect(CaptureTopologyAdvisor.mismatchWarning(topology: .inPerson, microphoneAudibleSeconds: 0, systemAudibleSeconds: 0) == nil)
}

@Test func retentionKeepsOnlyTheDiarizedTrackOnWarnings() {
    let call = CaptureTopologyAdvisor.retention(
        diarizedSource: .others,
        hasTranscriptionWarning: true,
        hasDiarizationFailure: false,
        retainDebugAudio: false,
        microphoneCaptureComplete: true,
        hasMismatch: false
    )
    let room = CaptureTopologyAdvisor.retention(
        diarizedSource: .me,
        hasTranscriptionWarning: false,
        hasDiarizationFailure: true,
        retainDebugAudio: false,
        microphoneCaptureComplete: true,
        hasMismatch: false
    )
    #expect(call == .init(retainSystemAudio: true, preserveMicrophoneAudio: false))
    #expect(room == .init(retainSystemAudio: false, preserveMicrophoneAudio: true))
}

// Keeping only the diarized track is what made the 2026-09-21 room meetings
// unrecoverable: that track already had labels, and the other one was deleted.
@Test func retainingAllCapturedAudioKeepsBothTracks() {
    for source in AudioSource.allCases {
        let decision = CaptureTopologyAdvisor.retention(
            diarizedSource: source,
            hasTranscriptionWarning: false,
            hasDiarizationFailure: false,
            retainDebugAudio: true,
            microphoneCaptureComplete: true,
            hasMismatch: false
        )
        #expect(decision == .init(retainSystemAudio: true, preserveMicrophoneAudio: true))
    }
}

// The Ways of Working session: 56 audible system seconds, all inside the first
// two minutes of a 28-minute call, clears the silence bar but separated nobody.
@Test func callModeWithSystemTrackThatStopsEarlyWarns() {
    let warning = CaptureTopologyAdvisor.mismatchWarning(
        topology: .remoteCall,
        microphoneAudibleSeconds: 28 * 60,
        systemAudibleSeconds: 56,
        systemLastAudibleOffset: 120,
        captureDurationSeconds: 1694
    )

    #expect(warning == CaptureTopologyAdvisor.callModeEarlyStopWarning)
}

// The ELT session: a hybrid call whose remote side carried sound throughout.
@Test func callModeWithSystemTrackSpanningTheCallDoesNotWarn() {
    #expect(CaptureTopologyAdvisor.mismatchWarning(
        topology: .remoteCall,
        microphoneAudibleSeconds: 59 * 60,
        systemAudibleSeconds: 1099,
        systemLastAudibleOffset: 3500,
        captureDurationSeconds: 3556
    ) == nil)
}

@Test func callModeEarlyStopNeedsDistributionAndALongCapture() {
    // Totals alone cannot tell an early stop from a healthy call.
    #expect(CaptureTopologyAdvisor.mismatchWarning(
        topology: .remoteCall,
        microphoneAudibleSeconds: 28 * 60,
        systemAudibleSeconds: 56
    ) == nil)
    // A short call legitimately ends soon after the remote side speaks.
    #expect(CaptureTopologyAdvisor.mismatchWarning(
        topology: .remoteCall,
        microphoneAudibleSeconds: 60,
        systemAudibleSeconds: 20,
        systemLastAudibleOffset: 10,
        captureDurationSeconds: 120
    ) == nil)
    // An unreadable track reports infinity and must not trip the rule.
    #expect(CaptureTopologyAdvisor.mismatchWarning(
        topology: .remoteCall,
        microphoneAudibleSeconds: .infinity,
        systemAudibleSeconds: 56,
        systemLastAudibleOffset: 120,
        captureDurationSeconds: .infinity
    ) == nil)
}

// A fully silent system track is the in-person case, not a dead remote feed.
@Test func callModeSilentSystemTrackOutranksEarlyStop() {
    #expect(CaptureTopologyAdvisor.mismatchWarning(
        topology: .remoteCall,
        microphoneAudibleSeconds: 18 * 60,
        systemAudibleSeconds: 2,
        systemLastAudibleOffset: 5,
        captureDurationSeconds: 1068
    ) == CaptureTopologyAdvisor.callModeMismatchWarning)
}

@Test func retentionKeepsBothTracksOnMismatch() {
    let decision = CaptureTopologyAdvisor.retention(
        diarizedSource: .others,
        hasTranscriptionWarning: false,
        hasDiarizationFailure: false,
        retainDebugAudio: false,
        microphoneCaptureComplete: true,
        hasMismatch: true
    )

    #expect(decision == .init(retainSystemAudio: true, preserveMicrophoneAudio: true))
}

@Test func retentionPreservesIncompleteMicrophoneCapture() {
    let decision = CaptureTopologyAdvisor.retention(
        diarizedSource: .others,
        hasTranscriptionWarning: false,
        hasDiarizationFailure: false,
        retainDebugAudio: false,
        microphoneCaptureComplete: false,
        hasMismatch: false
    )

    #expect(decision == .init(retainSystemAudio: false, preserveMicrophoneAudio: true))
}

@Test func retentionDeletesEverythingWhenClean() {
    for source in AudioSource.allCases {
        let decision = CaptureTopologyAdvisor.retention(
            diarizedSource: source,
            hasTranscriptionWarning: false,
            hasDiarizationFailure: false,
            retainDebugAudio: false,
            microphoneCaptureComplete: true,
            hasMismatch: false
        )
        #expect(decision == .init(retainSystemAudio: false, preserveMicrophoneAudio: false))
    }
}

@Test func topologyMapsToTheDiarizedTracks() {
    #expect(CaptureTopology.remoteCall.diarizedSources == [.others])
    #expect(CaptureTopology.inPerson.diarizedSources == [.me])
    #expect(CaptureTopology.automatic.diarizedSources == [.me, .others])
    #expect(CaptureTopology.automatic.diarizes(.me))
    #expect(!CaptureTopology.remoteCall.diarizes(.me))
}

// Automatic sessions diarize both tracks, so no track can be the wrong one.
@Test func automaticTopologyNeverReportsAMismatch() {
    #expect(CaptureTopologyAdvisor.mismatchWarning(
        topology: .automatic, microphoneAudibleSeconds: 30 * 60, systemAudibleSeconds: 0
    ) == nil)
    #expect(CaptureTopologyAdvisor.mismatchWarning(
        topology: .automatic, microphoneAudibleSeconds: 0, systemAudibleSeconds: 30 * 60
    ) == nil)
    #expect(CaptureTopologyAdvisor.mismatchWarning(
        topology: .automatic,
        microphoneAudibleSeconds: 28 * 60,
        systemAudibleSeconds: 56,
        systemLastAudibleOffset: 120,
        captureDurationSeconds: 28 * 60
    ) == nil)
}

// A failed analysis on an automatic session keeps every diarized track for a re-run.
@Test func automaticDiarizationFailureRetainsBothTracks() {
    let decision = CaptureTopologyAdvisor.retention(
        diarizedSources: [.me, .others],
        hasTranscriptionWarning: false,
        hasDiarizationFailure: true,
        retainDebugAudio: false,
        microphoneCaptureComplete: true,
        hasMismatch: false
    )
    #expect(decision == .init(retainSystemAudio: true, preserveMicrophoneAudio: true))
}

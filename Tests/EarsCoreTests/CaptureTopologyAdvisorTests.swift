import Testing
@testable import EarsCore

// TSK-207: A call recorded with a silent system track is almost certainly an in-person meeting.
@Test func callModeWithSilentSystemTrackWarns() {
    let warning = CaptureTopologyAdvisor.mismatchWarning(
        topology: .remoteCall,
        microphoneHasAudio: true,
        systemHasAudio: false
    )

    #expect(warning == CaptureTopologyAdvisor.callModeMismatchWarning)
    #expect(warning?.contains("system audio track was silent") == true)
}

// TSK-207: An in-person session whose system track carried sound had remote participants nobody separated.
@Test func inPersonWithAudibleSystemTrackWarns() {
    let warning = CaptureTopologyAdvisor.mismatchWarning(
        topology: .inPerson,
        microphoneHasAudio: true,
        systemHasAudio: true
    )

    #expect(warning == CaptureTopologyAdvisor.inPersonMismatchWarning)
}

@Test func matchedTopologiesProduceNoWarning() {
    #expect(CaptureTopologyAdvisor.mismatchWarning(topology: .remoteCall, microphoneHasAudio: true, systemHasAudio: true) == nil)
    // An empty call (nothing on either track) is not evidence of an in-person meeting.
    #expect(CaptureTopologyAdvisor.mismatchWarning(topology: .remoteCall, microphoneHasAudio: false, systemHasAudio: false) == nil)
    #expect(CaptureTopologyAdvisor.mismatchWarning(topology: .inPerson, microphoneHasAudio: true, systemHasAudio: false) == nil)
    #expect(CaptureTopologyAdvisor.mismatchWarning(topology: .inPerson, microphoneHasAudio: false, systemHasAudio: false) == nil)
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
    let debugRoom = CaptureTopologyAdvisor.retention(
        diarizedSource: .me,
        hasTranscriptionWarning: false,
        hasDiarizationFailure: false,
        retainDebugAudio: true,
        microphoneCaptureComplete: true,
        hasMismatch: false
    )

    #expect(call == .init(retainSystemAudio: true, preserveMicrophoneAudio: false))
    #expect(room == .init(retainSystemAudio: false, preserveMicrophoneAudio: true))
    #expect(debugRoom == .init(retainSystemAudio: false, preserveMicrophoneAudio: true))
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

@Test func topologyMapsToTheDiarizedTrack() {
    #expect(CaptureTopology.remoteCall.diarizedSource == .others)
    #expect(CaptureTopology.inPerson.diarizedSource == .me)
}

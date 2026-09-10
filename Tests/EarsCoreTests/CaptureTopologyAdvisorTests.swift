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

import Foundation
import EarsCore
import Testing
@testable import Ears

@MainActor
@Test func setupKeepsModelDownloadAvailableButPreventsStartingWithoutModels() {
    let model = AppModel(automaticallyBootstrap: false, hasMicrophonePermission: { true })
    model.refreshRecordingPermissions()
    #expect(model.canStart) // The download action must remain available.
    #expect(!model.canStartRecording)
    #expect(model.needsRecordingSetup)

    model.modelFolder = URL(fileURLWithPath: "/test/models")
    #expect(model.canStartRecording)
    #expect(!model.needsRecordingSetup)
}

@MainActor
@Test func setupRefreshesMicrophoneStatusWhenReturningFromSettings() {
    var permissionGranted = false
    let model = AppModel(
        automaticallyBootstrap: false,
        hasMicrophonePermission: { permissionGranted }
    )
    model.modelFolder = URL(fileURLWithPath: "/test/models")
    model.refreshRecordingPermissions()
    #expect(model.needsRecordingSetup)
    #expect(!model.microphonePermissionGranted)

    permissionGranted = true
    model.refreshRecordingPermissions()
    #expect(model.microphonePermissionGranted)
    #expect(!model.needsRecordingSetup)
}


@MainActor
@Test func setupDoesNotReplaceAnActiveOperationOrSavedTranscript() {
    let model = AppModel(automaticallyBootstrap: false, hasMicrophonePermission: { false })
    model.refreshRecordingPermissions()
    #expect(model.shouldShowRecordingSetup)
    for state: AppSessionState in [.preparing, .recording, .finalizing, .ready] {
        model.state = state
        #expect(!model.shouldShowRecordingSetup)
    }
    model.state = .failed("A model needs repair")
    #expect(model.shouldShowRecordingSetup)
}

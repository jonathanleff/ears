import AppKit
import Testing
@testable import Ears

@MainActor
@Test func connectingGoogleAccountAcquiresActionLockSynchronously() {
    // PR #2 regression: interactive sign-in and Google export must not overlap.
    _ = NSApplication.shared
    let model = AppModel()

    model.connectGoogleAccount()

    #expect(model.isTranscriptActionInProgress)
    #expect(!model.canExport)
}

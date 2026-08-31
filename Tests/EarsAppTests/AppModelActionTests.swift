import AppKit
import EarsCore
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

@Test func nextCallContextSnapshotPolicyCoversEmptyOneSessionAndTemplates() throws {
    let empty = AppModel.appliedCallContext(
        oneSessionContext: CallContext(),
        selectedTemplate: nil
    )
    #expect(empty == nil)

    let oneSession = CallContext(participantNames: [" Ada "])
    let appliedOneSession = try #require(AppModel.appliedCallContext(
        oneSessionContext: oneSession,
        selectedTemplate: nil,
        appliedAt: Date(timeIntervalSince1970: 10)
    ))
    #expect(appliedOneSession.context.participantNames == ["Ada"])
    #expect(appliedOneSession.source.kind == .oneSession)
    #expect(AppModel.oneSessionContextAfterStartAttempt(
        oneSession,
        succeeded: true,
        appliedContext: appliedOneSession
    ).isEmpty)
    #expect(AppModel.oneSessionContextAfterStartAttempt(
        oneSession,
        succeeded: false,
        appliedContext: appliedOneSession
    ) == oneSession)

    let template = CallContextTemplate(
        name: "Interview",
        context: CallContext(vocabulary: ["XCODA"])
    )
    let appliedTemplate = try #require(AppModel.appliedCallContext(
        oneSessionContext: oneSession,
        selectedTemplate: template
    ))
    #expect(appliedTemplate.source.kind == .savedTemplate)
    #expect(appliedTemplate.source.templateID == template.id)
    #expect(AppModel.oneSessionContextAfterStartAttempt(
        oneSession,
        succeeded: true,
        appliedContext: appliedTemplate
    ) == oneSession)
}

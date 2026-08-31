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

@MainActor
@Test func malformedOptionalTemplatesDoNotEscapeBootstrapLoading() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let store = CallContextTemplateStore(baseURL: root)
    try FileManager.default.createDirectory(at: await store.directoryURL, withIntermediateDirectories: true)
    try Data("not valid JSON".utf8).write(to: await store.templatesURL)
    let model = AppModel(contextTemplateStore: store, automaticallyBootstrap: false)

    let warning = await model.loadContextTemplatesForBootstrap()
    #expect(model.contextTemplates.isEmpty)
    #expect(warning?.contains("templates could not be loaded") == true)
}

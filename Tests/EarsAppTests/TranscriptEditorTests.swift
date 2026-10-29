import AppKit
import EarsCore
import Foundation
import Testing
@testable import Ears

// Synthetic transcript text only; nothing here comes from a recording.
private let sampleTranscript = """
[00:01] Robin: Shall we start with the garden plan?
[00:04] Casey: Yes, the tomatoes need more sun this year.
[00:09] Samantha: I can move the planters on Saturday.
[00:12] Robin?: Maybe the herbs can go by the fence.
[00:15] Sam: Then the budget covers new soil too.
[00:19] Casey: Agreed, let us order it this week.
"""

private let sampleNames = ["Robin", "Casey", "Samantha", "Sam"]

private final class EditLog {
    var texts: [String] = []
}

@MainActor
private final class EditorHarness {
    let editor = TranscriptEditorCoordinator()
    let window: NSWindow
    let log = EditLog()
    private(set) var documentID = UUID()
    private(set) var isEditable = true
    private(set) var speakerNames = sampleNames
    private(set) var highlights: [SpeakerHighlight] = []
    var modelUndo: TranscriptModelAction?
    var modelRedo: TranscriptModelAction?

    init(text: String = sampleTranscript, width: CGFloat = 560, height: CGFloat = 220) {
        _ = NSApplication.shared
        // Off screen and never ordered in: nothing appears on the display.
        window = NSWindow(
            contentRect: NSRect(x: -20_000, y: -20_000, width: width, height: height),
            styleMask: [.titled, .resizable],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        let content = NSView(frame: NSRect(x: 0, y: 0, width: width, height: height))
        window.contentView = content
        editor.scrollView.frame = content.bounds
        editor.scrollView.autoresizingMask = [.width, .height]
        content.addSubview(editor.scrollView)
        let log = log
        editor.onEdit = { log.texts.append($0) }
        update(text: text)
        editor.scrollView.layoutSubtreeIfNeeded()
    }

    var text: String { editor.textView.string }

    func update(
        text: String,
        documentID: UUID? = nil,
        isEditable: Bool? = nil,
        speakerNames: [String]? = nil,
        highlights: [SpeakerHighlight]? = nil
    ) {
        if let documentID { self.documentID = documentID }
        if let isEditable { self.isEditable = isEditable }
        if let speakerNames { self.speakerNames = speakerNames }
        if let highlights { self.highlights = highlights }
        editor.update(
            text: text,
            documentID: self.documentID,
            isEditable: self.isEditable,
            speakerNames: self.speakerNames,
            highlights: self.highlights,
            modelUndo: modelUndo,
            modelRedo: modelRedo
        )
        endEvent()
    }

    /// Lets the run loop turn once, as it does after each event in the app,
    /// which closes the undo group so every step here undoes separately.
    func endEvent() {
        RunLoop.current.run(mode: .default, before: Date(timeIntervalSinceNow: 0.02))
    }

    /// Types as the keyboard would, at `location` or the current selection.
    func type(_ string: String, at location: Int? = nil) {
        window.makeFirstResponder(editor.textView)
        if let location { editor.textView.setSelectedRange(NSRange(location: location, length: 0)) }
        editor.textView.insertText(string, replacementRange: NSRange(location: NSNotFound, length: 0))
        endEvent()
    }

    func expectedRanges(for name: String, in text: String? = nil) -> [NSRange] {
        TranscriptFormatter.speakerLineRanges(
            in: text ?? self.text,
            speakerNames: speakerNames + highlights.map(\.name)
        )[name] ?? []
    }
}

/// Waits for work the editor defers to the main actor, which other tests
/// running alongside may delay.
@MainActor
private func eventually(_ predicate: () -> Bool) async throws {
    for _ in 0..<500 {
        if predicate() { return }
        try await Task.sleep(for: .milliseconds(10))
    }
    #expect(predicate())
}

private func renamingLabel(_ old: String, to new: String, in text: String) -> String {
    TranscriptFormatter.replacingSpeakerName(in: text, oldName: old, newName: new)
}

// MARK: Configuration

@MainActor
@Test func transcriptEditorIsAPlainTextViewWithTheFindBar() {
    let harness = EditorHarness()
    let textView = harness.editor.textView
    #expect(textView.string == sampleTranscript)
    #expect(textView.usesFindBar)
    #expect(textView.isIncrementalSearchingEnabled)
    #expect(!textView.isRichText)
    #expect(!textView.importsGraphics)
    #expect(textView.allowsUndo)
    #expect(textView.undoManager === harness.editor.undoManager)
    #expect(!textView.isAutomaticQuoteSubstitutionEnabled)
    #expect(!textView.isAutomaticDashSubstitutionEnabled)
    #expect(!textView.isAutomaticTextReplacementEnabled)
    #expect(!textView.isAutomaticSpellingCorrectionEnabled)
    #expect(!textView.isContinuousSpellCheckingEnabled)
    #expect(textView.font == NSFont.monospacedSystemFont(ofSize: NSFont.systemFontSize, weight: .regular))
    #expect(textView.textContainer?.widthTracksTextView == true)
    #expect(textView.layoutManager != nil)
    #expect(harness.editor.scrollView.documentView === textView)
    #expect(harness.log.texts.isEmpty)
    #expect(!harness.editor.undoManager.canUndo)
}

@MainActor
@Test func transcriptEditorFollowsTheEditableFlagButStaysSelectable() {
    let harness = EditorHarness()
    harness.update(text: sampleTranscript, isEditable: false)
    #expect(!harness.editor.textView.isEditable)
    #expect(harness.editor.textView.isSelectable)
    harness.update(text: sampleTranscript, isEditable: true)
    #expect(harness.editor.textView.isEditable)
}

// MARK: Model sync

@MainActor
@Test func typingReportsEachEditOnceWithoutAFeedbackLoop() {
    let harness = EditorHarness()
    let end = (sampleTranscript as NSString).length
    harness.type(" Extra", at: end)
    #expect(harness.log.texts == [sampleTranscript + " Extra"])
    #expect(harness.editor.undoManager.canUndo)

    // The model publishing the same text back changes nothing.
    let selection = harness.editor.textView.selectedRange()
    harness.update(text: harness.log.texts[0])
    harness.update(text: harness.log.texts[0])
    #expect(harness.text == sampleTranscript + " Extra")
    #expect(harness.editor.textView.selectedRange() == selection)
    #expect(harness.log.texts.count == 1)
    #expect(harness.editor.undoManager.canUndo)
}

@MainActor
@Test func externalChangesStartAFreshUndoHistory() {
    let harness = EditorHarness()
    let end = (sampleTranscript as NSString).length
    harness.type(" Typed", at: end)
    let typed = sampleTranscript + " Typed"
    #expect(harness.log.texts == [typed])

    // Undo waits while the editor is locked, as while a rename runs.
    harness.update(text: typed, isEditable: false)
    #expect(!harness.editor.undoManager.canUndo)
    harness.editor.undoManager.undo()
    #expect(harness.text == typed)

    // The rename publishes relabelled text. Undoing it would bring back a
    // label no speaker has, so it cannot be undone, nor can the typing
    // before it.
    let renamed = renamingLabel("Casey", to: "Quinn", in: typed)
    harness.update(text: renamed)
    #expect(harness.text == renamed)
    #expect(!harness.editor.textView.isEditable)
    harness.update(text: renamed, isEditable: true)
    #expect(!harness.editor.undoManager.canUndo)
    #expect(!harness.editor.undoManager.canRedo)
    harness.editor.undoManager.undo()
    #expect(harness.text == renamed)
    #expect(harness.log.texts == [typed])

    // Typing after it is undoable as far as the relabelled text.
    harness.type(" More", at: (renamed as NSString).length)
    #expect(harness.log.texts.last == renamed + " More")
    harness.editor.undoManager.undo()
    #expect(harness.text == renamed)
    #expect(harness.log.texts.last == renamed)
    #expect(!harness.editor.undoManager.canUndo)
}

@MainActor
@Test func undoAfterARenameKeepsTheLabelsTheSpeakersHave() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let store = SessionStore(baseURL: root)
    var session = TranscriptSession(status: .ready, segments: [
        TranscriptSegment(
            source: .others, startOffset: 1, endOffset: 3, text: "first synthetic remark", isFinal: true,
            speakerAssignment: SpeakerAssignment(speakerID: "remote-1", confidence: .high)
        ),
        TranscriptSegment(
            source: .others, startOffset: 4, endOffset: 6, text: "second synthetic remark", isFinal: true,
            speakerAssignment: SpeakerAssignment(speakerID: "remote-2", confidence: .high)
        ),
    ])
    session.speakerNames = ["remote-1": "Alex"]
    try await store.save(session)
    let model = AppModel(sessionStore: store, automaticallyBootstrap: false)
    model.selectHistory(session)

    // The editor wired to the model as the transcript window wires it.
    let harness = EditorHarness(text: model.editedTranscript)
    func render() {
        harness.modelUndo = model.speakerChangeUndoAction
        harness.modelRedo = model.speakerChangeRedoAction
        harness.update(
            text: model.editedTranscript,
            documentID: model.currentSession?.id,
            isEditable: model.canEditTranscript
        )
    }
    harness.editor.onEdit = { model.setTranscriptFromEditor($0) }
    render()
    #expect(harness.text.contains("Alex: first synthetic remark"))

    harness.type(" typed", at: (harness.text as NSString).length)
    #expect(model.editedTranscript.hasSuffix("second synthetic remark typed"))

    model.renameSpeaker("remote-1", to: "Sam")
    render()
    try await eventually { !model.isRenamingSpeaker }
    render()
    #expect(harness.text == model.editedTranscript)
    #expect(harness.text.contains("Sam: first synthetic remark"))

    // Undo takes back the rename, name and labels together. Pressing it a
    // few times, as to take back typos, does not reach the typing from
    // before the rename, which undo would put back under the old labels.
    #expect(harness.editor.undoManager.undoMenuItemTitle == "Undo Rename Speaker")
    harness.editor.undoManager.undo()
    render()
    // Further presses wait while the undo is saved, rather than repeat it.
    #expect(!harness.editor.undoManager.canUndo)
    harness.editor.undoManager.undo()
    harness.editor.undoManager.undo()
    try await eventually { !model.isRenamingSpeaker }
    render()
    #expect(harness.text.contains("Alex: first synthetic remark"))
    #expect(harness.text.hasSuffix("second synthetic remark typed"))
    #expect(model.currentSession?.speakerNames["remote-1"] == "Alex")
    #expect(!harness.editor.undoManager.canUndo)

    harness.editor.undoManager.redo()
    try await eventually { !model.isRenamingSpeaker }
    render()
    #expect(harness.text.contains("Sam: first synthetic remark"))
    #expect(model.currentSession?.speakerNames["remote-1"] == "Sam")

    // So the labels switch and a later rename still find every line.
    model.renameSpeaker("remote-1", to: "Robin")
    try await eventually { !model.isRenamingSpeaker }
    render()
    #expect(harness.text.contains("Robin: first synthetic remark"))
    #expect(!harness.text.contains("Sam:"))
    model.setDiarizationEnabled(false)
    try await eventually { !model.isUpdatingDiarization }
    render()
    #expect(!harness.text.contains("Robin"))
    #expect(!harness.text.contains("Alex"))
    #expect(try await store.session(id: session.id)?.userEdits == harness.text)
}

@MainActor
@Test func mergingSpeakersKeepsTypingAndRelabelsTheirLines() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let store = SessionStore(baseURL: root)
    var session = TranscriptSession(status: .ready, segments: [
        TranscriptSegment(
            source: .others, startOffset: 1, endOffset: 3, text: "first synthetic remark", isFinal: true,
            speakerAssignment: SpeakerAssignment(speakerID: "remote-1", confidence: .high)
        ),
        TranscriptSegment(
            source: .others, startOffset: 4, endOffset: 6, text: "second synthetic remark", isFinal: true,
            speakerAssignment: SpeakerAssignment(speakerID: "remote-2", confidence: .high)
        ),
    ])
    session.speakerNames = ["remote-1": "Alex", "remote-2": "Speaker 2"]
    try await store.save(session)
    let model = AppModel(sessionStore: store, automaticallyBootstrap: false)
    model.selectHistory(session)

    model.setTranscriptFromEditor(model.editedTranscript + " typed")
    model.mergeSpeaker("remote-2", into: "remote-1")
    try await eventually { !model.isRenamingSpeaker }

    #expect(model.editedTranscript == "[00:01] Alex: first synthetic remark\n[00:04] Alex: second synthetic remark typed")
    #expect(model.currentSession?.speakerNames == ["remote-1": "Alex"])
    #expect(model.currentSession?.segments.allSatisfy { $0.speakerAssignment?.speakerID == "remote-1" } == true)
    #expect(try await store.session(id: session.id)?.userEdits == model.editedTranscript)
}

@MainActor
@Test func undoReachesTheModelsChangeUnderTheEditsMadeAfterIt() {
    let harness = EditorHarness()
    harness.type("Typed before. ", at: 0)
    var performed: [String] = []
    harness.modelUndo = TranscriptModelAction(name: "Merge Speakers", revision: 1) { performed.append("undo") }
    harness.update(text: harness.text)
    let merged = harness.text

    // Edits from before the model's change go with it, even when its text did not change.
    #expect(harness.editor.undoManager.undoMenuItemTitle == "Undo Merge Speakers")
    #expect(harness.editor.textView.window?.firstResponder === harness.editor.textView)

    harness.type("Typed after. ", at: 0)
    #expect(harness.editor.undoManager.undoMenuItemTitle != "Undo Merge Speakers")
    harness.editor.undoManager.undo()
    #expect(harness.text == merged)
    #expect(performed.isEmpty)

    harness.editor.undoManager.undo()
    #expect(performed == ["undo"])
    #expect(harness.text == merged)

    // The model took the change back: Redo reaches it once the editor's own redo is used up.
    harness.modelUndo = nil
    harness.modelRedo = TranscriptModelAction(name: "Merge Speakers", revision: 2) { performed.append("redo") }
    harness.update(text: harness.text)
    #expect(!harness.editor.undoManager.canUndo)
    #expect(harness.editor.undoManager.redoMenuItemTitle == "Redo Merge Speakers")
    harness.editor.undoManager.redo()
    #expect(performed == ["undo", "redo"])

    // Nothing reaches the model while the transcript is locked.
    harness.update(text: harness.text, isEditable: false)
    #expect(!harness.editor.undoManager.canRedo)
    harness.editor.undoManager.redo()
    #expect(performed == ["undo", "redo"])
}

@MainActor
@Test func commandZTakesBackASpeakerMergeAndRedoMakesItAgain() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let store = SessionStore(baseURL: root)
    var session = TranscriptSession(status: .ready, segments: [
        TranscriptSegment(
            source: .others, startOffset: 1, endOffset: 3, text: "first synthetic remark", isFinal: true,
            speakerAssignment: SpeakerAssignment(speakerID: "remote-1", confidence: .high)
        ),
        TranscriptSegment(
            source: .others, startOffset: 4, endOffset: 6, text: "second synthetic remark", isFinal: true,
            speakerAssignment: SpeakerAssignment(speakerID: "remote-2", confidence: .high)
        ),
    ])
    session.speakerNames = ["remote-1": "Alex", "remote-2": "Robin"]
    try await store.save(session)
    let model = AppModel(sessionStore: store, automaticallyBootstrap: false)
    model.selectHistory(session)
    let original = model.editedTranscript

    // The editor wired to the model as the transcript window wires it.
    let harness = EditorHarness(text: model.editedTranscript)
    func render() {
        harness.modelUndo = model.speakerChangeUndoAction
        harness.modelRedo = model.speakerChangeRedoAction
        harness.update(
            text: model.editedTranscript,
            documentID: model.currentSession?.id,
            isEditable: model.canEditTranscript
        )
    }
    harness.editor.onEdit = { model.setTranscriptFromEditor($0) }
    render()

    model.mergeSpeaker("remote-2", into: "remote-1")
    try await eventually { !model.isRenamingSpeaker }
    render()
    #expect(harness.text == "[00:01] Alex: first synthetic remark\n[00:04] Alex: second synthetic remark")

    // Typing after the merge is undone first, then the merge.
    harness.type(" typed", at: (harness.text as NSString).length)
    harness.editor.undoManager.undo()
    render()
    #expect(harness.text == "[00:01] Alex: first synthetic remark\n[00:04] Alex: second synthetic remark")
    harness.editor.undoManager.undo()
    render()
    try await eventually { !model.isRenamingSpeaker }
    render()
    #expect(harness.text == original)
    #expect(model.currentSession?.speakerNames == ["remote-1": "Alex", "remote-2": "Robin"])
    #expect(model.currentSession?.segments.last?.speakerAssignment?.speakerID == "remote-2")
    #expect(try await store.session(id: session.id)?.userEdits == original)

    harness.editor.undoManager.redo()
    render()
    try await eventually { !model.isRenamingSpeaker }
    render()
    #expect(harness.text == "[00:01] Alex: first synthetic remark\n[00:04] Alex: second synthetic remark")
    #expect(model.currentSession?.speakerNames == ["remote-1": "Alex"])

    // And undo again after the redo.
    harness.editor.undoManager.undo()
    render()
    try await eventually { !model.isRenamingSpeaker }
    render()
    #expect(harness.text == original)
    #expect(!model.canUndoSpeakerChange)
    #expect(model.canRedoSpeakerChange)

    // Typing ends the chance to redo.
    harness.type(" typed", at: (harness.text as NSString).length)
    #expect(!model.canRedoSpeakerChange)
}

/// A view that takes focus without being a text view, as the sidebar list does.
private final class FocusableView: NSView {
    override var acceptsFirstResponder: Bool { true }
}

@MainActor
@Test func onlyANewModelChangeTakesFocusAndNotFromAnotherTextField() {
    let harness = EditorHarness()
    let sidebar = FocusableView(frame: NSRect(x: 0, y: 0, width: 10, height: 10))
    let searchField = NSTextField(frame: NSRect(x: 0, y: 20, width: 100, height: 20))
    harness.window.contentView?.addSubview(sidebar)
    harness.window.contentView?.addSubview(searchField)
    harness.window.makeFirstResponder(sidebar)

    // A session shown with a change made before it, as after returning to it.
    harness.modelUndo = TranscriptModelAction(name: "Merge Speakers", revision: 5) {}
    harness.update(text: "[00:00] Ada: Other session", documentID: UUID())
    #expect(harness.window.firstResponder === sidebar)
    harness.type(" typed")
    harness.window.makeFirstResponder(sidebar)
    harness.update(text: harness.text)
    #expect(harness.window.firstResponder === sidebar)
    // The edit stays undoable: nothing new came from the model.
    #expect(harness.editor.undoManager.undoMenuItemTitle != "Undo Merge Speakers")

    // A change made now takes focus from the list.
    harness.modelUndo = TranscriptModelAction(name: "Merge Speakers", revision: 6) {}
    harness.update(text: harness.text)
    #expect(harness.window.firstResponder === harness.editor.textView)

    // But not from a field the user went on to type in.
    harness.window.makeFirstResponder(searchField)
    let fieldEditor = harness.window.firstResponder
    #expect(fieldEditor is NSText)
    harness.modelUndo = TranscriptModelAction(name: "Merge Speakers", revision: 7) {}
    harness.update(text: harness.text)
    #expect(harness.window.firstResponder === fieldEditor)

    // The transcript's own find bar is part of the transcript: Command-Z must reach the change.
    preservingFindPasteboard {
        #expect(harness.editor.performFindAction(.showFindInterface))
        func searchField(in view: NSView?) -> NSSearchField? {
            guard let view else { return nil }
            if let field = view as? NSSearchField { return field }
            return view.subviews.lazy.compactMap { searchField(in: $0) }.first
        }
        let findField = searchField(in: harness.editor.scrollView.findBarView)
        #expect(findField != nil)
        harness.window.makeFirstResponder(findField)
        #expect(harness.window.firstResponder is NSText)
        harness.modelUndo = TranscriptModelAction(name: "Merge Speakers", revision: 8) {}
        harness.update(text: harness.text)
        #expect(harness.window.firstResponder === harness.editor.textView)
    }
}

@MainActor
@Test func undoTakesBackARenameThenAMergeInTurn() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let store = SessionStore(baseURL: root)
    var session = TranscriptSession(status: .ready, segments: [
        TranscriptSegment(
            source: .others, startOffset: 1, endOffset: 3, text: "first synthetic remark", isFinal: true,
            speakerAssignment: SpeakerAssignment(speakerID: "remote-1", confidence: .high)
        ),
        TranscriptSegment(
            source: .others, startOffset: 4, endOffset: 6, text: "second synthetic remark", isFinal: true,
            speakerAssignment: SpeakerAssignment(speakerID: "remote-2", confidence: .high)
        ),
    ])
    session.speakerNames = ["remote-1": "Alex", "remote-2": "Robin"]
    try await store.save(session)
    let model = AppModel(sessionStore: store, automaticallyBootstrap: false)
    model.selectHistory(session)
    let original = model.editedTranscript

    model.renameSpeaker("remote-1", to: "Sam")
    try await eventually { !model.isRenamingSpeaker }
    model.mergeSpeaker("remote-2", into: "remote-1")
    try await eventually { !model.isRenamingSpeaker }
    #expect(model.editedTranscript == "[00:01] Sam: first synthetic remark\n[00:04] Sam: second synthetic remark")
    #expect(model.speakerChangeUndoAction?.name == "Merge Speakers")

    model.undoSpeakerChange()
    try await eventually { !model.isRenamingSpeaker }
    #expect(model.editedTranscript == "[00:01] Sam: first synthetic remark\n[00:04] Robin: second synthetic remark")
    #expect(model.speakerChangeHistory.lastApplied?.undone == true)
    #expect(model.speakerChangeUndoAction?.name == "Rename Speaker")

    model.undoSpeakerChange()
    try await eventually { !model.isRenamingSpeaker }
    #expect(model.editedTranscript == original)
    #expect(model.currentSession?.speakerNames == ["remote-1": "Alex", "remote-2": "Robin"])
    #expect(!model.canUndoSpeakerChange)
    #expect(model.speakerChangeHistory.redo.count == 2)
}

@MainActor
@Test func aMergeTheStoreCanNoLongerUndoClearsTheHistory() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let store = SessionStore(baseURL: root)
    var session = TranscriptSession(status: .ready, segments: [
        TranscriptSegment(
            source: .others, startOffset: 1, endOffset: 3, text: "first synthetic remark", isFinal: true,
            speakerAssignment: SpeakerAssignment(speakerID: "remote-1", confidence: .high)
        ),
        TranscriptSegment(
            source: .others, startOffset: 4, endOffset: 6, text: "second synthetic remark", isFinal: true,
            speakerAssignment: SpeakerAssignment(speakerID: "remote-2", confidence: .high)
        ),
    ])
    session.speakerNames = ["remote-1": "Alex", "remote-2": "Robin"]
    try await store.save(session)
    let model = AppModel(sessionStore: store, automaticallyBootstrap: false)
    model.selectHistory(session)
    model.mergeSpeaker("remote-2", into: "remote-1")
    try await eventually { !model.isRenamingSpeaker }
    #expect(model.canUndoSpeakerChange)

    // Someone took the merged speaker's name since, as another window might have.
    try await store.renameSpeaker(sessionID: session.id, speakerID: "remote-1", to: "Robin")
    model.undoSpeakerChange()
    try await eventually { !model.isRenamingSpeaker }
    #expect(model.statusMessage.hasPrefix("Undo failed"))
    #expect(!model.canUndoSpeakerChange)
    #expect(!model.canRedoSpeakerChange)
}

@MainActor
@Test func externalChangesKeepTheCaretNearWhereItWas() {
    let harness = EditorHarness()
    let text = sampleTranscript as NSString
    let saturdayLocation = text.range(of: "Saturday").location
    harness.editor.textView.setSelectedRange(NSRange(location: saturdayLocation, length: 8))
    let relabelled = renamingLabel("Robin", to: "Robyn Q", in: sampleTranscript)
    harness.update(text: relabelled)
    let selection = harness.editor.textView.selectedRange()
    // One label two characters longer sits above the selection.
    #expect(selection.location == saturdayLocation + 2)
    #expect((harness.text as NSString).substring(with: selection) == "Saturday")
}

/// The line at the top of the editor's visible text, where the line holding
/// the selection sits in the view, and the selected text.
@MainActor
private func viewedPlace(in editor: TranscriptEditorCoordinator) throws -> (topLine: Int, selectionTop: CGFloat, selected: String) {
    let textView = editor.textView
    let layoutManager = try #require(textView.layoutManager)
    let textContainer = try #require(textView.textContainer)
    let text = textView.string as NSString
    let visible = textView.visibleRect
    let origin = textView.textContainerOrigin
    let topGlyph = layoutManager.glyphIndex(for: NSPoint(x: 0, y: visible.minY - origin.y), in: textContainer)
    let topIndex = layoutManager.characterIndexForGlyph(at: topGlyph)
    let topLine = text.substring(to: topIndex).reduce(0) { $1 == "\n" ? $0 + 1 : $0 }
    let selection = textView.selectedRange()
    // A caret at the very end sits on the last character's line.
    let selectionGlyph = layoutManager.glyphIndexForCharacter(at: min(selection.location, max(text.length - 1, 0)))
    let fragment = layoutManager.lineFragmentRect(forGlyphAt: selectionGlyph, effectiveRange: nil)
    return (topLine, fragment.minY + origin.y - visible.minY, text.substring(with: selection))
}

@MainActor
@Test func renamesAndTheLabelsSwitchKeepTheCaretAndScrollOnTheSameLine() throws {
    // Long enough that a label change on every line above the caret moves it
    // by thousands of characters, and a long name wraps those lines.
    let names = ["Robin", "Casey", "Samantha", "Sam"]
    let lines = (0..<600).map { index in
        "[\(TranscriptFormatter.timestamp(TimeInterval(index * 3)))] \(names[index % 4]): synthetic line \(index) about the garden"
    }
    let long = lines.joined(separator: "\n")
    let harness = EditorHarness(text: long)
    let textView = harness.editor.textView
    let text = long as NSString
    // "401" in Casey's line 401, a few lines down the view.
    let word = text.range(of: "401", range: text.range(of: "Casey: synthetic line 401 about"))
    harness.window.makeFirstResponder(textView)
    textView.setSelectedRange(word)
    textView.scrollRangeToVisible(NSRange(location: text.range(of: "line 404 about").location, length: 1))
    harness.endEvent()
    var before = try viewedPlace(in: harness.editor)
    #expect(before.selected == "401")
    #expect(before.topLine > 300 && before.topLine < 401)

    func replace(with newText: String, speakerNames: [String], _ comment: Comment) throws -> (topLine: Int, selectionTop: CGFloat, selected: String) {
        harness.update(text: newText, speakerNames: speakerNames)
        #expect(harness.text == newText, comment)
        let now = harness.text as NSString
        let line = now.substring(with: now.lineRange(for: textView.selectedRange()))
        #expect(line.contains("synthetic line 401 about"), comment)
        let after = try viewedPlace(in: harness.editor)
        #expect(after.selected == "401", comment)
        return after
    }

    // Another speaker, with 101 lines above the caret, gets a name long
    // enough to wrap them. The caret's line stays put on screen.
    let longName = "Robin Quartermaine-Fitzgerald"
    let renamed = renamingLabel("Robin", to: longName, in: long)
    var after = try replace(with: renamed, speakerNames: [longName, "Casey", "Samantha", "Sam"], "renaming another speaker")
    #expect(abs(after.selectionTop - before.selectionTop) < 1, "\(before) \(after)")

    // So it does when the caret's own speaker is renamed...
    let renamedAgain = renamingLabel("Casey", to: "Quinn", in: renamed)
    after = try replace(with: renamedAgain, speakerNames: [longName, "Quinn", "Samantha", "Sam"], "renaming the caret's speaker")
    #expect(abs(after.selectionTop - before.selectionTop) < 1, "\(before) \(after)")

    // ...and when the Speaker labels switch puts the source's label on
    // every line.
    var unlabelled = renamedAgain
    for name in [longName, "Quinn", "Samantha", "Sam"] {
        unlabelled = renamingLabel(name, to: "Others", in: unlabelled)
    }
    #expect(!unlabelled.contains("Quinn"))
    after = try replace(with: unlabelled, speakerNames: [], "hiding speaker labels")
    #expect(abs(after.selectionTop - before.selectionTop) < 1, "\(before) \(after)")

    // With the caret scrolled out of view, the line at the top stays.
    let now = harness.text as NSString
    textView.scrollRangeToVisible(NSRange(location: now.range(of: "line 200 about").location, length: 1))
    harness.endEvent()
    before = try viewedPlace(in: harness.editor)
    #expect(before.topLine < 200)
    let relabelled = renamingLabel("Others", to: longName, in: unlabelled)
    after = try replace(with: relabelled, speakerNames: [longName], "showing speaker labels")
    #expect(after.topLine == before.topLine, "\(before) \(after)")
    #expect(harness.log.texts.isEmpty)
}

@MainActor
@Test func relabelsThatShortenTheTextKeepAnAnchorNearTheEnd() throws {
    // The anchor is placed after the text view's text has changed, so these
    // read the old text's last lines only if the placement kept a copy of it
    // rather than the view's live storage, which by then is shorter.
    func transcript(_ count: Int, _ name: (Int) -> String) -> String {
        (0..<count).map { index in
            "[\(TranscriptFormatter.timestamp(TimeInterval(index * 3)))] \(name(index)): synthetic line \(index) about the garden"
        }.joined(separator: "\n")
    }

    // The caret at the very end, in view, where a note gets typed, and one
    // of two speakers renamed to something shorter.
    let twoSpeakers = transcript(30) { "Speaker \($0 % 2 + 1)" }
    var harness = EditorHarness(text: twoSpeakers)
    defer { harness.window.close() }
    var textView = harness.editor.textView
    harness.window.makeFirstResponder(textView)
    let end = (twoSpeakers as NSString).length
    textView.setSelectedRange(NSRange(location: end, length: 0))
    textView.scrollRangeToVisible(NSRange(location: end, length: 0))
    harness.endEvent()
    var before = try viewedPlace(in: harness.editor)
    #expect(before.topLine > 15)
    let renamed = renamingLabel("Speaker 1", to: "Jo", in: twoSpeakers)
    harness.update(text: renamed, speakerNames: ["Jo", "Speaker 2"])
    #expect(harness.text == renamed)
    #expect(textView.selectedRange() == NSRange(location: (renamed as NSString).length, length: 0))
    var after = try viewedPlace(in: harness.editor)
    #expect(after.topLine == before.topLine, "renaming: \(before) \(after)")
    #expect(harness.log.texts.isEmpty)

    // The caret at the top, out of view with the view scrolled to the end,
    // and the Speaker labels switch turning a long name into the source's
    // label on every line.
    let longName = "Alexandra Richardson"
    let oneSpeaker = transcript(200) { _ in longName }
    harness.window.close()
    harness = EditorHarness(text: oneSpeaker)
    textView = harness.editor.textView
    harness.window.makeFirstResponder(textView)
    textView.setSelectedRange(NSRange(location: 0, length: 0))
    textView.scrollToEndOfDocument(nil)
    harness.endEvent()
    before = try viewedPlace(in: harness.editor)
    #expect(before.topLine > 150)
    let unlabelled = renamingLabel(longName, to: "Others", in: oneSpeaker)
    harness.update(text: unlabelled, speakerNames: [])
    #expect(harness.text == unlabelled)
    #expect(textView.selectedRange() == NSRange(location: 0, length: 0))
    after = try viewedPlace(in: harness.editor)
    #expect(after.topLine == before.topLine, "hiding labels: \(before) \(after)")
    #expect(harness.log.texts.isEmpty)
}

@Test func textPlacementKeepsPlacesOnTheirLinesAndWords() {
    let old = "[00:01] Robin: one\n[00:04] Casey: two\n[00:09] Robin: three" as NSString
    let new = "[00:01] Robyn Q: one\n[00:04] Casey: two\n[00:09] Robyn Q: three" as NSString
    let placement = TextPlacement(from: old, to: new)
    func place(_ word: String, in text: NSString, from start: Int = 0) -> Int {
        text.range(of: word, range: NSRange(location: start, length: text.length - start)).location
    }
    // Words after a changed label move with it, on their own line...
    #expect(placement.place(place("one", in: old)) == place("one", in: new))
    #expect(placement.place(place("two", in: old)) == place("two", in: new))
    #expect(placement.place(place("three", in: old)) == place("three", in: new))
    #expect(placement.place(old.length) == new.length)
    // ...places before the change in a line stay...
    #expect(placement.place(0) == 0)
    #expect(placement.place(place("Rob", in: old, from: 20)) == place("Rob", in: new, from: 22))
    // ...and a place inside a changed label stays inside the new one.
    let insideOld = place("Robin", in: old) + 4
    let newLabel = (new as NSString).range(of: "Robyn Q")
    #expect(NSLocationInRange(placement.place(insideOld), newLabel))

    // With lines added or removed, a place moves across the one span that
    // changed.
    let joined = TextPlacement(from: "a\nb\nc" as NSString, to: "a b\nc" as NSString)
    #expect(joined.place(4) == 4)
    #expect(joined.place(0) == 0)
}

@MainActor
@Test func loadingAnotherSessionStartsAFreshUndoHistory() {
    let harness = EditorHarness()
    harness.type(" Typed", at: 0)
    #expect(harness.editor.undoManager.canUndo)

    let other = "[00:02] Casey: A different synthetic session."
    harness.update(text: other, documentID: UUID())
    #expect(harness.text == other)
    #expect(!harness.editor.undoManager.canUndo)
    #expect(harness.editor.textView.selectedRange() == NSRange(location: 0, length: 0))
    #expect(harness.log.texts.count == 1)

    // Same text, new session: still a fresh history.
    harness.type("X", at: 0)
    harness.update(text: harness.text, documentID: UUID())
    #expect(!harness.editor.undoManager.canUndo)
}

@MainActor
@Test func markedTextIsNotClobberedByModelUpdates() async throws {
    let harness = EditorHarness()
    let end = (sampleTranscript as NSString).length
    harness.editor.textView.window?.makeFirstResponder(harness.editor.textView)
    harness.editor.textView.setSelectedRange(NSRange(location: end, length: 0))
    harness.editor.textView.setMarkedText(
        " ka",
        selectedRange: NSRange(location: 3, length: 0),
        replacementRange: NSRange(location: NSNotFound, length: 0)
    )
    #expect(harness.editor.textView.hasMarkedText())
    // Uncommitted composition is not saved.
    #expect(harness.log.texts.isEmpty)

    // Unrelated republishing of the model's text leaves the composition alone.
    harness.update(text: sampleTranscript)
    #expect(harness.editor.textView.hasMarkedText())
    #expect(harness.text == sampleTranscript + " ka")

    // A real change waits for the composition to finish.
    let renamed = renamingLabel("Casey", to: "Quinn", in: sampleTranscript)
    harness.update(text: renamed)
    #expect(harness.editor.textView.hasMarkedText())
    #expect(harness.text == sampleTranscript + " ka")

    // The committed text is kept with the rename, and saved: the rename
    // cannot be undone to get it back.
    harness.editor.textView.insertText(" か", replacementRange: NSRange(location: NSNotFound, length: 0))
    harness.endEvent()
    #expect(!harness.editor.textView.hasMarkedText())
    try await eventually { harness.text == renamed + " か" }
    #expect(harness.log.texts == [renamed + " か"])
    harness.update(text: renamed + " か")
    #expect(harness.text == renamed + " か")
    #expect(!harness.editor.undoManager.canUndo)
}

@MainActor
@Test func aCompositionThatClashesWithWaitingTextGivesWay() async throws {
    let harness = EditorHarness()
    let text = sampleTranscript as NSString
    // Composing inside Casey's label, which a rename then rewrites.
    let label = text.range(of: "Casey")
    harness.editor.textView.window?.makeFirstResponder(harness.editor.textView)
    harness.editor.textView.setSelectedRange(NSRange(location: label.location + 2, length: 0))
    harness.editor.textView.setMarkedText(
        "ka",
        selectedRange: NSRange(location: 2, length: 0),
        replacementRange: NSRange(location: NSNotFound, length: 0)
    )
    let renamed = renamingLabel("Casey", to: "Quinn", in: sampleTranscript)
    harness.update(text: renamed)
    harness.editor.textView.insertText("か", replacementRange: NSRange(location: NSNotFound, length: 0))
    harness.endEvent()
    try await eventually { harness.text == renamed }
    #expect(harness.log.texts.isEmpty)
}

@MainActor
@Test func textArrivingAsACompositionEndsWaitsToMergeWithIt() async throws {
    let harness = EditorHarness()
    let end = (sampleTranscript as NSString).length
    harness.editor.textView.window?.makeFirstResponder(harness.editor.textView)
    harness.editor.textView.setSelectedRange(NSRange(location: end, length: 0))
    harness.editor.textView.setMarkedText(
        " ka",
        selectedRange: NSRange(location: 3, length: 0),
        replacementRange: NSRange(location: NSNotFound, length: 0)
    )
    let renamed = renamingLabel("Casey", to: "Quinn", in: sampleTranscript)
    harness.update(text: renamed)
    harness.editor.textView.insertText(" か", replacementRange: NSRange(location: NSNotFound, length: 0))
    // Newer model text lands before the committed composition is reported.
    let relabelled = renamingLabel("Robin", to: "Rowan", in: renamed)
    harness.editor.update(
        text: relabelled,
        documentID: harness.documentID,
        isEditable: true,
        speakerNames: sampleNames,
        highlights: []
    )
    #expect(harness.log.texts.isEmpty)
    harness.endEvent()
    try await eventually { harness.text == relabelled + " か" }
    #expect(harness.log.texts == [relabelled + " か"])
}

@Test func mergingKeepsTypingAndRelabellingThatTouchDifferentText() {
    let base = "[00:01] Casey: one\n[00:04] Robin: two\n[00:09] Casey: three"
    let relabelled = "[00:01] Quinn: one\n[00:04] Robin: two\n[00:09] Quinn: three"
    let merge = TranscriptEditorCoordinator.merging

    // Typing in a line the other side left alone, or in the words of a line
    // it relabelled.
    #expect(merge("[00:01] Casey: one\n[00:04] Robin: two!\n[00:09] Casey: three", relabelled, base)
        == "[00:01] Quinn: one\n[00:04] Robin: two!\n[00:09] Quinn: three")
    #expect(merge("[00:01] Casey: one more\n[00:04] Robin: two\n[00:09] Casey: three", relabelled, base)
        == "[00:01] Quinn: one more\n[00:04] Robin: two\n[00:09] Quinn: three")
    // A change before the relabelled span is not shifted; one after it is.
    #expect(merge("[00:02] Casey: one", "[00:01] Samantha: one", "[00:01] Casey: one")
        == "[00:02] Samantha: one")
    #expect(merge("[00:01] Casey: once", "[00:01] Samantha: one", "[00:01] Casey: one")
        == "[00:01] Samantha: once")
    // No change on our side, or the same change on both, is theirs.
    #expect(merge(base, relabelled, base) == relabelled)
    #expect(merge(relabelled, relabelled, base) == relabelled)
    // Composed characters stay whole.
    #expect(merge("[00:01] Casey: one 😀", "[00:01] Quinn: one", "[00:01] Casey: one")
        == "[00:01] Quinn: one 😀")

    // Changes to the same span, or to the number of lines, do not merge.
    #expect(merge("[00:01] Cas: one\n[00:04] Robin: two\n[00:09] Casey: three", relabelled, base) == nil)
    #expect(merge(base + "\nfour", relabelled, base) == nil)
    #expect(merge("[00:01] Casey: one", relabelled, base) == nil)
}

@MainActor
@Test func committedCompositionIsSaved() async throws {
    let harness = EditorHarness()
    let end = (sampleTranscript as NSString).length
    harness.editor.textView.window?.makeFirstResponder(harness.editor.textView)
    harness.editor.textView.setSelectedRange(NSRange(location: end, length: 0))
    harness.editor.textView.setMarkedText(
        " ni",
        selectedRange: NSRange(location: 3, length: 0),
        replacementRange: NSRange(location: NSNotFound, length: 0)
    )
    #expect(harness.log.texts.isEmpty)
    // Some input methods end a composition by unmarking the text in place.
    harness.editor.textView.unmarkText()
    try await eventually { !harness.log.texts.isEmpty }
    #expect(harness.log.texts == [sampleTranscript + " ni"])
}

@MainActor
@Test func loadingAnotherSessionDiscardsAComposition() async throws {
    let harness = EditorHarness()
    let end = (sampleTranscript as NSString).length
    harness.editor.textView.window?.makeFirstResponder(harness.editor.textView)
    harness.editor.textView.setSelectedRange(NSRange(location: end, length: 0))
    harness.editor.textView.setMarkedText(
        " ka",
        selectedRange: NSRange(location: 3, length: 0),
        replacementRange: NSRange(location: NSNotFound, length: 0)
    )
    // The model has already made the other session current when the editor
    // loads it, so anything reported now would be saved as that session's
    // text: the old session's words plus the composition.
    let other = "[00:03] Casey: Another synthetic session."
    harness.update(text: other, documentID: UUID())
    #expect(!harness.editor.textView.hasMarkedText())
    #expect(harness.text == other)
    #expect(harness.log.texts.isEmpty)

    // Nor later, once the end of the composition has had its turn.
    try await Task.sleep(for: .milliseconds(50))
    harness.endEvent()
    #expect(harness.log.texts.isEmpty)
    #expect(harness.text == other)
    #expect(!harness.editor.undoManager.canUndo)
}

/// The old session's model text must not outlive its session: loading
/// another one forgets text waiting for a composition and the commit that
/// would apply it. (What the editor reports while it loads is covered by the
/// test above and, through the model, by the one below.)
@MainActor
@Test func loadingAnotherSessionDropsTextWaitingForAComposition() async throws {
    let harness = EditorHarness()
    let end = (sampleTranscript as NSString).length
    harness.editor.textView.window?.makeFirstResponder(harness.editor.textView)
    harness.editor.textView.setSelectedRange(NSRange(location: end, length: 0))
    harness.editor.textView.setMarkedText(
        " ka",
        selectedRange: NSRange(location: 3, length: 0),
        replacementRange: NSRange(location: NSNotFound, length: 0)
    )
    // A rename in the old session waits for the composition to end...
    harness.update(text: renamingLabel("Casey", to: "Quinn", in: sampleTranscript))
    #expect(harness.text == sampleTranscript + " ka")

    // ...and is dropped with it when another session opens.
    let other = "[00:03] Casey: Another synthetic session."
    harness.update(text: other, documentID: UUID())
    try await Task.sleep(for: .milliseconds(50))
    harness.endEvent()
    #expect(harness.text == other)
    #expect(harness.log.texts.isEmpty)
}

@MainActor
@Test func switchingSessionsWhileComposingLeavesTheNextSessionsTextAlone() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let store = SessionStore(baseURL: root)
    let first = TranscriptSession(status: .ready, segments: [
        TranscriptSegment(source: .others, startOffset: 1, endOffset: 3, text: "first synthetic session", isFinal: true),
    ])
    let second = TranscriptSession(status: .ready, segments: [
        TranscriptSegment(source: .others, startOffset: 2, endOffset: 4, text: "second synthetic session", isFinal: true),
    ])
    try await store.save(first)
    try await store.save(second)
    let model = AppModel(sessionStore: store, automaticallyBootstrap: false)
    model.selectHistory(first)

    // The editor wired to the model as the transcript window wires it.
    let harness = EditorHarness(text: model.editedTranscript)
    func render() {
        harness.update(
            text: model.editedTranscript,
            documentID: model.currentSession?.id,
            isEditable: model.canEditTranscript
        )
    }
    harness.editor.onEdit = { model.setTranscriptFromEditor($0) }
    render()
    let firstText = model.editedTranscript
    #expect(harness.text == firstText)

    // An input method is composing at the end of the first session's text...
    harness.window.makeFirstResponder(harness.editor.textView)
    harness.editor.textView.setSelectedRange(NSRange(location: (firstText as NSString).length, length: 0))
    harness.editor.textView.setMarkedText(
        " ka",
        selectedRange: NSRange(location: 3, length: 0),
        replacementRange: NSRange(location: NSNotFound, length: 0)
    )

    // ...when the second session opens. SwiftUI makes it current before the
    // editor loads its text, so anything the editor reports while loading
    // would become the second session's edits.
    model.selectHistory(second)
    let secondText = model.editedTranscript
    #expect(secondText.contains("second synthetic session"))
    render()
    #expect(model.editedTranscript == secondText)
    #expect(harness.text == secondText)

    // Nor later, once the end of the composition has had its turn and the
    // window has drawn again.
    try await Task.sleep(for: .milliseconds(50))
    harness.endEvent()
    render()
    #expect(model.currentSession?.id == second.id)
    #expect(model.editedTranscript == secondText)
    #expect(harness.text == secondText)
    try await model.flushTranscriptEdits()
    #expect(try await store.session(id: second.id)?.userEdits.map { $0.contains("first synthetic") } != true)
    #expect(try await store.session(id: first.id)?.userEdits.map { $0.contains(" ka") } != true)
}

@MainActor
@Test func changedRangesNeverSplitComposedCharacters() {
    let change = TranscriptEditorCoordinator.changedRanges(from: "a😀b" as NSString, to: "a😃b" as NSString)
    #expect(change.old == NSRange(location: 1, length: 2))
    #expect(change.new == NSRange(location: 1, length: 2))

    let insertion = TranscriptEditorCoordinator.changedRanges(from: "abc" as NSString, to: "abXc" as NSString)
    #expect(insertion.old == NSRange(location: 2, length: 0))
    #expect(insertion.new == NSRange(location: 2, length: 1))

    let repeated = TranscriptEditorCoordinator.changedRanges(from: "aaa" as NSString, to: "aaaa" as NSString)
    #expect(repeated.old.length == 0)
    #expect(repeated.new.length == 1)

    let same = TranscriptEditorCoordinator.changedRanges(from: "same" as NSString, to: "same" as NSString)
    #expect(same.old.length == 0 && same.new.length == 0)
}

// MARK: Highlights

@MainActor
@Test func highlightsColourEachChosenSpeakersLinesWithoutEditingTheText() {
    let harness = EditorHarness()
    let robin = SpeakerHighlightPalette.color(at: 0)
    let samantha = SpeakerHighlightPalette.color(at: 2)
    harness.update(text: sampleTranscript, highlights: [
        SpeakerHighlight(name: "Robin", color: robin),
        SpeakerHighlight(name: "Samantha", color: samantha),
    ])

    let text = sampleTranscript as NSString
    let expected = [
        (text.range(of: "[00:01] Robin: Shall we start with the garden plan?"), robin),
        (text.range(of: "[00:09] Samantha: I can move the planters on Saturday."), samantha),
        (text.range(of: "[00:12] Robin?: Maybe the herbs can go by the fence."), robin),
    ]
    let actual = harness.editor.highlightedRanges
    #expect(actual.map(\.range) == expected.map(\.0))
    #expect(zip(actual.map(\.color), expected.map(\.1)).allSatisfy { $0 === $1 })
    // "Sam" is not "Samantha", and nothing about the document changed.
    #expect(harness.text == sampleTranscript)
    #expect(!harness.editor.textStorageHasBackgroundColor)
    #expect(!harness.editor.undoManager.canUndo)
    #expect(harness.log.texts.isEmpty)

    harness.update(text: sampleTranscript, highlights: [])
    #expect(harness.editor.highlightedRanges.isEmpty)
}

@MainActor
@Test func highlightsFollowARenamedSpeaker() {
    let harness = EditorHarness()
    let color = SpeakerHighlightPalette.color(at: 1)
    harness.update(text: sampleTranscript, highlights: [SpeakerHighlight(name: "Casey", color: color)])
    let before = harness.editor.highlightedRanges.map(\.range)
    #expect(before.count == 2)

    let renamed = renamingLabel("Casey", to: "Quinn", in: sampleTranscript)
    harness.update(
        text: renamed,
        speakerNames: ["Robin", "Quinn", "Samantha", "Sam"],
        highlights: [SpeakerHighlight(name: "Quinn", color: color)]
    )
    #expect(harness.editor.highlightedRanges.map(\.range) == harness.expectedRanges(for: "Quinn"))
    #expect(harness.editor.highlightedRanges.count == 2)
}

@MainActor
@Test func highlightsSurviveTypingAndCatchUpAfterAPause() async throws {
    let harness = EditorHarness()
    let color = SpeakerHighlightPalette.color(at: 0)
    harness.update(text: sampleTranscript, highlights: [SpeakerHighlight(name: "Robin", color: color)])
    let text = sampleTranscript as NSString
    let firstLine = text.range(of: "[00:01] Robin: Shall we start with the garden plan?")

    // Typing inside a highlighted line keeps the whole line coloured at once.
    let inside = firstLine.location + 20
    harness.type("very ", at: inside)
    let grown = NSRange(location: firstLine.location, length: firstLine.length + 5)
    #expect(harness.editor.highlightedRanges.first?.range == grown)

    // A new line for the speaker is picked up once typing pauses.
    let end = (harness.text as NSString).length
    harness.type("\n[00:22] Robin: One more synthetic line.", at: end)
    try await Task.sleep(for: TranscriptEditorCoordinator.highlightRefreshDelay)
    try await eventually { harness.editor.highlightedRanges.count == 3 }
    #expect(harness.editor.highlightedRanges.map(\.range) == harness.expectedRanges(for: "Robin"))
    #expect(harness.editor.highlightedRanges.count == 3)
}

@MainActor
@Test func highlightsSurviveScrollingALongTranscript() throws {
    let lines = (0..<2_000).map { index in
        "[\(TranscriptFormatter.timestamp(TimeInterval(index * 3)))] \(sampleNames[index % 4]): synthetic line \(index)"
    }
    let long = lines.joined(separator: "\n")
    let harness = EditorHarness(text: long)
    let color = SpeakerHighlightPalette.color(at: 3)
    harness.update(text: long, highlights: [SpeakerHighlight(name: "Sam", color: color)])
    #expect(harness.editor.highlightedRanges.count == 500)

    harness.editor.textView.scrollRangeToVisible(NSRange(location: (long as NSString).length, length: 0))
    harness.editor.textView.scrollRangeToVisible(NSRange(location: 0, length: 0))
    #expect(harness.editor.highlightedRanges.count == 500)
    #expect(harness.editor.highlightedRanges.map(\.range) == harness.expectedRanges(for: "Sam"))

    // A selection of the whole transcript, drawn in each highlighted line's
    // selected shade, stays quick to draw.
    harness.window.makeFirstResponder(harness.editor.textView)
    harness.editor.textView.selectAll(nil)
    let textView = harness.editor.textView
    let visible = textView.visibleRect
    let rep = try #require(textView.bitmapImageRepForCachingDisplay(in: visible))
    let clock = ContinuousClock()
    let elapsed = clock.measure {
        for _ in 0..<20 { textView.cacheDisplay(in: visible, to: rep) }
    }
    #expect(elapsed < .seconds(2))
}

@MainActor
@Test func speakerHighlightPaletteKeepsTextReadableInBothAppearances() throws {
    for appearanceName in [NSAppearance.Name.aqua, .darkAqua] {
        let appearance = try #require(NSAppearance(named: appearanceName))
        var ratios: [Double] = []
        appearance.performAsCurrentDrawingAppearance {
            let text = NSColor.textColor.usingColorSpace(.sRGB)!
            let background = NSColor.textBackgroundColor.usingColorSpace(.sRGB)!
            for color in SpeakerHighlightPalette.colors {
                let fill = color.usingColorSpace(.sRGB)!
                let ink = composite(text, over: fill)
                ratios.append(contrastRatio(ink, fill))
                // The tint must still read as a tint against the page.
                #expect(contrastRatio(fill, background) > 1.2)
            }
        }
        #expect(ratios.count == SpeakerHighlightPalette.colors.count)
        #expect(ratios.allSatisfy { $0 >= 7 }, "\(appearanceName.rawValue): \(ratios)")
    }
    #expect(SpeakerHighlightPalette.color(at: 9) === SpeakerHighlightPalette.color(at: 1))
    #expect(SpeakerHighlightPalette.color(at: -1) === SpeakerHighlightPalette.colors.last)
}

/// Neighbouring speakers' colours, and the first three speakers', stay apart
/// with typical vision and when protanopia or deuteranopia is simulated.
@MainActor
@Test func speakerHighlightPaletteKeepsNeighbouringSpeakersApartForColourBlindness() throws {
    let colors = SpeakerHighlightPalette.colors
    for appearanceName in [NSAppearance.Name.aqua, .darkAqua] {
        let appearance = try #require(NSAppearance(named: appearanceName))
        var fills: [NSColor] = []
        appearance.performAsCurrentDrawingAppearance {
            fills = colors.map { $0.usingColorSpace(.sRGB)! }
        }
        for vision in ColourVision.allCases {
            let labs = fills.map { vision.simulatedLab(of: $0) }
            for index in labs.indices {
                let next = (index + 1) % labs.count
                let distance = ciede2000(labs[index], labs[next])
                #expect(distance >= 15, "\(appearanceName.rawValue) \(vision): colours \(index) and \(next) differ by \(distance)")
            }
            for (first, second) in [(0, 1), (0, 2), (1, 2)] {
                let distance = ciede2000(labs[first], labs[second])
                #expect(distance >= 10, "\(appearanceName.rawValue) \(vision): colours \(first) and \(second) differ by \(distance)")
            }
        }
    }
}

/// Dichromat simulation after Machado, Oliveira and Fernandes (2009), at full
/// severity, applied to linear sRGB.
private enum ColourVision: CaseIterable {
    case typical, protanopia, deuteranopia

    private var matrix: [[Double]] {
        switch self {
        case .typical:
            [[1, 0, 0], [0, 1, 0], [0, 0, 1]]
        case .protanopia:
            [[0.152286, 1.052583, -0.204868], [0.114503, 0.786281, 0.099216], [-0.003882, -0.048116, 1.051998]]
        case .deuteranopia:
            [[0.367322, 0.860646, -0.227968], [0.280085, 0.672501, 0.047413], [-0.011820, 0.042940, 0.968881]]
        }
    }

    /// CIELAB (D65) of `color` as this vision sees it.
    func simulatedLab(of color: NSColor) -> (l: Double, a: Double, b: Double) {
        func linear(_ component: CGFloat) -> Double {
            let value = Double(component)
            return value <= 0.04045 ? value / 12.92 : pow((value + 0.055) / 1.055, 2.4)
        }
        let rgb = [linear(color.redComponent), linear(color.greenComponent), linear(color.blueComponent)]
        let seen = matrix.map { row in min(max(zip(row, rgb).map(*).reduce(0, +), 0), 1) }
        let xyz = [
            0.4124564 * seen[0] + 0.3575761 * seen[1] + 0.1804375 * seen[2],
            0.2126729 * seen[0] + 0.7151522 * seen[1] + 0.0721750 * seen[2],
            0.0193339 * seen[0] + 0.1191920 * seen[1] + 0.9503041 * seen[2],
        ]
        let white = [0.95047, 1.0, 1.08883]
        let f = zip(xyz, white).map { value, reference -> Double in
            let t = value / reference
            return t > pow(6.0 / 29, 3) ? cbrt(t) : t / (3 * pow(6.0 / 29, 2)) + 4.0 / 29
        }
        return (116 * f[1] - 16, 500 * (f[0] - f[1]), 200 * (f[1] - f[2]))
    }
}

/// The CIEDE2000 colour difference.
private func ciede2000(_ lhs: (l: Double, a: Double, b: Double), _ rhs: (l: Double, a: Double, b: Double)) -> Double {
    func degrees(_ radians: Double) -> Double { radians * 180 / .pi }
    func radians(_ degrees: Double) -> Double { degrees * .pi / 180 }
    let c1 = hypot(lhs.a, lhs.b)
    let c2 = hypot(rhs.a, rhs.b)
    let meanC = (c1 + c2) / 2
    let g = 0.5 * (1 - sqrt(pow(meanC, 7) / (pow(meanC, 7) + pow(25, 7))))
    let a1 = (1 + g) * lhs.a
    let a2 = (1 + g) * rhs.a
    let c1p = hypot(a1, lhs.b)
    let c2p = hypot(a2, rhs.b)
    func hue(_ b: Double, _ a: Double) -> Double {
        guard a != 0 || b != 0 else { return 0 }
        let h = degrees(atan2(b, a))
        return h < 0 ? h + 360 : h
    }
    let h1 = hue(lhs.b, a1)
    let h2 = hue(rhs.b, a2)
    let deltaL = rhs.l - lhs.l
    let deltaC = c2p - c1p
    var deltaH = 0.0
    if c1p * c2p != 0 {
        deltaH = h2 - h1
        if deltaH > 180 { deltaH -= 360 } else if deltaH < -180 { deltaH += 360 }
    }
    let deltaBigH = 2 * sqrt(c1p * c2p) * sin(radians(deltaH / 2))
    let meanL = (lhs.l + rhs.l) / 2
    let meanCp = (c1p + c2p) / 2
    var meanH = h1 + h2
    if c1p * c2p != 0 {
        if abs(h1 - h2) <= 180 {
            meanH = (h1 + h2) / 2
        } else {
            meanH = h1 + h2 < 360 ? (h1 + h2 + 360) / 2 : (h1 + h2 - 360) / 2
        }
    }
    let t = 1 - 0.17 * cos(radians(meanH - 30)) + 0.24 * cos(radians(2 * meanH))
        + 0.32 * cos(radians(3 * meanH + 6)) - 0.20 * cos(radians(4 * meanH - 63))
    let deltaTheta = 30 * exp(-pow((meanH - 275) / 25, 2))
    let rc = 2 * sqrt(pow(meanCp, 7) / (pow(meanCp, 7) + pow(25, 7)))
    let sl = 1 + 0.015 * pow(meanL - 50, 2) / sqrt(20 + pow(meanL - 50, 2))
    let sc = 1 + 0.045 * meanCp
    let sh = 1 + 0.015 * meanCp * t
    let rt = -sin(radians(2 * deltaTheta)) * rc
    return sqrt(pow(deltaL / sl, 2) + pow(deltaC / sc, 2) + pow(deltaBigH / sh, 2)
        + rt * (deltaC / sc) * (deltaBigH / sh))
}

@Test func ciede2000MatchesPublishedValues() {
    // Pairs from Sharma, Wu and Dalal's CIEDE2000 test data.
    #expect(abs(ciede2000((50, 2.6772, -79.7751), (50, 0, -82.7485)) - 2.0425) < 0.0001)
    #expect(abs(ciede2000((50, 2.5, 0), (73, 25, -18)) - 27.1492) < 0.0001)
    #expect(abs(ciede2000((60.2574, -34.0099, 36.2677), (60.4626, -34.1751, 39.4387)) - 1.2644) < 0.0001)
}

@MainActor
@Test func selectedShadesStandApartFromTheirTintsAndKeepTextReadable() throws {
    let palette = SpeakerHighlightPalette.self
    #expect(palette.selectedColors.count == palette.colors.count)
    for appearanceName in [NSAppearance.Name.aqua, .darkAqua] {
        let appearance = try #require(NSAppearance(named: appearanceName))
        let isDark = appearanceName == .darkAqua
        appearance.performAsCurrentDrawingAppearance {
            let text = NSColor.textColor.usingColorSpace(.sRGB)!
            let page = NSColor.textBackgroundColor.usingColorSpace(.sRGB)!
            for (tint, shade) in zip(palette.colors, palette.selectedColors) {
                let fill = tint.usingColorSpace(.sRGB)!
                let selected = shade.usingColorSpace(.sRGB)!
                let label = "\(appearanceName.rawValue): \(selected) for \(fill)"
                // Selected text in a highlighted line shows where it is...
                #expect(contrastRatio(selected, fill) >= 1.45, "\(label)")
                #expect(contrastRatio(selected, page) >= 2, "\(label)")
                // ...darker than the tint in the light appearance and lighter
                // in the dark, as the system's selection is against the page...
                #expect(isDark == (relativeLuminance(selected) > relativeLuminance(fill)), "\(label)")
                // ...and stays readable.
                #expect(contrastRatio(composite(text, over: selected), selected) >= (isDark ? 4.5 : 7), "\(label)")
            }
        }
    }

    // A highlight takes its colour's shade; a colour from elsewhere gets one
    // of its own.
    for index in palette.colors.indices {
        #expect(palette.selectedColor(for: palette.colors[index]) === palette.selectedColors[index])
        let highlight = SpeakerHighlight(name: "Robin", color: palette.color(at: index))
        #expect(highlight.selectedColor === palette.selectedColors[index])
    }
    // This fixed pale tint is a light-appearance fixture. Do not inherit the
    // host Mac's appearance; the dynamic palette is checked in both modes above.
    let lightAppearance = try #require(NSAppearance(named: .aqua))
    lightAppearance.performAsCurrentDrawingAppearance {
        let foreign = NSColor(srgbRed: 0.8, green: 0.9, blue: 0.7, alpha: 1)
        let foreignShade = palette.selectedColor(for: foreign).usingColorSpace(.sRGB)!
        #expect(contrastRatio(foreignShade, foreign) > 1.2)
    }
}

private func composite(_ top: NSColor, over bottom: NSColor) -> NSColor {
    let alpha = top.alphaComponent
    return NSColor(
        srgbRed: top.redComponent * alpha + bottom.redComponent * (1 - alpha),
        green: top.greenComponent * alpha + bottom.greenComponent * (1 - alpha),
        blue: top.blueComponent * alpha + bottom.blueComponent * (1 - alpha),
        alpha: 1
    )
}

private func relativeLuminance(_ color: NSColor) -> Double {
    func linear(_ component: CGFloat) -> Double {
        let value = Double(component)
        return value <= 0.04045 ? value / 12.92 : pow((value + 0.055) / 1.055, 2.4)
    }
    return 0.2126 * linear(color.redComponent) + 0.7152 * linear(color.greenComponent)
        + 0.0722 * linear(color.blueComponent)
}

private func contrastRatio(_ lhs: NSColor, _ rhs: NSColor) -> Double {
    let (a, b) = (relativeLuminance(lhs), relativeLuminance(rhs))
    return (max(a, b) + 0.05) / (min(a, b) + 0.05)
}

@Test func speakerHighlightsFollowAMergeAndItsUndo() {
    let session = UUID()
    // Whichever of the pair was highlighted, undo gives back just that.
    for before: Set<String> in [[], ["remote-1"], ["remote-2"], ["remote-1", "remote-2"]] {
        var selection = SpeakerHighlightSelection()
        for id in before { selection.toggle(id, sessionID: session) }
        selection.toggle("remote-3", sessionID: session)
        selection.merge("remote-2", into: "remote-1", sessionID: session)
        #expect(selection.speakerIDs.contains("remote-1") == !before.isEmpty)
        #expect(!selection.speakerIDs.contains("remote-2"))
        selection.unmerge("remote-2", from: "remote-1", sessionID: session)
        #expect(selection.speakerIDs == before.union(["remote-3"]))
    }

    // Once the merged speaker's highlight is changed, the separated lines keep it.
    var selection = SpeakerHighlightSelection()
    selection.toggle("remote-3", sessionID: session)
    selection.merge("remote-2", into: "remote-1", sessionID: session)
    selection.toggle("remote-1", sessionID: session)
    selection.unmerge("remote-2", from: "remote-1", sessionID: session)
    #expect(selection.speakerIDs == ["remote-1", "remote-2", "remote-3"])

    // Another session's merge changes nothing.
    var other = SpeakerHighlightSelection()
    other.toggle("remote-3", sessionID: session)
    other.merge("remote-3", into: "remote-1", sessionID: UUID())
    #expect(other.speakerIDs == ["remote-3"])
}

@Test func speakerHighlightSelectionBelongsToOneSessionWithLabelsShown() {
    let first = UUID()
    let second = UUID()
    var selection = SpeakerHighlightSelection()
    #expect(selection.highlightedSpeakerIDs(sessionID: first, labelsShown: true).isEmpty)

    selection.toggle("remote-1", sessionID: first)
    selection.toggle("remote-2", sessionID: first)
    #expect(selection.highlightedSpeakerIDs(sessionID: first, labelsShown: true) == ["remote-1", "remote-2"])
    #expect(selection.isHighlighted("remote-1", sessionID: first, labelsShown: true))
    // Labels hidden, or another session shown: nothing is highlighted.
    #expect(selection.highlightedSpeakerIDs(sessionID: first, labelsShown: false).isEmpty)
    #expect(selection.highlightedSpeakerIDs(sessionID: second, labelsShown: true).isEmpty)
    #expect(selection.highlightedSpeakerIDs(sessionID: nil, labelsShown: true).isEmpty)

    selection.toggle("remote-1", sessionID: first)
    #expect(selection.highlightedSpeakerIDs(sessionID: first, labelsShown: true) == ["remote-2"])

    // A click in another session starts over there.
    selection.toggle("remote-3", sessionID: second)
    #expect(selection.highlightedSpeakerIDs(sessionID: second, labelsShown: true) == ["remote-3"])
    #expect(selection.highlightedSpeakerIDs(sessionID: first, labelsShown: true).isEmpty)

    selection.clear()
    #expect(selection.highlightedSpeakerIDs(sessionID: second, labelsShown: true).isEmpty)
}

// MARK: Find

/// The find bar reads and writes the system-wide find pasteboard, which other
/// apps share. Tests that show it put the pasteboard back as they found it.
@MainActor
func preservingFindPasteboard(_ body: () throws -> Void) rethrows {
    let pasteboard = NSPasteboard(name: .find)
    let saved = (pasteboard.types ?? []).compactMap { type in
        pasteboard.data(forType: type).map { (type, $0) }
    }
    defer {
        pasteboard.clearContents()
        if !saved.isEmpty {
            pasteboard.declareTypes(saved.map(\.0), owner: nil)
            for (type, data) in saved { pasteboard.setData(data, forType: type) }
        }
    }
    try autoreleasepool { try body() }
}

@MainActor
@Test func findShowsTheFindBarFromAnywhereInTheWindowAndEscapeClosesIt() {
    preservingFindPasteboard {
        let harness = EditorHarness()
        let other = NSTextField(frame: NSRect(x: 0, y: 0, width: 80, height: 20))
        harness.window.contentView?.addSubview(other)
        harness.window.makeFirstResponder(other)
        #expect(!harness.editor.scrollView.isFindBarVisible)

        #expect(harness.editor.performFindAction(.showFindInterface))
        #expect(harness.editor.scrollView.isFindBarVisible)
        let focused = harness.window.firstResponder as? NSView
        #expect(focused === harness.editor.textView || focused?.isDescendant(of: harness.editor.scrollView) == true)

        harness.window.makeFirstResponder(harness.editor.textView)
        harness.editor.textView.cancelOperation(nil)
        #expect(!harness.editor.scrollView.isFindBarVisible)
        harness.window.close()
    }
}

@MainActor
@Test func useSelectionForFindNeedsASelection() {
    let harness = EditorHarness()
    harness.editor.textView.setSelectedRange(NSRange(location: 0, length: 0))
    #expect(!harness.editor.performFindAction(.setSearchString))
}

@MainActor
@Test func findNeedsTheEditorInAWindow() {
    let editor = TranscriptEditorCoordinator()
    editor.update(text: sampleTranscript, documentID: UUID(), isEditable: true, speakerNames: [], highlights: [])
    #expect(!editor.performFindAction(.showFindInterface))
}

@MainActor
@Test func findNextAndPreviousMoveBetweenMatchesFromOutsideTheFindBar() {
    preservingFindPasteboard {
        let harness = EditorHarness()
        defer { harness.window.close() }
        let text = sampleTranscript as NSString
        let first = text.range(of: "the")
        let second = text.range(of: "the", range: NSRange(location: NSMaxRange(first), length: text.length - NSMaxRange(first)))
        #expect(harness.editor.performFindAction(.showFindInterface))

        // With focus back in the text, as after Return in the find field or
        // a click elsewhere, Find Next and Previous walk the matches.
        let elsewhere = NSTextField(frame: NSRect(x: 0, y: 0, width: 80, height: 20))
        harness.window.contentView?.addSubview(elsewhere)
        harness.window.makeFirstResponder(harness.editor.textView)
        harness.editor.textView.setSelectedRange(first)
        #expect(harness.editor.performFindAction(.setSearchString))
        harness.window.makeFirstResponder(elsewhere)
        #expect(harness.editor.performFindAction(.nextMatch))
        #expect(harness.window.firstResponder === harness.editor.textView)
        #expect(harness.editor.textView.selectedRange() == second)
        #expect(harness.editor.performFindAction(.previousMatch))
        #expect(harness.editor.textView.selectedRange() == first)
    }
}

@MainActor
@Test func aRelabelUnderTheOpenFindBarKeepsTheFirstLinesBelowIt() {
    preservingFindPasteboard {
        // Longer than the view, so the clip view does not pull the top back
        // on its own.
        let names = ["Robin", "Casey", "Samantha", "Sam"]
        let long = (0..<200).map { index in
            "[\(TranscriptFormatter.timestamp(TimeInterval(index * 3)))] \(names[index % 4]): synthetic line \(index) about the garden"
        }.joined(separator: "\n")
        let harness = EditorHarness(text: long)
        defer { harness.window.close() }
        let clip = harness.editor.scrollView.contentView
        #expect(harness.editor.performFindAction(.showFindInterface))
        harness.editor.scrollView.layoutSubtreeIfNeeded()
        harness.endEvent()
        // Scrolled to the top, as the Home key does, the first line sits
        // just below the bar.
        harness.editor.textView.scrollToBeginningOfDocument(nil)

        // The bar takes its height off the top of the content, and the top
        // scroll position sits that far above the text's first line.
        let barHeight = clip.contentInsets.top
        #expect(barHeight > 0)
        #expect(abs(clip.bounds.minY + barHeight) < 0.5, "\(clip.bounds) \(barHeight)")
        #expect(harness.editor.textView.selectedRange().location == 0)

        // A rename with the caret on the first line leaves it there...
        let renamed = renamingLabel("Robin", to: "Robyn Q", in: long)
        harness.update(text: renamed, speakerNames: ["Robyn Q", "Casey", "Samantha", "Sam"])
        #expect(harness.text == renamed)
        #expect(abs(clip.bounds.minY + barHeight) < 0.5, "renaming: \(clip.bounds) \(barHeight)")

        // ...and so does the labels switch with the caret out of view, when
        // the top line anchors instead.
        let end = (renamed as NSString).length
        harness.editor.textView.setSelectedRange(NSRange(location: end, length: 0))
        var unlabelled = renamed
        for name in ["Robyn Q", "Casey", "Samantha", "Sam"] {
            unlabelled = renamingLabel(name, to: "Others", in: unlabelled)
        }
        harness.update(text: unlabelled, speakerNames: [])
        #expect(harness.text == unlabelled)
        #expect(abs(clip.bounds.minY + barHeight) < 0.5, "hiding labels: \(clip.bounds) \(barHeight)")

        // Another session opens at its top, below the bar too.
        harness.update(text: long, documentID: UUID(), speakerNames: names)
        #expect(harness.editor.scrollView.isFindBarVisible)
        #expect(abs(clip.bounds.minY + barHeight) < 0.5, "loading: \(clip.bounds) \(barHeight)")
        #expect(harness.log.texts.isEmpty)
    }
}

@MainActor
@Test func highlightsLeaveComposingTextToTheInputMethod() async throws {
    let harness = EditorHarness()
    let color = SpeakerHighlightPalette.color(at: 0)
    harness.update(text: sampleTranscript, highlights: [SpeakerHighlight(name: "Robin", color: color)])
    let firstLine = (sampleTranscript as NSString).range(of: "[00:01] Robin: Shall we start with the garden plan?")
    harness.window.makeFirstResponder(harness.editor.textView)
    harness.editor.textView.setSelectedRange(NSRange(location: NSMaxRange(firstLine), length: 0))
    harness.editor.textView.setMarkedText(
        " ka",
        selectedRange: NSRange(location: 3, length: 0),
        replacementRange: NSRange(location: NSNotFound, length: 0)
    )
    try await Task.sleep(for: TranscriptEditorCoordinator.highlightRefreshDelay + .milliseconds(100))
    #expect(harness.editor.highlightedRanges.first?.range == firstLine)

    harness.editor.textView.insertText(" か", replacementRange: NSRange(location: NSNotFound, length: 0))
    let grown = NSRange(location: firstLine.location, length: firstLine.length + 2)
    #expect(harness.editor.highlightedRanges.first?.range == grown)
    try await eventually { harness.log.texts.last?.hasPrefix("[00:01] Robin: Shall we start with the garden plan? か") == true }
}

@MainActor
@Test func transcriptTextSizeChangesPresentationWithoutEditingOrResettingUndo() {
    let harness = EditorHarness()
    harness.type(" Added note.", at: sampleTranscript.utf16.count)
    let edited = harness.text
    let selection = NSRange(location: 4, length: 8)
    harness.editor.textView.setSelectedRange(selection)
    let editCount = harness.log.texts.count

    harness.editor.update(
        text: edited, documentID: harness.documentID, isEditable: true,
        speakerNames: sampleNames, highlights: [], fontSize: 20
    )
    #expect(harness.text == edited)
    #expect(harness.editor.textView.selectedRange() == selection)
    #expect(harness.log.texts.count == editCount)
    #expect((harness.editor.textView.textStorage?.attribute(.font, at: 0, effectiveRange: nil) as? NSFont)?.pointSize == 20)
    harness.editor.undoManager.undo()
    #expect(harness.text == sampleTranscript)
    harness.type("\nA new paragraph.", at: sampleTranscript.utf16.count)
    let storage = harness.editor.textView.textStorage
    let newCharacter = sampleTranscript.utf16.count + 1
    #expect((storage?.attribute(.font, at: newCharacter, effectiveRange: nil) as? NSFont)?.pointSize == 20)
    #expect((storage?.attribute(.paragraphStyle, at: newCharacter, effectiveRange: nil) as? NSParagraphStyle)?.paragraphSpacing == 5)
}

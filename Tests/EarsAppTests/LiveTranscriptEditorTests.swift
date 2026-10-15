import AppKit
import EarsCore
import SwiftUI
import Testing
@testable import Ears

private func liveSegment(_ index: Int, text: String? = nil, isFinal: Bool = true) -> TranscriptSegment {
    TranscriptSegment(
        source: .others,
        startOffset: TimeInterval(index * 3),
        endOffset: TimeInterval(index * 3 + 2),
        text: text ?? "synthetic line \(index) about the garden",
        isFinal: isFinal
    )
}

@MainActor
private final class LiveEditorHarness {
    let editor = TranscriptEditorCoordinator()
    let window: NSWindow
    var session = TranscriptSession(status: .recording)
    private(set) var presentation: LiveTranscriptPresentation!
    private(set) var edits: [String] = []

    init(segments: [TranscriptSegment], width: CGFloat = 560, height: CGFloat = 180) {
        _ = NSApplication.shared
        window = NSWindow(
            contentRect: NSRect(x: -20_000, y: -20_000, width: width, height: height),
            styleMask: [.titled, .resizable], backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView = editor.scrollView
        editor.onEdit = { [weak self] in self?.edits.append($0) }
        update(segments)
    }

    var textView: NSTextView { editor.textView }
    var text: NSString { textView.string as NSString }
    var selectedText: String { text.substring(with: textView.selectedRange()) }
    var isAtBottom: Bool {
        textView.bounds.maxY - editor.scrollView.contentView.documentVisibleRect.maxY <= 1
    }

    func update(_ segments: [TranscriptSegment]) {
        presentation = LiveTranscriptPresentation(segments: segments, session: session)
        editor.update(
            text: presentation.text,
            documentID: session.id,
            // Even a caller's incorrect editable flag cannot unlock live text.
            isEditable: true,
            speakerNames: [], highlights: [], livePresentation: presentation
        )
    }

    func settle() async throws {
        editor.scrollView.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(30))
        editor.scrollView.layoutSubtreeIfNeeded()
    }

    func close() {
        editor.tearDown()
        window.close()
    }
}

@MainActor
@Test func liveTranscriptCopiesSelectionsAcrossEntriesAndSelectAll() async throws {
    let segments = [liveSegment(0), liveSegment(1, isFinal: false), liveSegment(2)]
    let harness = LiveEditorHarness(segments: segments)
    defer { harness.close() }
    try await harness.settle()
    #expect(!harness.textView.isEditable)
    #expect(harness.textView.isSelectable)
    #expect(harness.window.makeFirstResponder(harness.textView))
    let pasteboard = NSPasteboard.withUniqueName()
    defer { pasteboard.releaseGlobally() }

    let start = harness.text.range(of: "line 0").location
    let end = NSMaxRange(harness.text.range(of: "line 2"))
    let passage = NSRange(location: start, length: end - start)
    harness.textView.setSelectedRange(passage)
    #expect(harness.textView.writeSelection(to: pasteboard, types: harness.textView.writablePasteboardTypes))
    #expect(pasteboard.string(forType: .string) == harness.text.substring(with: passage))
    #expect(pasteboard.string(forType: .string)?.contains("\n[00:03] Others:") == true)

    let general = NSPasteboard.general
    let original = ClipboardSnapshot(pasteboard: general)
    harness.textView.copy(nil)
    let copied = general.string(forType: .string)
    original.restore(to: general, ifUnchanged: general.changeCount)
    #expect(copied == harness.text.substring(with: passage))

    harness.textView.setSelectedRange(harness.text.range(of: "garden"))
    pasteboard.clearContents()
    #expect(harness.textView.writeSelection(to: pasteboard, types: harness.textView.writablePasteboardTypes))
    #expect(pasteboard.string(forType: .string) == "garden")

    harness.textView.selectAll(nil)
    let selected = harness.selectedText
    #expect(selected == harness.presentation.text)
    harness.update(segments + [liveSegment(3)])
    try await harness.settle()
    #expect(harness.selectedText == selected, "An append must not expand Select All to include new text.")
    pasteboard.clearContents()
    #expect(harness.textView.writeSelection(to: pasteboard, types: harness.textView.writablePasteboardTypes))
    #expect(pasteboard.string(forType: .string) == selected)
    #expect(harness.edits.isEmpty)
    #expect(!harness.editor.undoManager.canUndo)
}

@MainActor
@Test func liveTranscriptKeepsSelectionWhenEarlierEntriesChangeAndArrive() async throws {
    var segments = (0..<30).map { liveSegment($0) }
    let harness = LiveEditorHarness(segments: segments)
    defer { harness.close() }
    try await harness.settle()
    let selected = harness.text.range(of: "synthetic line 14 about the garden")
    harness.textView.setSelectedRange(selected)
    harness.textView.scrollRangeToVisible(selected)
    let beforeY = harness.textView.visibleRect.minY

    segments[2].text = String(repeating: "an earlier phrase is revised with more words ", count: 8)
    segments.insert(liveSegment(3, text: "a late-arriving earlier entry"), at: 4)
    segments.append(liveSegment(30))
    harness.update(segments)
    try await harness.settle()
    #expect(harness.selectedText == "synthetic line 14 about the garden")
    #expect(harness.textView.selectedRange() == harness.text.range(of: harness.selectedText))
    #expect(harness.textView.visibleRect.minY > beforeY, "The selected line should move with earlier wrapped text.")
    #expect(!harness.isAtBottom)
    #expect(harness.edits.isEmpty)
}

@MainActor
@Test func liveTranscriptMapsReplacedProvisionalEntriesAndUnicode() async throws {
    let provisional = liveSegment(1, text: "draft planting tomorrow 🌱", isFinal: false)
    let first = liveSegment(0)
    let harness = LiveEditorHarness(segments: [first, provisional])
    defer { harness.close() }
    try await harness.settle()
    harness.textView.setSelectedRange(harness.text.range(of: "planting tomorrow 🌱"))

    let revised = liveSegment(1, text: "corrected draft planting tomorrow 🌱", isFinal: true)
    #expect(revised.id != provisional.id)
    harness.update([first, revised, liveSegment(2)])
    try await harness.settle()
    #expect(harness.selectedText == "planting tomorrow 🌱")

    harness.textView.setSelectedRange(harness.text.range(of: "🌱"))
    var emojiRevision = revised
    emojiRevision.text = "corrected draft planting tomorrow 👩🏽‍🌾"
    harness.update([first, emojiRevision])
    try await harness.settle()
    #expect(harness.selectedText == "👩🏽‍🌾")

    // Removing a selected provisional phrase still leaves valid endpoints.
    harness.update([first])
    try await harness.settle()
    #expect(NSMaxRange(harness.textView.selectedRange()) <= harness.text.length)
    #expect(harness.edits.isEmpty)
}

@MainActor
@Test func liveTranscriptKeepsSelectedWordsWhenARevisionMakesSeveralEdits() async throws {
    var segment = liveSegment(0, text: "draft planting tomorrow", isFinal: false)
    let harness = LiveEditorHarness(segments: [segment])
    defer { harness.close() }
    try await harness.settle()
    harness.textView.setSelectedRange(harness.text.range(of: "planting"))
    for revision in [
        "corrected draft planting tomorrow today",
        "corrected draft new planting tomorrow today",
        "corrected draft new planting extra tomorrow today",
    ] {
        segment.text = revision
        harness.update([segment])
        #expect(harness.selectedText == "planting")
    }
    segment.id = UUID()
    segment.text = "a corrected draft new planting extra tomorrow today indeed"
    harness.update([segment])
    #expect(harness.selectedText == "planting")
    #expect(harness.edits.isEmpty)
}

@MainActor
@Test func liveTranscriptKeepsSelectionsThroughSegmentSplitsAndMerges() async throws {
    var whole = liveSegment(0, text: "alpha beta gamma delta", isFinal: false)
    whole.endOffset = 6
    var first = liveSegment(0, text: "alpha beta", isFinal: false)
    first.endOffset = 3
    var second = liveSegment(1, text: "gamma delta", isFinal: false)
    second.endOffset = 6
    let harness = LiveEditorHarness(segments: [whole])
    defer { harness.close() }
    try await harness.settle()
    harness.textView.setSelectedRange(harness.text.range(of: "gamma delta"))
    harness.update([first, second])
    #expect(harness.selectedText == "gamma delta")
    harness.update([whole])
    #expect(harness.selectedText == "gamma delta")

    harness.textView.setSelectedRange(harness.text.range(of: "beta gamma"))
    harness.update([first, second])
    #expect(harness.selectedText == "beta\n[00:03] Others: gamma")
    harness.update([whole])
    #expect(harness.selectedText == "beta gamma")

    whole.text = "alpha beta gamma delta epsilon zeta"
    whole.endOffset = 9
    harness.update([whole])
    harness.textView.setSelectedRange(harness.text.range(of: "gamma delta"))
    var third = liveSegment(2, text: "epsilon zeta", isFinal: false)
    third.endOffset = 9
    harness.update([first, second, third])
    #expect(harness.selectedText == "gamma delta", "The middle entry must survive two inserted line prefixes.")
    harness.update([whole])
    #expect(harness.selectedText == "gamma delta")
    #expect(harness.edits.isEmpty)
}

@MainActor
@Test func liveTranscriptPausesFollowingForSelectionAndReadingEarlierText() async throws {
    var segments = (0..<60).map { liveSegment($0) }
    let harness = LiveEditorHarness(segments: segments)
    defer { harness.close() }
    try await harness.settle()
    let initiallyAtBottom = harness.isAtBottom
    #expect(initiallyAtBottom)
    segments.append(liveSegment(60))
    harness.update(segments)
    try await harness.settle()
    #expect(harness.isAtBottom)

    harness.textView.setSelectedRange(harness.text.range(of: "synthetic line 58"))
    let selectedY = harness.textView.visibleRect.minY
    segments += (61..<80).map { liveSegment($0) }
    harness.update(segments)
    try await harness.settle()
    #expect(!harness.isAtBottom)
    #expect(abs(harness.textView.visibleRect.minY - selectedY) < 1)
    #expect(harness.selectedText == "synthetic line 58")

    harness.textView.setSelectedRange(NSRange(location: 0, length: 0))
    harness.textView.scroll(NSPoint(x: 0, y: 100))
    let earlierY = harness.textView.visibleRect.minY
    segments.append(liveSegment(80))
    harness.update(segments)
    try await harness.settle()
    #expect(abs(harness.textView.visibleRect.minY - earlierY) < 1)
    #expect(!harness.isAtBottom)

    harness.textView.scrollToEndOfDocument(nil)
    segments.append(liveSegment(81))
    harness.update(segments)
    try await harness.settle()
    #expect(harness.isAtBottom)
    #expect(harness.edits.isEmpty)
}

@MainActor
@Test func liveTranscriptResetsSelectionAndFollowingForAnotherSession() async throws {
    let segments = (0..<60).map { liveSegment($0) }
    let harness = LiveEditorHarness(segments: segments)
    defer { harness.close() }
    try await harness.settle()
    harness.textView.setSelectedRange(harness.text.range(of: "line 2"))
    harness.textView.scrollToBeginningOfDocument(nil)
    harness.session = TranscriptSession(status: .recording)
    harness.update(segments)
    try await harness.settle()
    #expect(harness.textView.selectedRange() == NSRange(location: 0, length: 0))
    #expect(harness.isAtBottom)
    #expect(!harness.editor.undoManager.canUndo)
}

@MainActor
@Test func liveTranscriptRejectsTypingAndPasteWithoutPublishingEdits() async throws {
    let harness = LiveEditorHarness(segments: [liveSegment(0)])
    defer { harness.close() }
    try await harness.settle()
    let original = harness.textView.string
    #expect(harness.window.makeFirstResponder(harness.textView))
    harness.textView.setSelectedRange(NSRange(location: 0, length: 0))
    harness.textView.insertText("unwanted typing", replacementRange: NSRange(location: NSNotFound, length: 0))
    let pasteboard = NSPasteboard.withUniqueName()
    defer { pasteboard.releaseGlobally() }
    pasteboard.setString("unwanted paste", forType: .string)
    _ = harness.textView.readSelection(from: pasteboard, type: .string)
    #expect(harness.textView.string == original)
    #expect(harness.edits.isEmpty)
    #expect(!harness.editor.undoManager.canUndo)
    #expect(!harness.editor.undoManager.canRedo)
}

@MainActor
@Test func liveTranscriptUpdatesConfidenceStylingWithoutChangingSelection() async throws {
    var provisional = liveSegment(0, isFinal: false)
    provisional.speakerAssignment = SpeakerAssignment(speakerID: "remote-1", confidence: .high, isTentative: true)
    var uncertain = liveSegment(1)
    uncertain.confidence = .low
    let harness = LiveEditorHarness(segments: [provisional, uncertain])
    defer { harness.close() }
    try await harness.settle()
    let layoutManager = try #require(harness.textView.layoutManager)
    func color(at range: NSRange) -> NSColor? {
        layoutManager.temporaryAttribute(.foregroundColor, atCharacterIndex: range.location, effectiveRange: nil) as? NSColor
    }
    #expect(color(at: harness.presentation.entries[0].timestampRange) == .secondaryLabelColor)
    #expect(color(at: harness.presentation.entries[0].speakerRange) == .secondaryLabelColor)
    #expect(color(at: harness.presentation.entries[0].bodyRange) == .tertiaryLabelColor)
    #expect(color(at: harness.presentation.entries[1].bodyRange) == .systemOrange)
    harness.textView.setSelectedRange(harness.text.range(of: "line 0"))
    let selection = harness.textView.selectedRange()
    provisional.isFinal = true
    provisional.speakerAssignment?.isTentative = false
    uncertain.confidence = .high
    harness.update([provisional, uncertain])
    #expect(harness.textView.selectedRange() == selection)
    #expect(color(at: harness.presentation.entries[0].bodyRange) == nil)
    #expect(color(at: harness.presentation.entries[0].speakerRange) == nil)
    #expect(color(at: harness.presentation.entries[1].bodyRange) == nil)
    #expect(harness.edits.isEmpty)
}

@MainActor
@Test func liveTranscriptHostedViewSupportsKeyboardSelectionAndNativeCopy() async throws {
    _ = NSApplication.shared
    let session = TranscriptSession(status: .recording)
    let findController = TranscriptFindController()
    var segments = (0..<40).map { liveSegment($0) }
    segments[39].confidence = .low
    func view() -> TranscriptTextEditor {
        let live = LiveTranscriptPresentation(segments: segments, session: session)
        return TranscriptTextEditor(
            text: live.text, documentID: session.id, isEditable: false,
            speakerNames: [], highlights: [], findController: findController,
            livePresentation: live,
            onEdit: { _ in Issue.record("A live view must not publish edits.") }
        )
    }
    let window = NSWindow(
        contentRect: NSRect(x: -20_000, y: -20_000, width: 560, height: 180),
        styleMask: [.titled, .resizable], backing: .buffered, defer: false
    )
    window.isReleasedWhenClosed = false
    let host = NSHostingView(rootView: view())
    window.contentView = host
    defer {
        findController.coordinator?.tearDown()
        window.close()
    }
    host.layoutSubtreeIfNeeded()
    // Allow the representable's first follow task to lay out the whole text;
    // the initial estimated document height can still fit the viewport.
    try await Task.sleep(for: .milliseconds(30))
    for _ in 0..<100 {
        if let editor = findController.coordinator,
           editor.textView.bounds.maxY - editor.scrollView.contentView.documentVisibleRect.maxY <= 1 {
            break
        }
        try await Task.sleep(for: .milliseconds(10))
        host.layoutSubtreeIfNeeded()
    }
    let editor = try #require(findController.coordinator)
    let textView = editor.textView
    #expect(textView.bounds.maxY - editor.scrollView.contentView.documentVisibleRect.maxY <= 1)
    #expect(window.makeFirstResponder(textView))
    textView.setSelectedRange(NSRange(location: (textView.string as NSString).length, length: 0))
    textView.moveWordLeftAndModifySelection(nil)
    #expect((textView.string as NSString).substring(with: textView.selectedRange()) == "garden")

    let pasteboard = NSPasteboard.general
    let original = ClipboardSnapshot(pasteboard: pasteboard)
    textView.copy(nil)
    let copied = pasteboard.string(forType: .string)
    original.restore(to: pasteboard, ifUnchanged: pasteboard.changeCount)
    #expect(copied == "garden")

    if let directory = ProcessInfo.processInfo.environment["EARS_SNAPSHOT_DIR"],
       let bitmap = host.bitmapImageRepForCachingDisplay(in: host.bounds) {
        host.cacheDisplay(in: host.bounds, to: bitmap)
        let url = URL(fileURLWithPath: directory).appendingPathComponent("live-transcript-selection.png")
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try #require(bitmap.representation(using: .png, properties: [:])).write(to: url)
    }

    let selectedRange = textView.selectedRange()
    segments += (40..<50).map { liveSegment($0) }
    host.rootView = view()
    let expected = LiveTranscriptPresentation(segments: segments, session: session).text
    for _ in 0..<100 {
        host.layoutSubtreeIfNeeded()
        if textView.string == expected { break }
        try await Task.sleep(for: .milliseconds(10))
    }
    #expect(textView.string == expected)
    #expect(textView.selectedRange() == selectedRange)
    #expect(!textView.isEditable)
}

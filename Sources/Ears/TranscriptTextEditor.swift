import AppKit
import EarsCore
import SwiftUI

/// One speaker whose lines the transcript editor highlights.
struct SpeakerHighlight: Equatable {
    let name: String
    let color: NSColor
    /// What selected text in these lines is drawn on.
    let selectedColor: NSColor

    init(name: String, color: NSColor, selectedColor: NSColor? = nil) {
        self.name = name
        self.color = color
        self.selectedColor = selectedColor ?? SpeakerHighlightPalette.selectedColor(for: color)
    }
}

/// A change the model made to the transcript that the editor's Undo or Redo
/// can reach, such as a speaker merge. `revision` tells one from the next.
struct TranscriptModelAction: Equatable {
    let name: String
    let revision: Int
    let perform: () -> Void

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.name == rhs.name && lhs.revision == rhs.revision
    }
}

/// The live transcript's text and the segment ranges it came from. Keeping
/// those ranges lets selections follow committed segments when earlier text
/// arrives, without depending on the identity of provisional decoder output.
struct LiveTranscriptPresentation: Equatable {
    struct Entry: Equatable {
        let id: UUID
        let source: AudioSource
        let startOffset: TimeInterval
        let endOffset: TimeInterval
        let range: NSRange
        let timestampRange: NSRange
        let speakerRange: NSRange
        let bodyRange: NSRange
        let isFinal: Bool
        let isUncertain: Bool
        let isTentativeSpeaker: Bool
    }

    let text: String
    let entries: [Entry]

    init(segments: [TranscriptSegment], session: TranscriptSession?) {
        var text = ""
        var entries: [Entry] = []
        var offset = 0
        let microphoneLabel = session.map(TranscriptFormatter.microphoneFallbackLabel(for:))
        for segment in segments {
            let body = TranscriptSanitizer.clean(segment.text)
            guard !body.isEmpty else { continue }
            if !entries.isEmpty {
                text += "\n"
                offset += 1
            }
            let start = offset
            let timestamp = "[\(TranscriptFormatter.timestamp(segment.startOffset))]"
            let speaker = TranscriptFormatter.displayName(
                for: segment,
                speakerNames: session?.speakerNames ?? [:],
                diarizationEnabled: true,
                diarizedSources: session?.captureTopology.diarizedSources ?? [.others],
                microphoneLabel: microphoneLabel
            )
            let prefix = "\(timestamp) \(speaker): "
            let prefixLength = prefix.utf16.count
            let bodyLength = body.utf16.count
            text += prefix + body
            offset += prefixLength + bodyLength
            entries.append(Entry(
                id: segment.id,
                source: segment.source,
                startOffset: segment.startOffset,
                endOffset: segment.endOffset,
                range: NSRange(location: start, length: prefixLength + bodyLength),
                timestampRange: NSRange(location: start, length: timestamp.utf16.count),
                speakerRange: NSRange(location: start + timestamp.utf16.count + 1, length: speaker.utf16.count),
                bodyRange: NSRange(location: start + prefixLength, length: bodyLength),
                isFinal: segment.isFinal,
                isUncertain: segment.confidence == .low || segment.speakerAssignment?.confidence == .low,
                isTentativeSpeaker: segment.speakerAssignment?.isTentative == true
            ))
        }
        self.text = text
        self.entries = entries
    }
}

/// The transcript's editor: a plain-text AppKit text view, so it can
/// highlight speakers' lines and show the find bar, which SwiftUI's
/// `TextEditor` cannot do on macOS 15.
struct TranscriptTextEditor: NSViewRepresentable {
    let text: String
    /// The session the text belongs to. Loading another session's text starts
    /// a fresh undo history; other changes to the text are undoable edits.
    let documentID: UUID?
    let isEditable: Bool
    /// Every speaker name in the session, so a name that starts another is
    /// not mistaken for it.
    let speakerNames: [String]
    let highlights: [SpeakerHighlight]
    let findController: TranscriptFindController
    /// What Undo and Redo reach once the user's own edits are used up.
    var modelUndo: TranscriptModelAction?
    var modelRedo: TranscriptModelAction?
    var livePresentation: LiveTranscriptPresentation? = nil
    var fontSize: Double = Double(NSFont.systemFontSize)
    let onEdit: (String) -> Void

    func makeCoordinator() -> TranscriptEditorCoordinator {
        TranscriptEditorCoordinator()
    }

    func makeNSView(context: Context) -> NSScrollView {
        updateNSView(context.coordinator.scrollView, context: context)
        return context.coordinator.scrollView
    }

    func updateNSView(_ scrollView: NSScrollView, context: Context) {
        let coordinator = context.coordinator
        coordinator.onEdit = onEdit
        findController.coordinator = coordinator
        coordinator.update(
            text: text,
            documentID: documentID,
            isEditable: isEditable,
            speakerNames: speakerNames,
            highlights: highlights,
            modelUndo: modelUndo,
            modelRedo: modelRedo,
            livePresentation: livePresentation,
            fontSize: fontSize
        )
    }

    static func dismantleNSView(_ scrollView: NSScrollView, coordinator: TranscriptEditorCoordinator) {
        coordinator.tearDown()
    }
}

/// Keeps an `NSTextView` and the model's transcript in step, and draws speaker
/// highlights over it without touching the text.
///
/// Every committed edit goes to `onEdit`. Text arriving from the model replaces
/// what is shown only when it differs from what the two last agreed on, so the
/// editor's own edits coming back cannot loop, and never while an input method
/// is composing: that text waits until the composition ends, and what the
/// composition committed is merged into it where the two touch different text.
///
/// Undo covers the user's own edits since the session was opened or the model
/// last changed its text. The model changes the text when a speaker is renamed
/// or the Speaker labels switch is used, and it changes the session's speaker
/// names with it; undoing only the text would bring back labels that no
/// speaker has any more.
///
/// Some of those changes, such as speaker merges, the model can take back
/// itself. Undo reaches them once the user's edits since are undone, and Redo
/// once there are none to redo, so they sit under the edits made after them.
@MainActor
final class TranscriptEditorCoordinator: NSObject, NSTextViewDelegate {
    /// How long typing may pause before highlights are recomputed from the text.
    static let highlightRefreshDelay: Duration = .milliseconds(120)
    static let font = NSFont.monospacedSystemFont(ofSize: NSFont.systemFontSize, weight: .regular)

    let scrollView: NSScrollView
    let textView: TranscriptNSTextView
    /// The editor's own undo history, so loading another session can clear it
    /// without touching the rest of the window's.
    let undoManager = TranscriptUndoManager()
    var onEdit: (String) -> Void = { _ in }

    private let textStorage: NSTextStorage
    private var baseAttributes: [NSAttributedString.Key: Any]
    private var hasDocument = false
    private var documentID: UUID?
    /// The text the model and the editor last agreed on.
    private var syncedText = ""
    /// Model text that arrived while an input method was composing.
    private var pendingExternalText: String?
    private var isApplyingExternalText = false
    private var lastEdit: (location: Int, length: Int, isSingleLine: Bool)?
    private var speakerNames: [String] = []
    private var highlights: [SpeakerHighlight] = []
    private var highlightTask: Task<Void, Never>?
    private var compositionTask: Task<Void, Never>?
    private var livePresentation: LiveTranscriptPresentation?
    private var followsLiveTranscript = true
    private var isUpdatingPresentation = false
    private var liveScrollTask: Task<Void, Never>?
    /// The newest model change seen that Undo or Redo can reach, for the
    /// session shown.
    private var latestModelRevision: Int?

    override init() {
        let paragraphStyle = NSMutableParagraphStyle()
        paragraphStyle.lineBreakMode = .byWordWrapping
        paragraphStyle.paragraphSpacing = 5
        paragraphStyle.lineSpacing = 2
        baseAttributes = [
            .font: Self.font,
            .foregroundColor: NSColor.textColor,
            .paragraphStyle: paragraphStyle,
        ]

        // TextKit 1, for layout-manager temporary attributes: they colour
        // lines without editing the text or its undo history, and follow the
        // characters they cover as text is typed around them.
        textStorage = NSTextStorage()
        let layoutManager = TranscriptLayoutManager()
        layoutManager.allowsNonContiguousLayout = true
        textStorage.addLayoutManager(layoutManager)
        let textContainer = NSTextContainer(size: NSSize(width: 0, height: CGFloat.greatestFiniteMagnitude))
        textContainer.widthTracksTextView = true
        layoutManager.addTextContainer(textContainer)
        textView = TranscriptNSTextView(frame: .zero, textContainer: textContainer)
        scrollView = NSScrollView()
        super.init()

        textView.minSize = .zero
        textView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.autoresizingMask = [.width]
        textView.textContainerInset = .zero

        textView.isRichText = false
        textView.importsGraphics = false
        textView.allowsImageEditing = false
        textView.usesFontPanel = false
        textView.usesRuler = false
        textView.usesInspectorBar = false
        textView.allowsUndo = true
        textView.isEditable = false
        textView.isSelectable = true
        textView.drawsBackground = true
        textView.backgroundColor = .textBackgroundColor
        textView.font = Self.font
        textView.textColor = .textColor
        textView.typingAttributes = baseAttributes
        textView.defaultParagraphStyle = paragraphStyle
        // Substitutions would silently change what was said. SwiftUI's
        // TextEditor followed the system settings, which turn them on.
        textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.isAutomaticDashSubstitutionEnabled = false
        textView.isAutomaticTextReplacementEnabled = false
        textView.isAutomaticSpellingCorrectionEnabled = false
        textView.isAutomaticLinkDetectionEnabled = false
        textView.isAutomaticDataDetectionEnabled = false
        textView.usesFindBar = true
        textView.isIncrementalSearchingEnabled = true
        textView.setAccessibilityLabel("Transcript")
        textView.delegate = self
        textView.onCompositionEnded = { [weak self] in self?.compositionEnded() }
        undoManager.allowsUndo = { [weak textView] in textView?.isEditable == true }

        scrollView.documentView = textView
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = false
        scrollView.autohidesScrollers = false
        scrollView.drawsBackground = false
        scrollView.borderType = .noBorder
        scrollView.findBarPosition = .aboveContent
        scrollView.contentView.postsBoundsChangedNotifications = true
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(liveScrollPositionChanged(_:)),
            name: NSView.boundsDidChangeNotification,
            object: scrollView.contentView
        )
    }

    func update(
        text: String,
        documentID: UUID?,
        isEditable: Bool,
        speakerNames: [String],
        highlights: [SpeakerHighlight],
        modelUndo: TranscriptModelAction? = nil,
        modelRedo: TranscriptModelAction? = nil,
        livePresentation: LiveTranscriptPresentation? = nil,
        fontSize: Double = Double(NSFont.systemFontSize)
    ) {
        isUpdatingPresentation = true
        defer { isUpdatingPresentation = false }
        applyFontSize(fontSize)
        let isNewDocument = !hasDocument || documentID != self.documentID
        let textChanged = text != syncedText
        let presentationChanged = livePresentation != self.livePresentation
        if isNewDocument || (livePresentation != nil && self.livePresentation == nil) {
            followsLiveTranscript = true
        }
        // Live text is selectable, but can never become an editable draft.
        let isEditable = isEditable && livePresentation == nil
        if textView.isEditable != isEditable { textView.isEditable = isEditable }
        undoManager.modelUndo = livePresentation == nil ? modelUndo : nil
        undoManager.modelRedo = livePresentation == nil ? modelRedo : nil
        let modelRevision = [modelUndo?.revision, modelRedo?.revision].compactMap({ $0 }).max()
        if !hasDocument || documentID != self.documentID {
            // A change made before this session was shown here is not new:
            // loading the session starts the undo history afresh anyway.
            latestModelRevision = modelRevision ?? latestModelRevision
        } else if let modelRevision, modelRevision > latestModelRevision ?? .min {
            // The model changed the transcript in a way Undo or Redo can
            // reach. Edits from before it go, as for any change the model
            // makes, even one that left the text as it was, as with labels
            // hidden. The change came from the speaker chips, so the
            // transcript takes focus for Command-Z to reach it, unless the
            // user has since gone on to type somewhere else.
            latestModelRevision = modelRevision
            undoManager.removeAllActions()
            if let window = textView.window, window.firstResponder !== textView,
               !(window.firstResponder is NSText) || isInEditor(window.firstResponder) {
                window.makeFirstResponder(textView)
            }
        }
        var needsHighlightRefresh = speakerNames != self.speakerNames || highlights != self.highlights
        self.speakerNames = speakerNames
        self.highlights = highlights

        if !hasDocument || documentID != self.documentID {
            load(text, documentID: documentID)
            needsHighlightRefresh = true
        } else if text == syncedText {
            pendingExternalText = nil
        } else if textView.hasMarkedText() {
            pendingExternalText = text
        } else if textView.string != syncedText {
            // A composition has just ended and is not reported yet. Merge
            // with it once it is, outside this view update.
            pendingExternalText = text
            compositionEnded()
        } else {
            applyExternalText(text, livePresentation: livePresentation)
            needsHighlightRefresh = true
        }
        self.livePresentation = livePresentation
        if needsHighlightRefresh { refreshHighlights() }
        if presentationChanged || textChanged || isNewDocument { refreshLiveStyles() }
        if livePresentation != nil, followsLiveTranscript, !hasSelection,
           textChanged || isNewDocument {
            followLiveTranscript()
        } else if livePresentation == nil {
            liveScrollTask?.cancel()
            liveScrollTask = nil
        }
    }

    /// Presentation-only: changing size must not change text, selection, or undo.
    private func applyFontSize(_ requestedSize: Double) {
        guard !textView.hasMarkedText() else { return }
        let size = requestedSize.isFinite ? min(24, max(11, requestedSize)) : Double(NSFont.systemFontSize)
        let font = NSFont.monospacedSystemFont(ofSize: CGFloat(size), weight: .regular)
        guard baseAttributes[.font] as? NSFont != font else { return }
        isApplyingExternalText = true
        defer { isApplyingExternalText = false }
        baseAttributes[.font] = font
        textStorage.addAttribute(.font, value: font, range: NSRange(location: 0, length: textStorage.length))
        textView.typingAttributes = baseAttributes
    }

    /// Whether a responder is part of this editor, as its find bar's field is.
    private func isInEditor(_ responder: NSResponder?) -> Bool {
        // A field being edited reports the window's shared field editor;
        // the field it edits is the editor's delegate.
        let view = ((responder as? NSText)?.delegate as? NSView) ?? responder as? NSView
        return view?.isDescendant(of: scrollView) == true
    }

    func tearDown() {
        highlightTask?.cancel()
        compositionTask?.cancel()
        liveScrollTask?.cancel()
        NotificationCenter.default.removeObserver(self, name: NSView.boundsDidChangeNotification, object: scrollView.contentView)
        textView.onCompositionEnded = nil
    }

    // MARK: Live presentation

    private var hasSelection: Bool {
        textView.selectedRanges.contains { $0.rangeValue.length > 0 }
    }

    private var isAtBottom: Bool {
        textView.bounds.maxY - scrollView.contentView.documentVisibleRect.maxY <= 1
    }

    @objc private func liveScrollPositionChanged(_ notification: Notification) {
        guard livePresentation != nil, !isUpdatingPresentation, liveScrollTask == nil else { return }
        followsLiveTranscript = !hasSelection && isAtBottom
    }

    func textViewDidChangeSelection(_ notification: Notification) {
        guard livePresentation != nil, !isUpdatingPresentation else { return }
        if hasSelection {
            followsLiveTranscript = false
        } else if liveScrollTask == nil {
            // AppKit can report the initial caret after the view update.
            // It must not cancel the first scroll, which waits for layout.
            followsLiveTranscript = isAtBottom
        }
    }

    private func followLiveTranscript() {
        liveScrollTask?.cancel()
        // The representable can receive text before SwiftUI gives it a size.
        // Follow on the next main-actor turn, after layout, without treating
        // our scroll as user input.
        liveScrollTask = Task { @MainActor [weak self] in
            guard !Task.isCancelled, let self else { return }
            defer { self.liveScrollTask = nil }
            guard self.livePresentation != nil, self.followsLiveTranscript, !self.hasSelection else { return }
            self.isUpdatingPresentation = true
            defer { self.isUpdatingPresentation = false }
            self.scrollView.layoutSubtreeIfNeeded()
            if let container = self.textView.textContainer {
                self.textView.layoutManager?.ensureLayout(for: container)
            }
            self.textView.scrollToEndOfDocument(nil)
        }
    }

    private func refreshLiveStyles() {
        guard let layoutManager = textView.layoutManager else { return }
        let fullRange = NSRange(location: 0, length: textStorage.length)
        layoutManager.removeTemporaryAttribute(.foregroundColor, forCharacterRange: fullRange)
        guard let livePresentation else { return }
        for entry in livePresentation.entries {
            layoutManager.addTemporaryAttribute(.foregroundColor, value: NSColor.secondaryLabelColor, forCharacterRange: entry.timestampRange)
            if entry.isTentativeSpeaker {
                layoutManager.addTemporaryAttribute(.foregroundColor, value: NSColor.secondaryLabelColor, forCharacterRange: entry.speakerRange)
            }
            if entry.isUncertain || !entry.isFinal {
                let color: NSColor = entry.isUncertain ? .systemOrange : .tertiaryLabelColor
                layoutManager.addTemporaryAttribute(.foregroundColor, value: color, forCharacterRange: entry.bodyRange)
            }
        }
    }

    // MARK: Text

    private func load(_ text: String, documentID: UUID?) {
        // The model has already made the new session current, so nothing the
        // old text does from here may reach `onEdit`: ending a composition
        // reports a text change at once, and again after a turn of the run
        // loop, and either would save the old session's words as the new
        // one's.
        isApplyingExternalText = true
        if textView.hasMarkedText() {
            textView.inputContext?.discardMarkedText()
            textView.unmarkText()
        }
        compositionTask?.cancel()
        compositionTask = nil
        textStorage.setAttributedString(NSAttributedString(string: text, attributes: baseAttributes))
        isApplyingExternalText = false
        textView.setSelectedRange(NSRange(location: 0, length: 0))
        // The top of the content, which an open find bar moves above the
        // text by its height.
        textView.scroll(NSPoint(x: 0, y: -scrollView.contentView.contentInsets.top))
        undoManager.removeAllActions()
        hasDocument = true
        self.documentID = documentID
        syncedText = text
        pendingExternalText = nil
        lastEdit = nil
    }

    /// Shows the model's text, replacing only the part that changed, and
    /// starts a fresh undo history. The caret and selection stay on the same
    /// lines and words however many labels above them changed length, and the
    /// caret's line stays where it was on screen; with the caret out of view,
    /// the top line does.
    ///
    /// The change is not undoable: it goes with a change to the session's
    /// speaker names that undo cannot reach (see the type's documentation).
    /// Earlier steps go too, since they record ranges of the text before it.
    private func applyExternalText(_ newText: String, livePresentation: LiveTranscriptPresentation? = nil) {
        // A copy: `textStorage.string as NSString` is the storage's own
        // mutable string, which the replacement below changes, and the
        // placement still reads the old text when it places the scroll
        // anchor afterwards.
        let current = NSString(string: textStorage.string)
        let change = Self.changedRanges(from: current, to: newText as NSString)
        let replacement = (newText as NSString).substring(with: change.new)
        let fallback = TextPlacement(from: current, to: newText as NSString)
        let livePlacement = self.livePresentation.flatMap { old in
            livePresentation.map { LiveTextPlacement(from: old, to: $0) }
        }
        func place(_ index: Int, isSelectionEnd: Bool = false) -> Int {
            livePlacement?.place(index, isSelectionEnd: isSelectionEnd) ?? fallback.place(index)
        }
        let selection = textView.selectedRanges.map(\.rangeValue).map { range -> NSValue in
            let start = place(range.location)
            let end = max(start, place(NSMaxRange(range), isSelectionEnd: true))
            return NSValue(range: NSRange(location: start, length: end - start))
        }
        let anchor = visibleAnchor()

        // Going through shouldChangeText and didChangeText, which need the
        // view editable, tells the view's find, spelling and accessibility
        // support about the change.
        let wasEditable = textView.isEditable
        textView.isEditable = true
        isApplyingExternalText = true
        let styled = NSAttributedString(string: replacement, attributes: baseAttributes)
        if textView.shouldChangeText(in: change.old, replacementString: replacement) {
            textStorage.replaceCharacters(in: change.old, with: styled)
            textView.didChangeText()
        } else {
            textStorage.replaceCharacters(in: change.old, with: styled)
        }
        isApplyingExternalText = false
        textView.isEditable = wasEditable
        undoManager.removeAllActions()
        textView.breakUndoCoalescing()
        textView.selectedRanges = selection
        if let anchor {
            scroll(toAnchor: place(anchor.index), offset: anchor.offset)
        }
        syncedText = newText
        pendingExternalText = nil
        lastEdit = nil
    }

    /// A character on screen to keep in place, and how far the top of the
    /// view sits below the top of its line: the caret, or the start of the
    /// selection, while its line is in view, and otherwise the first visible
    /// character.
    private func visibleAnchor() -> (index: Int, offset: CGFloat)? {
        let visible = textView.visibleRect
        guard textStorage.length > 0, !visible.isEmpty,
              let layoutManager = textView.layoutManager,
              let textContainer = textView.textContainer else { return nil }
        let origin = textView.textContainerOrigin
        let selected = textView.selectedRange().location
        if selected != NSNotFound, selected <= textStorage.length {
            let glyph = layoutManager.glyphIndexForCharacter(at: min(selected, textStorage.length - 1))
            let line = layoutManager.lineFragmentRect(forGlyphAt: glyph, effectiveRange: nil)
                .offsetBy(dx: origin.x, dy: origin.y)
            if line.minY >= visible.minY, line.maxY <= visible.maxY {
                return (selected, visible.minY - line.minY)
            }
        }
        let top = visible.minY - origin.y
        let glyph = layoutManager.glyphIndex(for: NSPoint(x: 0, y: top), in: textContainer)
        let line = layoutManager.lineFragmentRect(forGlyphAt: glyph, effectiveRange: nil)
        return (layoutManager.characterIndexForGlyph(at: glyph), top - line.minY)
    }

    /// Scrolls so the line holding the character at `index` is where
    /// `visibleAnchor` found its character's line.
    private func scroll(toAnchor index: Int, offset: CGFloat) {
        guard textStorage.length > 0, let layoutManager = textView.layoutManager else { return }
        let index = min(index, textStorage.length - 1)
        // Long transcripts lay out only what is shown and estimate the rest.
        // Laying out the text above makes the line's place exact, so later
        // layout further down cannot move it.
        layoutManager.ensureLayout(forCharacterRange: NSRange(location: 0, length: index + 1))
        let glyph = layoutManager.glyphIndexForCharacter(at: index)
        let line = layoutManager.lineFragmentRect(forGlyphAt: glyph, effectiveRange: nil)
        let top = line.minY + textView.textContainerOrigin.y + offset
        // No clamping at 0: with the find bar open the top scroll position
        // is the bar's height above the text, and the clip view keeps the
        // point within the scrollable range itself.
        textView.scroll(NSPoint(x: textView.visibleRect.minX, y: top))
    }

    /// `theirs` with the change that turned `base` into `ours` applied to it
    /// as well, or nil when the two changes cannot both be kept.
    ///
    /// The texts are compared line by line, so both must keep `base`'s lines.
    /// A line changed on one side only takes that side's version. A line both
    /// changed keeps both when the changes are separate spans of it, as when
    /// one side relabels a line and the other types in its words; otherwise
    /// there is no merge.
    nonisolated static func merging(_ ours: String, into theirs: String, base: String) -> String? {
        let baseLines = base.components(separatedBy: "\n")
        let ourLines = ours.components(separatedBy: "\n")
        let theirLines = theirs.components(separatedBy: "\n")
        guard ourLines.count == baseLines.count, theirLines.count == baseLines.count else { return nil }
        var merged: [String] = []
        merged.reserveCapacity(baseLines.count)
        for index in baseLines.indices {
            let (baseLine, ourLine, theirLine) = (baseLines[index], ourLines[index], theirLines[index])
            if ourLine == baseLine {
                merged.append(theirLine)
                continue
            }
            if theirLine == baseLine || theirLine == ourLine {
                merged.append(ourLine)
                continue
            }
            let baseText = baseLine as NSString
            let ourText = ourLine as NSString
            let theirText = theirLine as NSString
            let ourChange = changedRanges(from: baseText, to: ourText)
            let theirChange = changedRanges(from: baseText, to: theirText)
            let typed = ourText.substring(with: ourChange.new)
            if NSMaxRange(ourChange.old) <= theirChange.old.location {
                merged.append(theirText.replacingCharacters(in: ourChange.old, with: typed))
            } else if NSMaxRange(theirChange.old) <= ourChange.old.location {
                let shift = theirChange.new.length - theirChange.old.length
                let range = NSRange(location: ourChange.old.location + shift, length: ourChange.old.length)
                merged.append(theirText.replacingCharacters(in: range, with: typed))
            } else {
                return nil
            }
        }
        return merged.joined(separator: "\n")
    }

    /// The smallest range of `old` that differs from `new`, and what replaces
    /// it, never splitting a composed character such as an emoji.
    nonisolated static func changedRanges(from old: NSString, to new: NSString) -> (old: NSRange, new: NSRange) {
        let oldLength = old.length
        let newLength = new.length
        let shorter = min(oldLength, newLength)
        var prefix = 0
        while prefix < shorter, old.character(at: prefix) == new.character(at: prefix) {
            prefix += 1
        }
        if prefix < oldLength { prefix = min(prefix, old.rangeOfComposedCharacterSequence(at: prefix).location) }
        if prefix < newLength { prefix = min(prefix, new.rangeOfComposedCharacterSequence(at: prefix).location) }
        var suffix = 0
        while suffix < shorter - prefix,
              old.character(at: oldLength - 1 - suffix) == new.character(at: newLength - 1 - suffix) {
            suffix += 1
        }
        while suffix > 0 {
            let oldEnd = oldLength - suffix
            let newEnd = newLength - suffix
            if old.rangeOfComposedCharacterSequence(at: oldEnd).location == oldEnd,
               new.rangeOfComposedCharacterSequence(at: newEnd).location == newEnd {
                break
            }
            suffix -= 1
        }
        return (
            NSRange(location: prefix, length: oldLength - prefix - suffix),
            NSRange(location: prefix, length: newLength - prefix - suffix)
        )
    }

    private func commitEditorText() {
        if let pending = pendingExternalText {
            // The model's text waited for a composition. Keep what the user
            // committed meanwhile where it merges cleanly, since the model's
            // change cannot be undone to get it back. When it does not, as
            // when the composition edited a label the model rewrote, the
            // model's text wins and the committed characters are dropped.
            let typed = textView.string
            if typed != syncedText,
               let merged = Self.merging(typed, into: pending, base: syncedText),
               merged != pending {
                applyExternalText(merged)
                refreshHighlights()
                onEdit(merged)
            } else {
                applyExternalText(pending)
                refreshHighlights()
            }
            return
        }
        let text = textView.string
        syncedText = text
        onEdit(text)
    }

    /// An input method finished, whether or not the text changed as it did.
    private func compositionEnded() {
        compositionTask?.cancel()
        compositionTask = Task { @MainActor [weak self] in
            await Task.yield()
            guard let self, !Task.isCancelled, !self.textView.hasMarkedText() else { return }
            if self.pendingExternalText != nil || self.textView.string != self.syncedText {
                self.commitEditorText()
                self.scheduleHighlightRefresh()
            }
        }
    }

    // MARK: NSTextViewDelegate

    func undoManager(for view: NSTextView) -> UndoManager? {
        undoManager
    }

    func textView(
        _ textView: NSTextView,
        shouldChangeTextIn affectedCharRange: NSRange,
        replacementString: String?
    ) -> Bool {
        if livePresentation != nil, !isApplyingExternalText { return false }
        if !isApplyingExternalText, let replacementString {
            lastEdit = (
                affectedCharRange.location,
                (replacementString as NSString).length,
                replacementString.rangeOfCharacter(from: .newlines) == nil
            )
        }
        return true
    }

    func textDidChange(_ notification: Notification) {
        guard !isApplyingExternalText else { return }
        // Composing text keeps the input method's own marking; highlights
        // catch up once it is committed.
        guard !textView.hasMarkedText() else {
            lastEdit = nil
            return
        }
        extendHighlightOverLastEdit()
        scheduleHighlightRefresh()
        if pendingExternalText != nil {
            // Let the text view finish this edit before replacing its text.
            compositionEnded()
        } else {
            commitEditorText()
        }
    }

    // MARK: Highlights

    /// Recomputes highlights from the text now. Typing calls it after a pause.
    func refreshHighlights() {
        highlightTask?.cancel()
        highlightTask = nil
        guard let layoutManager = textView.layoutManager else { return }
        (layoutManager as? TranscriptLayoutManager)?.selectedFills = highlights.map { ($0.color, $0.selectedColor) }
        let fullRange = NSRange(location: 0, length: textStorage.length)
        layoutManager.removeTemporaryAttribute(.backgroundColor, forCharacterRange: fullRange)
        guard !highlights.isEmpty, fullRange.length > 0 else { return }
        let ranges = TranscriptFormatter.speakerLineRanges(
            in: textStorage.string,
            speakerNames: speakerNames + highlights.map(\.name)
        )
        for highlight in highlights {
            for range in ranges[highlight.name] ?? [] {
                layoutManager.addTemporaryAttribute(.backgroundColor, value: highlight.color, forCharacterRange: range)
            }
        }
    }

    private func scheduleHighlightRefresh() {
        highlightTask?.cancel()
        highlightTask = nil
        guard !highlights.isEmpty else { return }
        highlightTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: Self.highlightRefreshDelay)
            guard !Task.isCancelled, let self, !self.textView.hasMarkedText() else { return }
            self.refreshHighlights()
        }
    }

    /// Text typed inside a highlighted line takes the line's colour at once,
    /// rather than after the pause that recomputes highlights.
    private func extendHighlightOverLastEdit() {
        defer { lastEdit = nil }
        guard let edit = lastEdit, edit.isSingleLine, edit.length > 0, edit.location > 0,
              NSMaxRange(NSRange(location: edit.location, length: edit.length)) <= textStorage.length,
              let layoutManager = textView.layoutManager,
              let color = layoutManager.temporaryAttribute(
                  .backgroundColor,
                  atCharacterIndex: edit.location - 1,
                  effectiveRange: nil
              ) else { return }
        layoutManager.addTemporaryAttribute(
            .backgroundColor,
            value: color,
            forCharacterRange: NSRange(location: edit.location, length: edit.length)
        )
    }

    /// The highlighted ranges and their colours, in document order.
    var highlightedRanges: [(range: NSRange, color: NSColor)] {
        guard let layoutManager = textView.layoutManager else { return [] }
        let fullRange = NSRange(location: 0, length: textStorage.length)
        var result: [(range: NSRange, color: NSColor)] = []
        var index = 0
        while index < fullRange.length {
            var effectiveRange = NSRange()
            let value = layoutManager.temporaryAttribute(
                .backgroundColor,
                atCharacterIndex: index,
                longestEffectiveRange: &effectiveRange,
                in: fullRange
            )
            if let color = value as? NSColor { result.append((effectiveRange, color)) }
            index = max(NSMaxRange(effectiveRange), index + 1)
        }
        return result
    }

    /// Whether any highlight colour has leaked into the text itself, where it
    /// would be saved, copied, and undone with the words.
    var textStorageHasBackgroundColor: Bool {
        var found = false
        textStorage.enumerateAttribute(
            .backgroundColor,
            in: NSRange(location: 0, length: textStorage.length)
        ) { value, _, stop in
            if value != nil {
                found = true
                stop.pointee = true
            }
        }
        return found
    }

    // MARK: Find

    /// Runs a find-bar action, first moving focus to the transcript unless it
    /// is already there or in the find bar.
    @discardableResult
    func performFindAction(_ action: NSTextFinder.Action) -> Bool {
        guard let window = textView.window, window.attachedSheet == nil else { return false }
        if action == .setSearchString, textView.selectedRange().length == 0 { return false }
        let focusedView = window.firstResponder as? NSView
        if focusedView !== textView, focusedView?.isDescendant(of: scrollView) != true {
            guard window.makeFirstResponder(textView) else { return false }
        }
        let item = NSMenuItem()
        item.action = #selector(NSResponder.performTextFinderAction(_:))
        item.tag = action.rawValue
        guard textView.validateUserInterfaceItem(item) else { return false }
        textView.performTextFinderAction(item)
        return true
    }
}

/// Stable segments retain their own selection and scroll anchors even when
/// an update changes several earlier lines and inserts new ones. Replaced
/// provisional segments are matched in groups covering the same audio, since
/// a decoder revision can split or merge them as well as change their IDs.
struct LiveTextPlacement {
    private let old: LiveTranscriptPresentation
    private let new: LiveTranscriptPresentation
    private let newEntries: [UUID: LiveTranscriptPresentation.Entry]
    private let replacedOldEntries: [LiveTranscriptPresentation.Entry]
    private let replacedEntries: [LiveTranscriptPresentation.Entry]
    private let fallback: TextPlacement

    init(from old: LiveTranscriptPresentation, to new: LiveTranscriptPresentation) {
        self.old = old
        self.new = new
        let newEntries = Dictionary(new.entries.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        self.newEntries = newEntries
        let oldIDs = Set(old.entries.map(\.id))
        replacedOldEntries = old.entries.filter { newEntries[$0.id] == nil }
        replacedEntries = new.entries.filter { !oldIDs.contains($0.id) }
        fallback = TextPlacement(from: old.text as NSString, to: new.text as NSString)
    }

    func place(_ location: Int, isSelectionEnd: Bool = false) -> Int {
        let oldText = old.text as NSString
        let newText = new.text as NSString
        let location = min(max(location, 0), oldText.length)
        let placed: Int
        if let entry = old.entries.first(where: { location >= $0.range.location && location <= NSMaxRange($0.range) }),
           let ranges = matchingRanges(for: entry) {
            let placement = LiveTextAlignment(
                from: oldText.substring(with: ranges.old),
                to: newText.substring(with: ranges.new)
            )
            placed = ranges.new.location + placement.place(location - ranges.old.location, isSelectionEnd: isSelectionEnd)
        } else {
            placed = fallback.place(location)
        }
        let bounded = min(max(placed, 0), newText.length)
        // Never leave an endpoint in the middle of an emoji or a composed
        // character when a provisional phrase is rewritten beneath it.
        return bounded < newText.length ? newText.rangeOfComposedCharacterSequence(at: bounded).location : bounded
    }

    private func matchingRanges(for entry: LiveTranscriptPresentation.Entry) -> (old: NSRange, new: NSRange)? {
        if let sameSegment = newEntries[entry.id] { return (entry.range, sameSegment.range) }
        // Follow overlap in both directions: one old segment can become
        // several new ones, and several old segments can become one new one.
        var oldGroup = [entry]
        var newGroup: [LiveTranscriptPresentation.Entry] = []
        var oldIDs: Set<UUID> = [entry.id]
        var newIDs: Set<UUID> = []
        var previousCount = -1
        while oldGroup.count + newGroup.count != previousCount {
            previousCount = oldGroup.count + newGroup.count
            for candidate in replacedEntries where candidate.source == entry.source && !newIDs.contains(candidate.id) {
                if oldGroup.contains(where: { overlap($0, candidate) > 0 }) {
                    newGroup.append(candidate)
                    newIDs.insert(candidate.id)
                }
            }
            for candidate in replacedOldEntries where candidate.source == entry.source && !oldIDs.contains(candidate.id) {
                if newGroup.contains(where: { overlap(candidate, $0) > 0 }) {
                    oldGroup.append(candidate)
                    oldIDs.insert(candidate.id)
                }
            }
        }
        guard let oldRange = spanningRange(oldGroup), let newRange = spanningRange(newGroup) else { return nil }
        return (oldRange, newRange)
    }

    private func spanningRange(_ entries: [LiveTranscriptPresentation.Entry]) -> NSRange? {
        guard let first = entries.first else { return nil }
        return entries.dropFirst().reduce(first.range) { NSUnionRange($0, $1.range) }
    }

    private func overlap(_ lhs: LiveTranscriptPresentation.Entry, _ rhs: LiveTranscriptPresentation.Entry) -> TimeInterval {
        max(0, min(lhs.endOffset, rhs.endOffset) - max(lhs.startOffset, rhs.startOffset))
    }
}

/// Aligns every unchanged character run, so edits on both sides of a selected
/// word cannot move its endpoints into unrelated text. Character offsets are
/// converted to UTF-16 only after diffing to keep composed characters intact.
private struct LiveTextAlignment {
    private struct Match {
        let old: NSRange
        let new: NSRange
    }

    private let matches: [Match]
    private let oldLength: Int
    private let newLength: Int

    init(from old: String, to new: String) {
        let oldCharacters = Array(old)
        let newCharacters = Array(new)
        let difference = newCharacters.difference(from: oldCharacters)
        var removals: Set<Int> = []
        var insertions: Set<Int> = []
        for change in difference {
            switch change {
            case let .remove(offset, _, _): removals.insert(offset)
            case let .insert(offset, _, _): insertions.insert(offset)
            }
        }
        var oldIndex = 0
        var newIndex = 0
        var oldOffset = 0
        var newOffset = 0
        var matches: [Match] = []
        while oldIndex < oldCharacters.count || newIndex < newCharacters.count {
            if removals.contains(oldIndex) {
                oldOffset += String(oldCharacters[oldIndex]).utf16.count
                oldIndex += 1
            } else if insertions.contains(newIndex) {
                newOffset += String(newCharacters[newIndex]).utf16.count
                newIndex += 1
            } else if oldIndex < oldCharacters.count, newIndex < newCharacters.count {
                let oldLength = String(oldCharacters[oldIndex]).utf16.count
                let newLength = String(newCharacters[newIndex]).utf16.count
                matches.append(Match(
                    old: NSRange(location: oldOffset, length: oldLength),
                    new: NSRange(location: newOffset, length: newLength)
                ))
                oldOffset += oldLength
                newOffset += newLength
                oldIndex += 1
                newIndex += 1
            } else {
                break
            }
        }
        self.matches = matches
        oldLength = oldOffset
        newLength = newOffset
    }

    func place(_ location: Int, isSelectionEnd: Bool) -> Int {
        let location = min(max(location, 0), oldLength)
        let previous = matches.last { NSMaxRange($0.old) <= location }
        if isSelectionEnd, let previous, NSMaxRange(previous.old) == location {
            // An insertion immediately after the selected word stays outside
            // the selection; one immediately before its start stays before it.
            return NSMaxRange(previous.new)
        }
        if let match = matches.first(where: { NSLocationInRange(location, $0.old) }) {
            return match.new.location + min(location - match.old.location, match.new.length)
        }
        let next = matches.first { $0.old.location >= location }
        let oldStart = previous.map { NSMaxRange($0.old) } ?? 0
        let newStart = previous.map { NSMaxRange($0.new) } ?? 0
        let oldEnd = next?.old.location ?? oldLength
        let newEnd = next?.new.location ?? newLength
        if location == oldEnd { return newEnd }
        return newStart + min(location - oldStart, newEnd - newStart)
    }
}

/// Carries places in a text, such as the ends of a selection, across a
/// change to the whole of it.
///
/// A rename or the Speaker labels switch rewrites a label on many lines, so
/// the text before a place can grow or shrink by far more than one line's
/// worth. When both texts have the same lines, as they do after those
/// changes, a place keeps its line and its place in the line's words: it
/// moves with a change earlier in its line, and one inside the change goes
/// the same distance into what replaced it, or to its end. When the lines
/// differ it is placed across the one span that changed in the whole text.
struct TextPlacement {
    private let old: NSString
    private let new: NSString
    /// Where each line starts in `old` and `new`, when they have as many.
    private let lineStarts: (old: [Int], new: [Int])?
    private let change: (old: NSRange, new: NSRange)

    init(from old: NSString, to new: NSString) {
        self.old = old
        self.new = new
        let oldStarts = Self.lineStarts(of: old)
        let newStarts = Self.lineStarts(of: new)
        lineStarts = oldStarts.count == newStarts.count ? (oldStarts, newStarts) : nil
        change = TranscriptEditorCoordinator.changedRanges(from: old, to: new)
    }

    /// Where `location` in the old text is in the new.
    func place(_ location: Int) -> Int {
        let location = min(max(location, 0), old.length)
        guard let lineStarts else { return Self.place(location, across: change) }
        let line = Self.line(containing: location, starts: lineStarts.old)
        let oldLine = Self.range(ofLine: line, starts: lineStarts.old, length: old.length)
        let newLine = Self.range(ofLine: line, starts: lineStarts.new, length: new.length)
        let lineChange = TranscriptEditorCoordinator.changedRanges(
            from: old.substring(with: oldLine) as NSString,
            to: new.substring(with: newLine) as NSString
        )
        return newLine.location + Self.place(location - oldLine.location, across: lineChange)
    }

    private static func place(_ location: Int, across change: (old: NSRange, new: NSRange)) -> Int {
        if location <= change.old.location { return location }
        if location >= NSMaxRange(change.old) { return location + change.new.length - change.old.length }
        return change.new.location + min(location - change.old.location, change.new.length)
    }

    private static func lineStarts(of text: NSString) -> [Int] {
        var starts = [0]
        var searchRange = NSRange(location: 0, length: text.length)
        while true {
            let newline = text.range(of: "\n", options: .literal, range: searchRange)
            guard newline.location != NSNotFound else { break }
            starts.append(NSMaxRange(newline))
            searchRange = NSRange(location: NSMaxRange(newline), length: text.length - NSMaxRange(newline))
        }
        return starts
    }

    /// The last line starting at or before `location`.
    private static func line(containing location: Int, starts: [Int]) -> Int {
        var low = 0
        var high = starts.count - 1
        while low < high {
            let middle = (low + high + 1) / 2
            if starts[middle] <= location { low = middle } else { high = middle - 1 }
        }
        return low
    }

    /// A line's text, without the newline that ends it.
    private static func range(ofLine line: Int, starts: [Int], length: Int) -> NSRange {
        let end = line + 1 < starts.count ? starts[line + 1] - 1 : length
        return NSRange(location: starts[line], length: end - starts[line])
    }
}

/// Draws selected text in a highlighted line on the highlight's selected
/// shade rather than the system's selection colour, which can match the
/// highlight so closely that the selection disappears (see
/// `SpeakerHighlightPalette`). Selected text elsewhere is drawn as usual.
final class TranscriptLayoutManager: NSLayoutManager {
    /// Each highlight colour in use and its selected shade.
    var selectedFills: [(highlight: NSColor, selected: NSColor)] = []
    /// What `drawBackground` is drawing, so a fill looks only at the text on
    /// screen however large the selection, and the selection it is drawing.
    private var drawing: (origin: NSPoint, characters: NSRange, selection: [NSRange])?

    override func drawBackground(forGlyphRange glyphsToShow: NSRange, at origin: NSPoint) {
        drawing = (
            origin,
            characterRange(forGlyphRange: glyphsToShow, actualGlyphRange: nil),
            selectedFills.isEmpty ? [] : selectedRangesForDrawing()
        )
        defer { drawing = nil }
        super.drawBackground(forGlyphRange: glyphsToShow, at: origin)
    }

    /// The text view's selection, read on the main actor that owns it.
    ///
    /// A layout manager is not isolated to the main actor, but AppKit draws
    /// views on the main thread, and the transcript's text view does not draw
    /// concurrently, so `drawBackground` always runs there. Should it ever run
    /// elsewhere, the selection is drawn in the system's colour throughout
    /// rather than reading the view from the wrong thread.
    private func selectedRangesForDrawing() -> [NSRange] {
        guard Thread.isMainThread, let textView = firstTextView else { return [] }
        return MainActor.assumeIsolated {
            textView.selectedRanges.map(\.rangeValue)
        }
    }

    /// TextKit fills the selection over highlighted text in place of the
    /// highlight. After it does, this fills the part of the selection that
    /// lies in highlighted text again, in each highlight's selected shade.
    override func fillBackgroundRectArray(
        _ rectArray: UnsafePointer<NSRect>,
        count rectCount: Int,
        forCharacterRange charRange: NSRange,
        color: NSColor
    ) {
        super.fillBackgroundRectArray(rectArray, count: rectCount, forCharacterRange: charRange, color: color)
        guard !selectedFills.isEmpty, rectCount > 0, charRange.length > 0,
              // A highlight's own fill.
              !selectedFills.contains(where: { $0.highlight === color }),
              let drawing,
              let filled = charRange.intersection(drawing.characters) else { return }
        let bounds = UnsafeBufferPointer(start: rectArray, count: rectCount)
        // TextKit set the fill colour for this call and may not set it again
        // before the next.
        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        for range in drawing.selection {
            guard let selected = range.intersection(filled), selected.length > 0 else { continue }
            var index = selected.location
            while index < NSMaxRange(selected) {
                var run = NSRange()
                let highlight = temporaryAttribute(
                    .backgroundColor,
                    atCharacterIndex: index,
                    longestEffectiveRange: &run,
                    in: selected
                ) as? NSColor
                index = max(NSMaxRange(run), index + 1)
                guard let highlight,
                      let fill = selectedFills.first(where: { $0.highlight === highlight })?.selected
                else { continue }
                let glyphs = glyphRange(forCharacterRange: run, actualCharacterRange: nil)
                guard glyphs.length > 0,
                      let container = textContainer(forGlyphAt: glyphs.location, effectiveRange: nil)
                else { continue }
                fill.setFill()
                enumerateEnclosingRects(
                    forGlyphRange: glyphs,
                    withinSelectedGlyphRange: glyphs,
                    in: container
                ) { rect, _ in
                    let placed = rect.offsetBy(dx: drawing.origin.x, dy: drawing.origin.y)
                    for bound in bounds {
                        let clipped = placed.intersection(bound)
                        if !clipped.isEmpty { clipped.fill(using: .sourceOver) }
                    }
                }
            }
        }
    }
}

/// Undo that waits while the transcript is locked, as during a speaker
/// rename, so it cannot step through text the model is about to replace.
///
/// Past the last edit it can undo, it reaches the model's change, and past the
/// last it can redo, the model's change to redo.
final class TranscriptUndoManager: UndoManager {
    var allowsUndo: () -> Bool = { true }
    var modelUndo: TranscriptModelAction?
    var modelRedo: TranscriptModelAction?

    override var canUndo: Bool { allowsUndo() && (super.canUndo || modelUndo != nil) }
    override var canRedo: Bool { allowsUndo() && (super.canRedo || modelRedo != nil) }

    override var undoActionName: String {
        super.canUndo ? super.undoActionName : modelUndo?.name ?? super.undoActionName
    }

    override var redoActionName: String {
        super.canRedo ? super.redoActionName : modelRedo?.name ?? super.redoActionName
    }

    override var undoMenuItemTitle: String {
        guard !super.canUndo, let modelUndo else { return super.undoMenuItemTitle }
        return undoMenuTitle(forUndoActionName: modelUndo.name)
    }

    override var redoMenuItemTitle: String {
        guard !super.canRedo, let modelRedo else { return super.redoMenuItemTitle }
        return redoMenuTitle(forUndoActionName: modelRedo.name)
    }

    override func undo() {
        guard allowsUndo() else { return }
        if super.canUndo {
            super.undo()
        } else {
            modelUndo?.perform()
        }
    }

    override func redo() {
        guard allowsUndo() else { return }
        if super.canRedo {
            super.redo()
        } else {
            modelRedo?.perform()
        }
    }
}

/// The transcript's text view. Escape closes an open find bar, and the end of
/// an input method's composition is reported so it can be saved.
final class TranscriptNSTextView: NSTextView {
    var onCompositionEnded: (() -> Void)?

    override func cancelOperation(_ sender: Any?) {
        if let scrollView = enclosingScrollView, scrollView.isFindBarVisible {
            let item = NSMenuItem()
            item.tag = NSTextFinder.Action.hideFindInterface.rawValue
            performTextFinderAction(item)
        } else {
            super.cancelOperation(sender)
        }
    }

    override func unmarkText() {
        let wasComposing = hasMarkedText()
        super.unmarkText()
        if wasComposing { onCompositionEnded?() }
    }
}

/// Routes the Find menu to the transcript editor on screen, if any.
@MainActor
final class TranscriptFindController {
    weak var coordinator: TranscriptEditorCoordinator?

    func perform(_ action: NSTextFinder.Action) {
        guard coordinator?.performFindAction(action) == true else {
            NSSound.beep()
            return
        }
    }
}

private struct TranscriptFindControllerKey: FocusedValueKey {
    typealias Value = TranscriptFindController
}

extension FocusedValues {
    /// Set by the transcript window while a ready transcript is shown.
    var transcriptFindController: TranscriptFindController? {
        get { self[TranscriptFindControllerKey.self] }
        set { self[TranscriptFindControllerKey.self] = newValue }
    }
}

/// Edit ▸ Find, for the transcript. It works wherever focus is in the
/// transcript window, and is disabled when no ready transcript is shown.
struct TranscriptFindCommands: Commands {
    @FocusedValue(\.transcriptFindController) private var findController

    var body: some Commands {
        CommandGroup(after: .pasteboard) {
            Divider()
            Menu("Find") {
                Button("Find in Transcript…") { findController?.perform(.showFindInterface) }
                    .keyboardShortcut("f", modifiers: .command)
                    .disabled(findController == nil)
                Button("Find Next") { findController?.perform(.nextMatch) }
                    .keyboardShortcut("g", modifiers: .command)
                    .disabled(findController == nil)
                Button("Find Previous") { findController?.perform(.previousMatch) }
                    .keyboardShortcut("g", modifiers: [.command, .shift])
                    .disabled(findController == nil)
                Button("Use Selection for Find") { findController?.perform(.setSearchString) }
                    .keyboardShortcut("e", modifiers: .command)
                    .disabled(findController == nil)
            }
        }
    }
}

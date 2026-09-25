import AppKit
import EarsCore
import Foundation
import SwiftUI
import Testing
@testable import Ears

// Renders the transcript area off screen, as the app lays it out, and checks
// the highlight colours reach the pixels. With EARS_SNAPSHOT_DIR set it also
// writes PNGs there for review. All text is synthetic.

private let snapshotTranscript = """
[00:01] Robin: Morning all. Shall we start with the garden plan for the spring?
[00:05] Casey: Yes. The tomatoes need more sun this year, so the beds by the fence should move.
[00:12] Samantha: I can move the planters on Saturday if someone helps with the heavy ones.
[00:18] Robin?: Maybe the herbs can go by the gate instead.
[00:21] Casey: Agreed. Then the garden budget covers new soil and two more planters.
[00:27] Sam: I will ask the hardware store about delivery.
[00:31] Robin: Great, let us order this week and plant in April.
[00:36] Casey: I will write up the garden list tonight.
"""

private let snapshotSpeakers = ["Robin", "Casey", "Samantha", "Sam"]
private let snapshotDocumentID = UUID()

private struct SnapshotTranscriptArea: View {
    let highlighted: Set<String>
    let findController: TranscriptFindController

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Toggle("Speaker labels", isOn: .constant(true))
                    .toggleStyle(.switch)
                Divider().frame(height: 20)
                Text("Speakers").font(.caption).foregroundStyle(.secondary)
                ForEach(Array(snapshotSpeakers.enumerated()), id: \.element) { index, name in
                    SpeakerHighlightChip(
                        name: name,
                        color: SpeakerHighlightPalette.color(at: index),
                        isHighlighted: highlighted.contains(name),
                        canHighlight: true,
                        canRename: true,
                        onToggleHighlight: {},
                        onRename: {}
                    )
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal)
            .padding(.vertical, 8)
            Divider()
            TranscriptTextEditor(
                text: snapshotTranscript,
                documentID: snapshotDocumentID,
                isEditable: true,
                speakerNames: snapshotSpeakers,
                highlights: snapshotSpeakers.enumerated().compactMap { index, name in
                    highlighted.contains(name)
                        ? SpeakerHighlight(name: name, color: SpeakerHighlightPalette.color(at: index))
                        : nil
                },
                findController: findController,
                onEdit: { _ in }
            )
            .padding(8)
        }
        .background(Color(nsColor: .windowBackgroundColor))
    }
}

@MainActor
private final class SnapshotScene {
    let window: NSWindow
    let host: NSHostingView<SnapshotTranscriptArea>
    let findController = TranscriptFindController()

    init(appearance: NSAppearance.Name, highlighted: Set<String>) {
        _ = NSApplication.shared
        let size = NSSize(width: 820, height: 330)
        window = NSWindow(
            contentRect: NSRect(origin: NSPoint(x: -20_000, y: -20_000), size: size),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: appearance)
        // Render in sRGB, not the display's profile, so pixels compare with
        // the palette and the PNGs look the same on any screen.
        window.colorSpace = .sRGB
        host = NSHostingView(rootView: SnapshotTranscriptArea(highlighted: highlighted, findController: findController))
        host.frame = NSRect(origin: .zero, size: size)
        window.contentView = host
        settle()
    }

    var editor: TranscriptEditorCoordinator? { findController.coordinator }

    func settle() {
        host.layoutSubtreeIfNeeded()
        RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.2))
        host.layoutSubtreeIfNeeded()
    }

    func render() throws -> NSBitmapImageRep {
        let rep = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: rep)
        return rep
    }

    /// The rendered colour behind the first space of `line`, where no glyph
    /// ink can cover the background.
    func backgroundColor(ofLine line: String, in rep: NSBitmapImageRep) throws -> NSColor {
        let text = try #require(editor).textView.string as NSString
        let lineRange = text.range(of: line)
        try #require(lineRange.location != NSNotFound)
        return try backgroundColor(ofSpaceAt: text.range(of: " ", range: lineRange).location, in: rep)
    }

    /// The rendered colour behind the space at `index`.
    func backgroundColor(ofSpaceAt index: Int, in rep: NSBitmapImageRep) throws -> NSColor {
        let editor = try #require(editor)
        let textView = editor.textView
        let layoutManager = try #require(textView.layoutManager)
        let textContainer = try #require(textView.textContainer)
        let text = textView.string as NSString
        try #require(index != NSNotFound && text.character(at: index) == 0x20)
        let space = NSRange(location: index, length: 1)
        let glyphs = layoutManager.glyphRange(forCharacterRange: space, actualCharacterRange: nil)
        var rect = layoutManager.boundingRect(forGlyphRange: glyphs, in: textContainer)
        rect = rect.offsetBy(dx: textView.textContainerOrigin.x, dy: textView.textContainerOrigin.y)
        let point = host.convert(NSPoint(x: rect.midX, y: rect.midY), from: textView)
        let scale = CGFloat(rep.pixelsWide) / host.bounds.width
        let y = host.isFlipped ? point.y : host.bounds.height - point.y
        let color = try #require(rep.colorAt(x: Int(point.x * scale), y: Int(y * scale)))
        return try #require(color.usingColorSpace(.sRGB))
    }

    func write(_ rep: NSBitmapImageRep, named name: String) throws {
        guard let directory = ProcessInfo.processInfo.environment["EARS_SNAPSHOT_DIR"] else { return }
        let url = URL(fileURLWithPath: directory, isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        let data = try #require(rep.representation(using: .png, properties: [:]))
        try data.write(to: url.appendingPathComponent(name))
    }
}

private func resolved(_ color: NSColor, in appearance: NSAppearance.Name) -> NSColor {
    var result = color
    NSAppearance(named: appearance)?.performAsCurrentDrawingAppearance {
        result = color.usingColorSpace(.sRGB) ?? color
    }
    return result
}

/// Which of `candidates` a rendered pixel shows. Rendering off screen shifts
/// colours slightly through the display's colour profile, so the test asks
/// which colour a pixel is nearest rather than for an exact match.
private func nearest(_ sample: NSColor, among candidates: [(name: String, color: NSColor)]) -> String? {
    candidates.min { lhs, rhs in
        distance(sample, lhs.color) < distance(sample, rhs.color)
    }?.name
}

private func distance(_ lhs: NSColor, _ rhs: NSColor) -> CGFloat {
    let red = lhs.redComponent - rhs.redComponent
    let green = lhs.greenComponent - rhs.greenComponent
    let blue = lhs.blueComponent - rhs.blueComponent
    return red * red + green * green + blue * blue
}

@MainActor
@Test func transcriptHighlightsReachThePixelsInBothAppearances() throws {
    for (appearance, name) in [
        (NSAppearance.Name.aqua, "a-two-speakers-highlighted-light.png"),
        (NSAppearance.Name.darkAqua, "b-two-speakers-highlighted-dark.png"),
    ] {
        let scene = SnapshotScene(appearance: appearance, highlighted: ["Robin", "Casey"])
        let editor = try #require(scene.editor)
        #expect(editor.highlightedRanges.count == 6)
        let rep = try scene.render()
        try scene.write(rep, named: name)

        let robin = try scene.backgroundColor(ofLine: "[00:18] Robin?: Maybe the herbs", in: rep)
        let casey = try scene.backgroundColor(ofLine: "[00:21] Casey: Agreed.", in: rep)
        let samantha = try scene.backgroundColor(ofLine: "[00:12] Samantha: I can move", in: rep)
        let candidates = [(name: "page", color: resolved(.textBackgroundColor, in: appearance))]
            + SpeakerHighlightPalette.colors.enumerated().map { index, color in
                (name: "palette \(index)", color: resolved(color, in: appearance))
            }
        #expect(nearest(robin, among: candidates) == "palette 0", "\(appearance.rawValue) Robin: \(robin)")
        #expect(nearest(casey, among: candidates) == "palette 1", "\(appearance.rawValue) Casey: \(casey)")
        #expect(nearest(samantha, among: candidates) == "page", "\(appearance.rawValue) Samantha: \(samantha)")
    }
}

@MainActor
@Test func selectionInAHighlightedLineStaysVisibleInBothAppearances() throws {
    for (appearance, name) in [
        (NSAppearance.Name.aqua, "d-selection-across-highlighted-line-light.png"),
        (NSAppearance.Name.darkAqua, "e-selection-across-highlighted-line-dark.png"),
    ] {
        let scene = SnapshotScene(appearance: appearance, highlighted: ["Robin", "Casey"])
        defer { scene.window.close() }
        let editor = try #require(scene.editor)
        let text = editor.textView.string as NSString
        // From the middle of a highlighted Casey line into the plain
        // Samantha line below it.
        let casey = text.range(of: "[00:05] Casey: Yes. The tomatoes need more sun")
        let samantha = text.range(of: "[00:12] Samantha: I can move the planters")
        let start = text.range(of: "tomatoes", range: casey).location
        scene.window.makeFirstResponder(editor.textView)
        editor.textView.setSelectedRange(NSRange(location: start, length: NSMaxRange(samantha) - start))
        scene.settle()
        let rep = try scene.render()
        try scene.write(rep, named: name)

        let unselected = try scene.backgroundColor(ofLine: "[00:05] Casey: Yes.", in: rep)
        let otherLine = try scene.backgroundColor(ofLine: "[00:21] Casey: Agreed.", in: rep)
        let selected = try scene.backgroundColor(ofSpaceAt: text.range(of: " need", range: casey).location, in: rep)
        let selectedPlain = try scene.backgroundColor(ofSpaceAt: text.range(of: " can", range: samantha).location, in: rep)
        let page = [(name: "page", color: resolved(.textBackgroundColor, in: appearance))]
        let systemSelection = [NSColor.selectedTextBackgroundColor, .unemphasizedSelectedTextBackgroundColor].map { color in
            (name: "system selection", color: resolved(color, in: appearance))
        }
        let palette = SpeakerHighlightPalette.colors.enumerated().map { index, color in
            (name: "palette \(index)", color: resolved(color, in: appearance))
        }
        let selectedShades = SpeakerHighlightPalette.selectedColors.enumerated().map { index, color in
            (name: "selected \(index)", color: resolved(color, in: appearance))
        }
        let label = appearance.rawValue

        // The unselected rest of the line keeps the speaker's colour...
        #expect(distance(unselected, otherLine) < 0.0001, "\(label): \(unselected) and \(otherLine)")
        #expect(nearest(unselected, among: page + systemSelection + palette) == "palette 1", "\(label): \(unselected)")
        // ...the selected part of it is drawn in that colour's selected shade,
        // which reads apart from it...
        #expect(nearest(selected, among: page + systemSelection + palette + selectedShades) == "selected 1", "\(label): \(selected)")
        #expect(luminanceContrast(selected, unselected) >= 1.4, "\(label): \(selected) on \(unselected)")
        // ...and the selection outside highlighted lines is the system's.
        #expect(nearest(selectedPlain, among: page + systemSelection + palette + selectedShades) == "system selection", "\(label): \(selectedPlain)")
    }
}

private func luminanceContrast(_ lhs: NSColor, _ rhs: NSColor) -> Double {
    func luminance(_ color: NSColor) -> Double {
        func linear(_ component: CGFloat) -> Double {
            let value = Double(component)
            return value <= 0.04045 ? value / 12.92 : pow((value + 0.055) / 1.055, 2.4)
        }
        return 0.2126 * linear(color.redComponent) + 0.7152 * linear(color.greenComponent)
            + 0.0722 * linear(color.blueComponent)
    }
    let (a, b) = (luminance(lhs), luminance(rhs))
    return (max(a, b) + 0.05) / (min(a, b) + 0.05)
}

@MainActor
@Test func transcriptFindBarSnapshot() throws {
    try preservingFindPasteboard {
        let scene = SnapshotScene(appearance: .aqua, highlighted: ["Robin", "Casey"])
        defer { scene.window.close() }
        let editor = try #require(scene.editor)
        scene.window.makeFirstResponder(nil)

        #expect(editor.performFindAction(.showFindInterface))
        scene.settle()
        #expect(editor.scrollView.isFindBarVisible)
        #expect((editor.scrollView.findBarView?.frame.height ?? 0) > 0)

        let text = editor.textView.string as NSString
        let first = text.range(of: "garden")
        let second = text.range(
            of: "garden",
            range: NSRange(location: NSMaxRange(first), length: text.length - NSMaxRange(first))
        )
        scene.window.makeFirstResponder(editor.textView)
        editor.textView.setSelectedRange(first)
        #expect(editor.performFindAction(.setSearchString))
        #expect(editor.performFindAction(.nextMatch))
        scene.settle()
        #expect(findSearchField(in: editor.scrollView.findBarView)?.stringValue == "garden")
        #expect(editor.textView.selectedRange() == second)
        let rep = try scene.render()
        try scene.write(rep, named: "c-find-bar-with-search-term.png")
    }
}

@MainActor
private func findSearchField(in view: NSView?) -> NSSearchField? {
    guard let view else { return nil }
    if let field = view as? NSSearchField { return field }
    for subview in view.subviews {
        if let field = findSearchField(in: subview) { return field }
    }
    return nil
}

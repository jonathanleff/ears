import AppKit
import SwiftUI

/// Background colours for highlighted speakers. Each is a pale tint in the
/// light appearance and a deep one in the dark, chosen so the transcript's
/// text colour keeps at least a 7:1 contrast ratio on top of it.
enum SpeakerHighlightPalette {
    static let colors: [NSColor] = [
        (light: 0xFFE36E, dark: 0x6B5600), // yellow
        (light: 0xB8D8FF, dark: 0x235090), // blue
        (light: 0xBDEBB5, dark: 0x25602E), // green
        (light: 0xFFC4E1, dark: 0x7A2A5C), // pink
        (light: 0xFFD0A1, dark: 0x7A4411), // orange
        (light: 0xD9C8FF, dark: 0x523C94), // purple
        (light: 0xAEE8E1, dark: 0x14595A), // teal
        (light: 0xFFBDBA, dark: 0x852A2A), // red
    ].map { pair in
        NSColor(name: nil) { appearance in
            let isDark = appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
            return color(hex: isDark ? pair.dark : pair.light)
        }
    }

    /// The colour of the speaker at `index` in the session's speaker list,
    /// which keeps each speaker's colour for as long as the session is shown.
    static func color(at index: Int) -> NSColor {
        colors[((index % colors.count) + colors.count) % colors.count]
    }

    private static func color(hex: Int) -> NSColor {
        NSColor(
            srgbRed: CGFloat((hex >> 16) & 0xFF) / 255,
            green: CGFloat((hex >> 8) & 0xFF) / 255,
            blue: CGFloat(hex & 0xFF) / 255,
            alpha: 1
        )
    }
}

/// Which speakers' lines are highlighted, for one session. Highlights belong
/// to the session they were made in and only show while its speaker labels
/// do, since without labels no line names a speaker.
struct SpeakerHighlightSelection: Equatable {
    private(set) var sessionID: UUID?
    private(set) var speakerIDs: Set<String> = []

    func highlightedSpeakerIDs(sessionID currentID: UUID?, labelsShown: Bool) -> Set<String> {
        guard labelsShown, let currentID, currentID == sessionID else { return [] }
        return speakerIDs
    }

    func isHighlighted(_ speakerID: String, sessionID currentID: UUID?, labelsShown: Bool) -> Bool {
        highlightedSpeakerIDs(sessionID: currentID, labelsShown: labelsShown).contains(speakerID)
    }

    mutating func toggle(_ speakerID: String, sessionID currentID: UUID) {
        if sessionID != currentID {
            sessionID = currentID
            speakerIDs = []
        }
        if speakerIDs.remove(speakerID) == nil {
            speakerIDs.insert(speakerID)
        }
    }

    mutating func clear() {
        sessionID = nil
        speakerIDs = []
    }
}

/// A speaker in the transcript's top bar: a click highlights their lines, and
/// the pencil or the context menu renames them.
struct SpeakerHighlightChip: View {
    let name: String
    let color: NSColor
    let isHighlighted: Bool
    let canHighlight: Bool
    let canRename: Bool
    let onToggleHighlight: () -> Void
    let onRename: () -> Void

    var body: some View {
        HStack(spacing: 2) {
            Button(action: onToggleHighlight) {
                HStack(spacing: 5) {
                    Circle()
                        .fill(Color(nsColor: color))
                        .overlay(Circle().strokeBorder(Color.secondary.opacity(0.6), lineWidth: 0.5))
                        .frame(width: 9, height: 9)
                        .accessibilityHidden(true)
                    Label(name, systemImage: isHighlighted ? "highlighter" : "person.wave.2")
                }
            }
            .buttonStyle(SpeakerChipButtonStyle(color: color, isHighlighted: isHighlighted))
            .disabled(!canHighlight)
            .help(highlightHelp)
            .accessibilityLabel(name)
            .accessibilityValue(isHighlighted ? "Highlighted" : "Not highlighted")
            .accessibilityHint(canHighlight ? "Toggles highlighting of this speaker's lines" : highlightHelp)
            .accessibilityAddTraits(isHighlighted ? .isSelected : [])

            Button(action: onRename) {
                Image(systemName: "pencil")
            }
            .buttonStyle(.borderless)
            .disabled(!canRename)
            .help("Rename this speaker throughout the session")
            .accessibilityLabel("Rename \(name)…")
        }
        .contextMenu {
            Button("Rename…", action: onRename)
                .disabled(!canRename)
        }
    }

    private var highlightHelp: String {
        if !canHighlight { return "Turn on Speaker labels to highlight a speaker's lines" }
        return isHighlighted
            ? "Stop highlighting \(name)'s lines"
            : "Highlight \(name)'s lines in the transcript"
    }
}

private struct SpeakerChipButtonStyle: ButtonStyle {
    let color: NSColor
    let isHighlighted: Bool

    func makeBody(configuration: Configuration) -> some View {
        SpeakerChipBody(configuration: configuration, color: color, isHighlighted: isHighlighted)
    }
}

private struct SpeakerChipBody: View {
    let configuration: ButtonStyleConfiguration
    let color: NSColor
    let isHighlighted: Bool
    @Environment(\.isEnabled) private var isEnabled

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 6, style: .continuous)
        configuration.label
            .foregroundStyle(.primary)
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(shape.fill(isHighlighted ? Color(nsColor: color) : Color.secondary.opacity(0.12)))
            .overlay(shape.strokeBorder(
                isHighlighted ? Color.primary.opacity(0.35) : Color.secondary.opacity(0.35),
                lineWidth: isHighlighted ? 1 : 0.5
            ))
            .contentShape(shape)
            .opacity(isEnabled ? (configuration.isPressed ? 0.7 : 1) : 0.45)
    }
}

import AppKit
import SwiftUI

/// Background colours for highlighted speakers. Each is a pale tint in the
/// light appearance and a deep one in the dark, chosen so the transcript's
/// text colour keeps at least a 7:1 contrast ratio on top of it.
///
/// Speakers take the colours in this order, which is chosen for colour-vision
/// deficiencies. Under protanopia or deuteranopia, which account for nearly
/// all colour blindness, these tints fall into about three groups: warm
/// (yellow, orange, green, red), blue (blue, purple) and grey (pink, teal).
/// Each colour is followed by one from another group, so neighbouring
/// speakers, including the last and the first, differ by a CIEDE2000 distance
/// of at least 15 when either is simulated (Machado, Oliveira and Fernandes,
/// 2009), as they do with typical vision, and the first three speakers all
/// differ by at least 10. Past that, colour alone cannot tell every speaker
/// apart; each highlighted line still names its speaker. Tritanopia, which is
/// rare, is weakest between pink and orange.
///
/// Each also has a selected shade, which selected text in a highlighted line
/// is drawn on instead of the system's selection colour. That colour is a pale
/// tint of the user's accent colour, and the light tints here sit so close to
/// one accent's selection or another's (blue, pink, green, orange, red) that a
/// selection inside a line of that colour could not be seen. The selected
/// shade is darker in the light appearance and lighter in the dark, as the
/// system's selection is against the page, differs from its tint by a
/// contrast ratio of at least 1.45, and keeps text at 7:1 in the light
/// appearance and 4.5:1 in the dark.
enum SpeakerHighlightPalette {
    private static let tints: [(light: Int, dark: Int, selectedLight: Int, selectedDark: Int)] = [
        (light: 0xAEE8E1, dark: 0x14595A, selectedLight: 0x4DBBAD, selectedDark: 0x217779), // teal
        (light: 0xFFE36E, dark: 0x6B5600, selectedLight: 0xC9A716, selectedDark: 0x8A7107), // yellow
        (light: 0xB8D8FF, dark: 0x235090, selectedLight: 0x75ACF0, selectedDark: 0x366CB9), // blue
        (light: 0xFFBDBA, dark: 0x852A2A, selectedLight: 0xF1837E, selectedDark: 0xBB4444), // red
        (light: 0xD9C8FF, dark: 0x523C94, selectedLight: 0xB396F3, selectedDark: 0x745DB7), // purple
        (light: 0xBDEBB5, dark: 0x25602E, selectedLight: 0x60BE50, selectedDark: 0x367D41), // green
        (light: 0xFFC4E1, dark: 0x7A2A5C, selectedLight: 0xF286BB, selectedDark: 0xAF4487), // pink
        (light: 0xFFD0A1, dark: 0x7A4411, selectedLight: 0xEA9743, selectedDark: 0x9E5C1E), // orange
    ]

    static let colors: [NSColor] = tints.map { dynamicColor(light: $0.light, dark: $0.dark) }

    /// The selected shade of each colour in `colors`, at the same index.
    static let selectedColors: [NSColor] = tints.map { dynamicColor(light: $0.selectedLight, dark: $0.selectedDark) }

    /// The colour of the speaker at `index` in the session's speaker list.
    /// That list is sorted by speaker ID, not name, so a speaker keeps their
    /// colour through renames and the Speaker labels switch.
    static func color(at index: Int) -> NSColor {
        colors[((index % colors.count) + colors.count) % colors.count]
    }

    /// The selected shade of a palette colour. A colour from elsewhere gets a
    /// shade a third of the way to the text colour.
    static func selectedColor(for color: NSColor) -> NSColor {
        if let index = colors.firstIndex(where: { $0 === color }) { return selectedColors[index] }
        return NSColor(name: nil) { appearance in
            var shade = color
            appearance.performAsCurrentDrawingAppearance {
                shade = color.usingColorSpace(.sRGB)?.blended(withFraction: 1.0 / 3, of: .textColor) ?? color
            }
            return shade
        }
    }

    private static func dynamicColor(light: Int, dark: Int) -> NSColor {
        NSColor(name: nil) { appearance in
            let isDark = appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
            return color(hex: isDark ? dark : light)
        }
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
    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.sessionID == rhs.sessionID && lhs.speakerIDs == rhs.speakerIDs
    }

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
            beforeMerges = [:]
        }
        if speakerIDs.remove(speakerID) == nil {
            speakerIDs.insert(speakerID)
        }
    }

    /// Which of a merged pair was highlighted before the merge, by merged
    /// speaker, so taking the merge back can restore it.
    private var beforeMerges: [String: (speaker: Bool, target: Bool)] = [:]

    /// A merged speaker's highlight passes to the speaker they became.
    mutating func merge(_ speakerID: String, into targetID: String, sessionID currentID: UUID) {
        guard sessionID == currentID else { return }
        beforeMerges[speakerID] = (speakerIDs.contains(speakerID), speakerIDs.contains(targetID))
        if speakerIDs.remove(speakerID) != nil { speakerIDs.insert(targetID) }
    }

    /// A speaker taken back out of a merge gets back the highlights the pair
    /// had before it. When the user has changed the merged speaker's highlight
    /// since, the separated lines keep the highlight they had under it.
    mutating func unmerge(_ speakerID: String, from targetID: String, sessionID currentID: UUID) {
        guard sessionID == currentID else { return }
        let targetHighlighted = speakerIDs.contains(targetID)
        if let before = beforeMerges.removeValue(forKey: speakerID), targetHighlighted == (before.speaker || before.target) {
            if before.speaker { speakerIDs.insert(speakerID) }
            if !before.target { speakerIDs.remove(targetID) }
        } else if targetHighlighted {
            speakerIDs.insert(speakerID)
        }
    }

    mutating func clear() {
        sessionID = nil
        speakerIDs = []
        beforeMerges = [:]
    }
}

/// A speaker in the transcript's top bar: a click highlights their lines, and
/// the pencil button beside it or the context menu renames them. The context
/// menu also merges them into another speaker.
///
/// A highlighted chip is filled with the speaker's colour and shows a
/// checkmark where the colour dot was, so the state does not rest on colour
/// alone.
struct SpeakerHighlightChip: View {
    let name: String
    let color: NSColor
    let isHighlighted: Bool
    let canHighlight: Bool
    let canRename: Bool
    /// The other speakers this one can be merged into, as (ID, name).
    var mergeTargets: [(id: String, name: String)] = []
    let onToggleHighlight: () -> Void
    let onRename: () -> Void
    var onMerge: (String) -> Void = { _ in }

    var body: some View {
        HStack(spacing: 3) {
            Button(action: onToggleHighlight) {
                HStack(spacing: 5) {
                    // The speaker's colour at rest; once highlighted, the
                    // fill shows the colour and a checkmark takes its place.
                    ZStack {
                        if isHighlighted {
                            Image(systemName: "checkmark")
                                .font(.caption.weight(.bold))
                        } else {
                            Circle()
                                .fill(Color(nsColor: color))
                                .overlay(Circle().strokeBorder(Color.secondary.opacity(0.6), lineWidth: 0.5))
                                .frame(width: 9, height: 9)
                        }
                    }
                    .frame(width: 12)
                    .accessibilityHidden(true)
                    Label(name, systemImage: "person.wave.2")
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
            .buttonStyle(SpeakerRenameButtonStyle())
            .disabled(!canRename)
            .help("Rename this speaker throughout the session")
            .accessibilityLabel("Rename \(name)")
        }
        .contextMenu {
            Button("Rename…", action: onRename)
                .disabled(!canRename)
            Menu("Merge Into") {
                ForEach(mergeTargets, id: \.id) { target in
                    Button(target.name) { onMerge(target.id) }
                }
            }
            .disabled(!canRename || mergeTargets.isEmpty)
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

/// The rename button beside a speaker chip: a pencil in the secondary text
/// colour on a small bezel of the chip's height and shape, so it reads as a
/// button of its own rather than a mark between chips.
private struct SpeakerRenameButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        SpeakerRenameButtonBody(configuration: configuration)
    }
}

private struct SpeakerRenameButtonBody: View {
    let configuration: ButtonStyleConfiguration
    @Environment(\.isEnabled) private var isEnabled
    @State private var isHovered = false

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 6, style: .continuous)
        configuration.label
            .imageScale(.large)
            .fontWeight(.medium)
            .foregroundStyle(.secondary)
            .frame(width: 16, height: 16)
            .padding(.horizontal, 4)
            .padding(.vertical, 3)
            .background(shape.fill(Color.secondary.opacity(isHovered && isEnabled ? 0.2 : 0.08)))
            .overlay(shape.strokeBorder(Color.secondary.opacity(0.35), lineWidth: 0.5))
            .contentShape(shape)
            .opacity(isEnabled ? (configuration.isPressed ? 0.7 : 1) : 0.45)
            .onHover { isHovered = $0 }
    }
}

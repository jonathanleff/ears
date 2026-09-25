import Foundation

extension TranscriptFormatter {
    /// The lines each named speaker says in a transcript as it reads now,
    /// including the user's edits, as UTF-16 ranges for a text view.
    ///
    /// A line is a speaker's when it starts with the label `format` writes for
    /// them: `[mm:ss] Name: …`, `[hh:mm:ss] Name: …`, or the low-confidence
    /// `[mm:ss] Name?: …`. The timestamp and spacing are matched as loosely as
    /// `replacingSpeakerName(in:oldName:newName:)` matches them, so a line a
    /// rename would relabel is the line that gets highlighted. A line with no
    /// timestamp continues the entry above it, as when segment text holds a
    /// line break or the user splits a line; a blank line, or any other line
    /// that opens with a timestamp, ends the entry.
    ///
    /// Names are compared exactly. When one name and a colon could be read as
    /// another name, as "Sam" and "Sam: Jr", the longest name that fits wins.
    ///
    /// - Returns: an entry for every non-empty name, in document order, without
    ///   line terminators; names with no lines map to an empty array.
    public static func speakerLineRanges(
        in transcript: String,
        speakerNames: some Sequence<String>
    ) -> [String: [NSRange]] {
        let names = Array(Set(speakerNames.filter { !$0.isEmpty }))
            .sorted { lhs, rhs in
                lhs.count == rhs.count ? lhs < rhs : lhs.count > rhs.count
            }
        var result = Dictionary(uniqueKeysWithValues: names.map { ($0, [NSRange]()) })
        guard !names.isEmpty, !transcript.isEmpty else { return result }

        let text = transcript as NSString
        let length = text.length
        var owner: String?
        var location = 0
        while location < length {
            var lineStart = 0
            var lineEnd = 0
            var contentsEnd = 0
            text.getLineStart(
                &lineStart,
                end: &lineEnd,
                contentsEnd: &contentsEnd,
                for: NSRange(location: location, length: 0)
            )
            let contents = NSRange(location: lineStart, length: contentsEnd - lineStart)
            let line = text.substring(with: contents)
            switch entry(of: line) {
            case let .labelled(label):
                owner = names.first { name in isLabel(label, of: name) }
            case .timestamped, .blank:
                owner = nil
            case .continuation:
                break
            }
            if let owner, contents.length > 0 {
                result[owner, default: []].append(contents)
            }
            location = max(lineEnd, location + 1)
        }
        return result
    }

    /// The lines one speaker says; see `speakerLineRanges(in:speakerNames:)`.
    /// Pass the session's other speaker names so a longer name that starts
    /// with this one is not mistaken for it.
    public static func lineRanges(
        forSpeaker name: String,
        in transcript: String,
        otherSpeakerNames: [String] = []
    ) -> [NSRange] {
        speakerLineRanges(in: transcript, speakerNames: [name] + otherSpeakerNames)[name] ?? []
    }

    private enum LineEntry {
        /// Opens with `[timestamp]` and spacing, as the formatter writes;
        /// carries the text after them.
        case labelled(Substring)
        /// Opens with a timestamp the formatter would not write, as one
        /// indented or run into its label; someone's line, but no label a
        /// rename would rewrite.
        case timestamped
        case blank
        case continuation
    }

    private static func entry(of line: String) -> LineEntry {
        let trimmed = line.drop { $0.isWhitespace }
        guard !trimmed.isEmpty else { return .blank }
        guard let afterTimestamp = indexAfterTimestamp(in: trimmed) else { return .continuation }
        guard trimmed.startIndex == line.startIndex else { return .timestamped }
        let label = trimmed[afterTimestamp...].drop { $0.isWhitespace && !$0.isNewline }
        return label.startIndex > afterTimestamp ? .labelled(label) : .timestamped
    }

    /// The index after a leading `[digits and colons]`, or nil when the text
    /// does not open with one.
    private static func indexAfterTimestamp(in text: Substring) -> Substring.Index? {
        guard text.first == "[" else { return nil }
        let digitsStart = text.index(after: text.startIndex)
        let digitsEnd = text[digitsStart...].firstIndex { $0 != ":" && !("0"..."9").contains($0) } ?? text.endIndex
        guard digitsEnd > digitsStart, digitsEnd < text.endIndex, text[digitsEnd] == "]" else { return nil }
        return text.index(after: digitsEnd)
    }

    private static func isLabel(_ label: Substring, of name: String) -> Bool {
        guard label.hasPrefix(name) else { return false }
        let rest = label.dropFirst(name.count)
        return rest.hasPrefix(":") || rest.hasPrefix("?:")
    }
}

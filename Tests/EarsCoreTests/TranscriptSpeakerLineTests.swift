import Foundation
import Testing
@testable import EarsCore

/// The text of each range, so expectations read as transcript lines.
private func lines(
    of name: String,
    in transcript: String,
    among names: [String] = []
) -> [String] {
    let ranges = TranscriptFormatter.speakerLineRanges(in: transcript, speakerNames: [name] + names)[name] ?? []
    return ranges.map { (transcript as NSString).substring(with: $0) }
}

@Test func speakerLinesFollowEveryLabelTheFormatterWrites() {
    let session = TranscriptSession(
        status: .ready,
        segments: [
            TranscriptSegment(source: .me, startOffset: 0, endOffset: 1, text: "Opening words", isFinal: true),
            TranscriptSegment(
                source: .others, startOffset: 2, endOffset: 3, text: "Sure thing", isFinal: true,
                speakerAssignment: SpeakerAssignment(speakerID: "remote-1", confidence: .high)
            ),
            TranscriptSegment(
                source: .others, startOffset: 4, endOffset: 5, text: "Maybe later", isFinal: true,
                speakerAssignment: SpeakerAssignment(speakerID: "remote-1", confidence: .low)
            ),
            TranscriptSegment(
                source: .others, startOffset: 6, endOffset: 7, text: "Someone else", isFinal: true,
                speakerAssignment: SpeakerAssignment(speakerID: "remote-2", confidence: .high)
            ),
            TranscriptSegment(
                source: .others, startOffset: 3_700, endOffset: 3_701, text: "An hour in", isFinal: true,
                speakerAssignment: SpeakerAssignment(speakerID: "remote-1", confidence: .high)
            ),
        ],
        speakerNames: ["remote-1": "Robin"]
    )
    let transcript = TranscriptFormatter.format(session)

    #expect(lines(of: "Robin", in: transcript, among: ["Speaker 2"]) == [
        "[00:02] Robin: Sure thing",
        "[00:04] Robin?: Maybe later",
        "[01:01:40] Robin: An hour in",
    ])
    #expect(lines(of: "Speaker 2", in: transcript, among: ["Robin"]) == ["[00:06] Speaker 2: Someone else"])
    // Legacy and unassigned lines carry the source's own label.
    #expect(lines(of: "Me", in: transcript) == ["[00:00] Me: Opening words"])
}

@Test func speakerLinesTreatRegexMetacharactersInNamesLiterally() {
    let names = ["A.B (x)*", "$1 \\d+", "[Bot]", "^Lee|Kim$"]
    let transcript = """
    [00:01] A.B (x)*: literal dots and stars
    [00:02] AxB (x): not a match for the dotted name
    [00:03] $1 \\d+: dollar and backslash
    [00:04] [Bot]: brackets
    [00:05] ^Lee|Kim$: anchors and bars
    [00:06] Lee: only part of the alternation
    """
    #expect(lines(of: "A.B (x)*", in: transcript, among: names) == ["[00:01] A.B (x)*: literal dots and stars"])
    #expect(lines(of: "$1 \\d+", in: transcript, among: names) == ["[00:03] $1 \\d+: dollar and backslash"])
    #expect(lines(of: "[Bot]", in: transcript, among: names) == ["[00:04] [Bot]: brackets"])
    #expect(lines(of: "^Lee|Kim$", in: transcript, among: names) == ["[00:05] ^Lee|Kim$: anchors and bars"])
}

@Test func speakerLinesDoNotConfuseANameWithALongerOneItStarts() {
    let transcript = """
    [00:01] Sam: short name
    [00:02] Samantha: longer name
    [00:03] Sam?: short name, unsure
    [00:04] Samantha?: longer name, unsure
    [00:05] Speaker 1: first default
    [00:06] Speaker 10: tenth default
    """
    #expect(lines(of: "Sam", in: transcript) == ["[00:01] Sam: short name", "[00:03] Sam?: short name, unsure"])
    #expect(lines(of: "Samantha", in: transcript) == [
        "[00:02] Samantha: longer name",
        "[00:04] Samantha?: longer name, unsure",
    ])
    #expect(lines(of: "Speaker 1", in: transcript) == ["[00:05] Speaker 1: first default"])
}

@Test func speakerLinesPreferTheLongestNameWhenLabelsOverlap() {
    let names = ["Sam", "Sam: Jr", "Who", "Who?"]
    let transcript = """
    [00:01] Sam: Jr: a name with a colon
    [00:02] Sam: plain
    [00:03] Who?: a name ending in a question mark
    [00:04] Who??: that name, unsure
    """
    #expect(lines(of: "Sam: Jr", in: transcript, among: names) == ["[00:01] Sam: Jr: a name with a colon"])
    #expect(lines(of: "Sam", in: transcript, among: names) == ["[00:02] Sam: plain"])
    #expect(lines(of: "Who?", in: transcript, among: names) == [
        "[00:03] Who?: a name ending in a question mark",
        "[00:04] Who??: that name, unsure",
    ])
    #expect(lines(of: "Who", in: transcript, among: names).isEmpty)
    // Without the longer name to compare with, "Who?:" reads as an unsure "Who".
    #expect(lines(of: "Who", in: "[00:03] Who?: unsure") == ["[00:03] Who?: unsure"])
}

@Test func speakerLinesFollowEditsToTheText() {
    let transcript = """
    Notes typed above the transcript
    [00:01] Robin: first line, edited body
    and a line the user split off
    [00:02] Robin now speaking: label rewritten by hand
    [00:03] robin: different case
    [00:04]Robin: no space after the timestamp
     [00:05] Robin: leading space
    [00:06] Robin : space before the colon
    [00:07] Robin - no colon
    Robin: no timestamp at all

    [00:08] Robin: after a blank line
    typed after Robin again
    [00:09] Casey: someone else
    continuing Casey
    [00:10]  Robin:  extra spacing is kept
    [00:11]\tRobin: a tab
    """
    #expect(lines(of: "Robin", in: transcript, among: ["Casey"]) == [
        "[00:01] Robin: first line, edited body",
        "and a line the user split off",
        "[00:08] Robin: after a blank line",
        "typed after Robin again",
        "[00:10]  Robin:  extra spacing is kept",
        "[00:11]\tRobin: a tab",
    ])
}

@Test func speakerLinesEndAtABlankLineOrAnotherTimestamp() {
    let transcript = "[00:01] Robin: one\n   \nloose note\n[00:02] Casey: two\nstill Casey"
    #expect(lines(of: "Robin", in: transcript, among: ["Casey"]) == ["[00:01] Robin: one"])
    #expect(lines(of: "Casey", in: transcript, among: ["Robin"]) == ["[00:02] Casey: two", "still Casey"])

    // A timestamp the formatter would not write still starts someone else's line.
    let untidy = "[00:01] Robin: one\n[00:02]Casey: run together\n[00:03] Robin: two\n  [00:04] Casey: indented"
    #expect(lines(of: "Robin", in: untidy, among: ["Casey"]) == ["[00:01] Robin: one", "[00:03] Robin: two"])
    #expect(lines(of: "Casey", in: untidy, among: ["Robin"]).isEmpty)
}

@Test func speakerLinesHandleEveryLineEnding() {
    let crlf = "[00:01] Robin: one\r\n[00:02] Casey: two\r\n[00:03] Robin: three\r\n"
    let ranges = TranscriptFormatter.lineRanges(forSpeaker: "Robin", in: crlf, otherSpeakerNames: ["Casey"])
    #expect(ranges == [NSRange(location: 0, length: 18), NSRange(location: 40, length: 20)])
    #expect(ranges.map { (crlf as NSString).substring(with: $0) } == [
        "[00:01] Robin: one",
        "[00:03] Robin: three",
    ])

    let mixed = "[00:01] Robin: cr\r[00:02] Robin: lf\n[00:03] Robin: separator\u{2028}[00:04] Robin: end"
    #expect(lines(of: "Robin", in: mixed) == [
        "[00:01] Robin: cr",
        "[00:02] Robin: lf",
        "[00:03] Robin: separator",
        "[00:04] Robin: end",
    ])
}

@Test func speakerLinesAreUTF16RangesForTextViews() {
    let transcript = "[00:01] Zoë 🎙️: café ☕️\n[00:02] Casey: 日本語のテキスト\n[00:03] Zoë 🎙️: again"
    let ranges = TranscriptFormatter.lineRanges(forSpeaker: "Zoë 🎙️", in: transcript, otherSpeakerNames: ["Casey"])
    let text = transcript as NSString
    #expect(ranges.map(text.substring(with:)) == ["[00:01] Zoë 🎙️: café ☕️", "[00:03] Zoë 🎙️: again"])
    #expect(NSMaxRange(ranges[1]) == text.length)
}

@Test func speakerLinesOfEmptyInputAreEmpty() {
    #expect(TranscriptFormatter.speakerLineRanges(in: "", speakerNames: ["Robin"]) == ["Robin": []])
    #expect(TranscriptFormatter.speakerLineRanges(in: "[00:01] Robin: hi", speakerNames: [String]()).isEmpty)
    #expect(TranscriptFormatter.speakerLineRanges(in: "[00:01] : hi", speakerNames: [""]).isEmpty)
    #expect(TranscriptFormatter.lineRanges(forSpeaker: "Robin", in: "\n\n\n").isEmpty)
    #expect(TranscriptFormatter.lineRanges(forSpeaker: "Robin", in: "[00:01] Casey: hi").isEmpty)
}

@Test func speakerLinesMatchTheLinesARenameRewrites() {
    // Blank lines keep the non-timestamps from continuing a Robin line.
    let transcript = [
        "[00:01] Robin: kept",
        "[0:1] Robin: short timestamp",
        "[::] Robin: odd timestamp the rename pattern also accepts",
        "[00:0a] Robin: not a timestamp",
        "[] Robin: empty brackets",
        "(00:02) Robin: other brackets",
    ].joined(separator: "\n\n")
    let renamed = TranscriptFormatter.replacingSpeakerName(in: transcript, oldName: "Robin", newName: "Quinn")
    let renamedLines = Set(renamed.components(separatedBy: "\n").filter { $0.contains("Quinn") })
    let highlighted = lines(of: "Robin", in: transcript).map { $0.replacingOccurrences(of: "Robin", with: "Quinn") }
    #expect(Set(highlighted) == renamedLines)
    #expect(highlighted.count == 3)
}

@Test func speakerLinesScanALongTranscriptQuickly() {
    let names = (1...8).map { "Speaker \($0)" }
    let transcript = (0..<3_000).map { index in
        "[\(TranscriptFormatter.timestamp(TimeInterval(index * 2)))] \(names[index % names.count]): "
            + "synthetic words for a long meeting line number \(index)"
    }.joined(separator: "\n")
    #expect((transcript as NSString).length > 170_000)

    let clock = ContinuousClock()
    var result: [String: [NSRange]] = [:]
    let elapsed = clock.measure {
        result = TranscriptFormatter.speakerLineRanges(in: transcript, speakerNames: names)
    }
    #expect(result["Speaker 1"]?.count == 375)
    #expect(result.values.map(\.count).reduce(0, +) == 3_000)
    #expect(elapsed < .milliseconds(500))
}

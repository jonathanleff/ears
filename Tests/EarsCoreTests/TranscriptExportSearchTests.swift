import Foundation
import Testing
@testable import EarsCore

@Test func plainTextAndGoogleExportsPreserveEditedTextByteForByte() throws {
    // TS-53-1: Local text and Google payloads use the current edited transcript verbatim.
    let session = exportFixture()
    let editedText = "  Café planning\n\nMe: keep  spacing  ✅\n"
    let exporter = DefaultTranscriptExporter()

    let plain = try exporter.makePayload(format: .plainText, session: session, editedText: editedText)
    let google = try exporter.makePayload(format: .googleDoc, session: session, editedText: editedText)

    #expect(plain.data == Data(editedText.utf8))
    #expect(google.data == Data(editedText.utf8))
    let day = TranscriptFilename.isoDay(session.startedAt)
    #expect(plain.suggestedFilename == "\(day) Weekly sync.txt")
    #expect(google.suggestedFilename == "\(day) Weekly sync")
    #expect(plain.contentType == "text/plain; charset=utf-8")
}

@Test func markdownWrapsMetadataAroundUnchangedEditedBody() throws {
    // TS-53-2: Markdown is deterministic and does not reinterpret free-form edits.
    let session = exportFixture()
    let editedText = "[00:01] Me: Edited line\nSecond line"

    let payload = try DefaultTranscriptExporter().makePayload(
        format: .markdown,
        session: session,
        editedText: editedText
    )
    let markdown = try #require(String(data: payload.data, encoding: .utf8))

    #expect(markdown == """
    # Weekly sync

    - Started: 1970-01-01T00:00:00Z
    - Ended: 1970-01-01T00:01:00Z

    ## Transcript

    [00:01] Me: Edited line
    Second line
    """)
    #expect(payload.suggestedFilename == "\(TranscriptFilename.isoDay(session.startedAt)) Weekly sync.md")
}

@Test func structuredJSONIsVersionedAndContainsEditsAndUnchangedSegments() throws {
    // TS-53-3: Structured JSON preserves the source timeline alongside canonical edits.
    let session = exportFixture()
    let editedText = "Edited canonical text"

    let payload = try DefaultTranscriptExporter().makePayload(
        format: .structuredJSON,
        session: session,
        editedText: editedText
    )
    let repeatedPayload = try DefaultTranscriptExporter().makePayload(
        format: .structuredJSON,
        session: session,
        editedText: editedText
    )
    let document = try JSONDecoder.transcriptExportDecoder.decode(
        TranscriptExportDocument.self,
        from: payload.data
    )

    #expect(document.schemaVersion == 1)
    #expect(document.session.id == session.id)
    #expect(document.session.title == "Weekly sync")
    #expect(document.editedText == editedText)
    #expect(document.segments == session.segments)
    #expect(payload.suggestedFilename == "\(TranscriptFilename.isoDay(session.startedAt)) Weekly sync.json")
    #expect(payload.data == repeatedPayload.data)
}

@Test func exportsSupportEmptyUnicodeTranscriptsWithoutMutatingSourceSegments() throws {
    // TS-53-3a: Empty edits are valid and Unicode source metadata round-trips unchanged.
    var session = exportFixture()
    session.title = "Résumé ✅"
    session.segments[0].text = "原文 café"
    let exporter = DefaultTranscriptExporter()

    let plain = try exporter.makePayload(format: .plainText, session: session, editedText: "")
    let markdown = try exporter.makePayload(format: .markdown, session: session, editedText: "")
    let json = try exporter.makePayload(format: .structuredJSON, session: session, editedText: "")
    let document = try JSONDecoder.transcriptExportDecoder.decode(TranscriptExportDocument.self, from: json.data)

    #expect(plain.data.isEmpty)
    #expect(String(data: markdown.data, encoding: .utf8)?.hasSuffix("## Transcript\n\n") == true)
    #expect(document.editedText.isEmpty)
    #expect(document.session.startedAt == session.startedAt)
    #expect(document.session.endedAt == session.endedAt)
    #expect(document.segments == session.segments)
}

@Test func structuredJSONPreservesFractionalSessionDates() throws {
    // TS-53-3b: Versioned metadata must not silently round sub-second session dates.
    var session = exportFixture()
    session.startedAt = Date(timeIntervalSince1970: 0.123456789)
    session.endedAt = Date(timeIntervalSince1970: 60.987654321)

    let payload = try DefaultTranscriptExporter().makePayload(
        format: .structuredJSON,
        session: session,
        editedText: "Text"
    )
    let document = try JSONDecoder.transcriptExportDecoder.decode(
        TranscriptExportDocument.self,
        from: payload.data
    )

    #expect(document.session.startedAt == session.startedAt)
    #expect(document.session.endedAt == session.endedAt)
}

@Test func exportFilenameSanitizationRejectsPathSyntaxAndControlCharacters() throws {
    // TS-53-4: Suggested filenames cannot escape or confuse the save destination.
    var session = exportFixture()
    session.title = " ../Q3: Review/\u{0000} "

    let payload = try DefaultTranscriptExporter().makePayload(
        format: .plainText,
        session: session,
        editedText: "Text"
    )
    let googlePayload = try DefaultTranscriptExporter().makePayload(
        format: .googleDoc,
        session: session,
        editedText: "Text"
    )

    let day = TranscriptFilename.isoDay(session.startedAt)
    #expect(payload.suggestedFilename == "\(day) Q3- Review.txt")
    #expect(!payload.suggestedFilename.contains("/"))
    #expect(!payload.suggestedFilename.contains(".."))
    #expect(googlePayload.suggestedFilename == "\(day) ../Q3: Review/\u{0000}")
}

@Test func searchMatchesTitleBeforeEditedTextAndSegments() {
    // TS-53-5: Search uses title, edited text, then source segments as ordered match surfaces.
    let titleMatch = TranscriptSession(
        title: "Café roadmap",
        startedAt: Date(timeIntervalSince1970: 30),
        status: .ready,
        segments: [segment("segment needle")],
        userEdits: "body needle"
    )
    let bodyMatch = TranscriptSession(
        title: "Weekly sync",
        startedAt: Date(timeIntervalSince1970: 20),
        status: .ready,
        segments: [segment("segment café")],
        userEdits: "We discussed CAFE launch sequencing."
    )
    let segmentMatch = TranscriptSession(
        title: "Older meeting",
        startedAt: Date(timeIntervalSince1970: 10),
        status: .ready,
        segments: [segment("A café budget decision")]
    )

    let results = LocalSessionSearcher().search(query: "cafe", sessions: [segmentMatch, titleMatch, bodyMatch])

    #expect(results.map(\.sessionID) == [titleMatch.id, bodyMatch.id, segmentMatch.id])
    #expect(results.map(\.matchKind) == [.title, .editedText, .segment])
    #expect(results[0].titleMatch != nil)
    #expect(results[1].snippetMatch != nil)
    #expect(results[2].snippetMatch != nil)
}

@Test func searchProducesBoundedUsefulContextAndEmptyQueryRestoresHistory() {
    // TS-53-6: Search snippets stay compact and an empty query preserves newest-first history.
    let prefix = String(repeating: "before ", count: 30)
    let suffix = String(repeating: " after", count: 30)
    let newest = TranscriptSession(
        title: "Newest",
        startedAt: Date(timeIntervalSince1970: 20),
        status: .ready,
        userEdits: prefix + "NEEDLE" + suffix
    )
    let oldest = TranscriptSession(
        title: "Oldest",
        startedAt: Date(timeIntervalSince1970: 10),
        status: .ready,
        userEdits: "No match here"
    )
    let searcher = LocalSessionSearcher(snippetLength: 120)

    let matched = searcher.search(query: "needle", sessions: [oldest, newest])
    let restored = searcher.search(query: "   ", sessions: [oldest, newest])

    #expect(matched.count == 1)
    #expect(matched[0].snippet.count <= 122)
    #expect(matched[0].snippet.localizedCaseInsensitiveContains("needle"))
    #expect(matched[0].snippetMatch != nil)
    #expect(restored.map(\.sessionID) == [newest.id, oldest.id])
    #expect(restored.allSatisfy { $0.matchKind == .all })
    #expect(searcher.search(query: "absent phrase", sessions: [oldest, newest]).isEmpty)
}

private func exportFixture() -> TranscriptSession {
    TranscriptSession(
        id: UUID(uuidString: "11111111-1111-1111-1111-111111111111")!,
        title: "Weekly sync",
        startedAt: Date(timeIntervalSince1970: 0),
        endedAt: Date(timeIntervalSince1970: 60),
        status: .ready,
        segments: [
            TranscriptSegment(
                id: UUID(uuidString: "22222222-2222-2222-2222-222222222222")!,
                source: .me,
                startOffset: 1,
                endOffset: 2,
                text: "Original segment",
                isFinal: true
            ),
        ],
        userEdits: "Stored edit"
    )
}

private func segment(_ text: String) -> TranscriptSegment {
    TranscriptSegment(source: .others, startOffset: 1, endOffset: 2, text: text, isFinal: true)
}

private extension JSONDecoder {
    static var transcriptExportDecoder: JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        return decoder
    }
}

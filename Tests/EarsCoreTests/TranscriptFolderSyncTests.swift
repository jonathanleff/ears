import Foundation
import Testing
@testable import EarsCore

@Test func transcriptFolderSyncNamesCopyAfterDateAndTitle() throws {
    let root = try makeSyncFolder()
    defer { try? FileManager.default.removeItem(at: root) }
    var session = TranscriptSession(status: .ready)
    session.title = "Weekly / Review"
    session.endedAt = Date()

    let result = try TranscriptFolderSync().write(session: session, editedText: "Draft", to: root)

    let day = TranscriptFilename.isoDay(session.startedAt)
    #expect(result.filename == "\(day) Weekly - Review.md")
    #expect(result.url.lastPathComponent == result.filename)
    #expect(try String(contentsOf: result.url, encoding: .utf8).contains("Draft"))
}

@Test func transcriptFolderSyncRenamesExistingCopyWhenSessionIsRetitled() throws {
    // Renaming a transcript in the app moves its synced file instead of orphaning it.
    let root = try makeSyncFolder()
    defer { try? FileManager.default.removeItem(at: root) }
    var session = TranscriptSession(status: .ready)
    session.title = "Weekly sync"
    let sync = TranscriptFolderSync()

    let first = try sync.write(session: session, editedText: "First draft", to: root)
    session.title = "Weekly standup"
    let second = try sync.write(
        session: session,
        editedText: "Final draft",
        to: root,
        previousFilename: first.filename
    )

    let day = TranscriptFilename.isoDay(session.startedAt)
    #expect(second.filename == "\(day) Weekly standup.md")
    #expect(!FileManager.default.fileExists(atPath: first.url.path))
    #expect(try contentsOfFolder(root) == [second.filename])
    let contents = try String(contentsOf: second.url, encoding: .utf8)
    #expect(contents.contains("# Weekly standup"))
    #expect(contents.contains("Final draft"))
    #expect(!contents.contains("First draft"))
}

@Test func transcriptFolderSyncRewritesSameFileWhenTitleIsUnchanged() throws {
    let root = try makeSyncFolder()
    defer { try? FileManager.default.removeItem(at: root) }
    var session = TranscriptSession(status: .ready)
    session.title = "Weekly sync"
    let sync = TranscriptFolderSync()

    let first = try sync.write(session: session, editedText: "First draft", to: root)
    let second = try sync.write(
        session: session,
        editedText: "Edited draft",
        to: root,
        previousFilename: first.filename
    )

    #expect(first.url == second.url)
    #expect(try contentsOfFolder(root) == [first.filename])
    #expect(try String(contentsOf: second.url, encoding: .utf8).contains("Edited draft"))
}

@Test func transcriptFolderSyncKeepsSessionsWithMatchingTitlesInSeparateFiles() throws {
    let root = try makeSyncFolder()
    defer { try? FileManager.default.removeItem(at: root) }
    let startedAt = Date(timeIntervalSince1970: 1_700_000_000)
    var first = TranscriptSession(startedAt: startedAt, status: .ready)
    first.title = "Standup"
    var second = TranscriptSession(startedAt: startedAt, status: .ready)
    second.title = "Standup"
    let sync = TranscriptFolderSync()

    let firstResult = try sync.write(session: first, editedText: "First", to: root)
    let secondResult = try sync.write(
        session: second,
        editedText: "Second",
        to: root,
        reservedFilenames: [firstResult.filename]
    )

    let day = TranscriptFilename.isoDay(startedAt)
    #expect(firstResult.filename == "\(day) Standup.md")
    #expect(secondResult.filename == "\(day) Standup 2.md")
    #expect(try String(contentsOf: firstResult.url, encoding: .utf8).contains("First"))
    #expect(try String(contentsOf: secondResult.url, encoding: .utf8).contains("Second"))
}

@Test func transcriptFolderSyncMigratesLegacyIdentifierNamedCopies() throws {
    // Copies written before titles drove filenames are moved, not duplicated.
    let root = try makeSyncFolder()
    defer { try? FileManager.default.removeItem(at: root) }
    var session = TranscriptSession(status: .ready)
    session.title = "Weekly sync"
    let legacy = try #require(TranscriptFilename.legacySyncFilenames(for: session).last)
    try Data("legacy".utf8).write(to: root.appendingPathComponent(legacy))

    let result = try TranscriptFolderSync().write(session: session, editedText: "Draft", to: root)

    #expect(result.filename == "\(TranscriptFilename.isoDay(session.startedAt)) Weekly sync.md")
    #expect(try contentsOfFolder(root) == [result.filename])
}

@Test func transcriptFolderSyncWritesFreshCopyWhenRememberedFileIsGone() throws {
    let root = try makeSyncFolder()
    defer { try? FileManager.default.removeItem(at: root) }
    var session = TranscriptSession(status: .ready)
    session.title = "Weekly sync"

    let result = try TranscriptFolderSync().write(
        session: session,
        editedText: "Draft",
        to: root,
        previousFilename: "1999-01-01 Deleted by hand.md"
    )

    #expect(try contentsOfFolder(root) == [result.filename])
    #expect(try String(contentsOf: result.url, encoding: .utf8).contains("Draft"))
}

@Test func transcriptFolderSyncDoesNotRepeatDateAlreadyLeadingGeneratedTitle() throws {
    // Generated titles open with the session date; the filename must not stamp it twice.
    let root = try makeSyncFolder()
    defer { try? FileManager.default.removeItem(at: root) }
    var session = TranscriptSession(status: .ready)
    session.title = SessionTitleGenerator.generate(
        for: session,
        dateText: TranscriptFilename.isoMinute(session.startedAt)
    )

    let result = try TranscriptFolderSync().write(session: session, editedText: "Draft", to: root)

    let day = TranscriptFilename.isoDay(session.startedAt)
    #expect(result.filename.hasPrefix(day))
    #expect(!result.filename.dropFirst(day.count).contains(day))
}

@Test func transcriptFolderSyncRejectsMissingFolder() throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let session = TranscriptSession(status: .ready)

    #expect(throws: TranscriptFolderSyncError.folderUnavailable(folder.path)) {
        try TranscriptFolderSync().write(session: session, editedText: "Text", to: folder)
    }
}

private func makeSyncFolder() throws -> URL {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    return root
}

private func contentsOfFolder(_ url: URL) throws -> [String] {
    try FileManager.default.contentsOfDirectory(atPath: url.path).sorted()
}

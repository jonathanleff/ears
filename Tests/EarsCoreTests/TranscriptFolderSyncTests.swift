import Foundation
import Testing
@testable import EarsCore

@Test func transcriptFolderSyncWritesStableMarkdownCopy() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    var session = TranscriptSession(status: .ready)
    session.title = "Weekly / Review"
    session.endedAt = Date()
    let sync = TranscriptFolderSync()

    let firstURL = try sync.write(session: session, editedText: "First draft", to: root)
    session.title = "Renamed Review"
    let secondURL = try sync.write(session: session, editedText: "Final draft", to: root)

    #expect(firstURL == secondURL)
    #expect(firstURL.lastPathComponent == "Transcript [\(session.id.uuidString.lowercased())].md")
    #expect(firstURL.pathExtension == "md")
    let contents = try String(contentsOf: firstURL, encoding: .utf8)
    #expect(contents.contains("# Renamed Review"))
    #expect(contents.contains("Final draft"))
    #expect(!contents.contains("First draft"))
}

@Test func transcriptFolderSyncRejectsMissingFolder() throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let session = TranscriptSession(status: .ready)

    #expect(throws: TranscriptFolderSyncError.folderUnavailable(folder.path)) {
        try TranscriptFolderSync().write(session: session, editedText: "Text", to: folder)
    }
}

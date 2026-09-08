import AppKit
import Foundation
import Testing
@testable import Ears

@MainActor
@Test func fallbackRestoresAllPasteboardTypesAndItems() async throws {
    let pasteboard = NSPasteboard.withUniqueName()
    defer { pasteboard.releaseGlobally() }
    let first = NSPasteboardItem()
    first.setString("original", forType: .string)
    first.setData(Data([1, 2, 3]), forType: .rtf)
    let second = NSPasteboardItem()
    second.setString("second", forType: .string)
    pasteboard.writeObjects([first, second])
    var posted = false
    let restoration = try TextInsertionService.pasteWithClipboardFallback(
        "transcript", pasteboard: pasteboard, hasAccessibilityPermission: true,
        restoreDelay: .milliseconds(10), postPaste: { posted = true }
    )
    #expect(posted)
    #expect(pasteboard.string(forType: .string) == "transcript")
    await restoration.value
    #expect(pasteboard.pasteboardItems?.count == 2)
    #expect(pasteboard.pasteboardItems?[0].data(forType: .rtf) == Data([1, 2, 3]))
    #expect(pasteboard.pasteboardItems?[0].string(forType: .string) == "original")
    #expect(pasteboard.pasteboardItems?[1].string(forType: .string) == "second")
}

@MainActor
@Test func fallbackDoesNotOverwriteNewerClipboardChanges() async throws {
    let pasteboard = NSPasteboard.withUniqueName()
    defer { pasteboard.releaseGlobally() }
    pasteboard.setString("original", forType: .string)
    let restoration = try TextInsertionService.pasteWithClipboardFallback(
        "transcript", pasteboard: pasteboard, hasAccessibilityPermission: true,
        restoreDelay: .milliseconds(10), postPaste: {}
    )
    pasteboard.clearContents()
    pasteboard.setString("new user copy", forType: .string)
    await restoration.value
    #expect(pasteboard.string(forType: .string) == "new user copy")
}

@MainActor
@Test func deniedInsertionPermissionLeavesClipboardAndExplainsRemedy() throws {
    let pasteboard = NSPasteboard.withUniqueName()
    defer { pasteboard.releaseGlobally() }
    pasteboard.setString("original", forType: .string)
    let changeCount = pasteboard.changeCount
    do {
        try TextInsertionService.pasteWithClipboardFallback(
            "transcript", pasteboard: pasteboard, hasAccessibilityPermission: false,
            postPaste: { Issue.record("Paste must not be posted without permission") }
        )
        Issue.record("Expected an actionable permission error")
    } catch {
        #expect(error.localizedDescription.contains("Accessibility"))
        #expect(error.localizedDescription.contains("Copy"))
    }
    #expect(pasteboard.changeCount == changeCount)
}

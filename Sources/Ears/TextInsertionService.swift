import AppKit
import ApplicationServices
import Foundation

@MainActor
final class FrontmostApplicationTracker {
    private(set) var target: NSRunningApplication?

    init() {
        NSWorkspace.shared.notificationCenter.addObserver(
            self,
            selector: #selector(applicationDidActivate(_:)),
            name: NSWorkspace.didActivateApplicationNotification,
            object: nil
        )
    }

    @objc private func applicationDidActivate(_ notification: Notification) {
        guard let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
              app.bundleIdentifier != Bundle.main.bundleIdentifier else { return }
        target = app
    }
}

@MainActor
enum TextInsertionService {
    static func insert(_ text: String, into application: NSRunningApplication?) async throws {
        guard !text.isEmpty else { return }
        guard let application else { throw insertionError("No previous application is available.") }
        application.activate()
        try await Task.sleep(for: .milliseconds(250))

        if PermissionManager.hasAccessibilityPermission, setFocusedValue(text, pid: application.processIdentifier) {
            return
        }
        try pasteWithClipboardFallback(text)
    }

    private static func setFocusedValue(_ text: String, pid: pid_t) -> Bool {
        let app = AXUIElementCreateApplication(pid)
        var focused: CFTypeRef?
        guard AXUIElementCopyAttributeValue(app, kAXFocusedUIElementAttribute as CFString, &focused) == .success,
              let focused else { return false }
        return AXUIElementSetAttributeValue(focused as! AXUIElement, kAXSelectedTextAttribute as CFString, text as CFTypeRef) == .success
    }

    private static func pasteWithClipboardFallback(_ text: String) throws {
        let pasteboard = NSPasteboard.general
        let previous = pasteboard.pasteboardItems?.compactMap { $0.copy() as? NSPasteboardItem } ?? []
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)

        guard let source = CGEventSource(stateID: .hidSystemState),
              let down = CGEvent(keyboardEventSource: source, virtualKey: 9, keyDown: true),
              let up = CGEvent(keyboardEventSource: source, virtualKey: 9, keyDown: false) else {
            throw insertionError("Could not create a paste keyboard event. The transcript remains copied.")
        }
        down.flags = .maskCommand
        up.flags = .maskCommand
        down.post(tap: .cghidEventTap)
        up.post(tap: .cghidEventTap)

        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(750))
            pasteboard.clearContents()
            if !previous.isEmpty { pasteboard.writeObjects(previous) }
        }
    }

    private static func insertionError(_ message: String) -> NSError {
        NSError(domain: "Ears.TextInsertion", code: 1, userInfo: [NSLocalizedDescriptionKey: message])
    }
}

import AppKit
import ApplicationServices
import EarsCore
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

    var suggestedDestination: InsertionDestination? {
        target.flatMap(destination(for:))
    }

    var availableDestinations: [InsertionDestination] {
        InsertionDestinationCatalog.eligibleDestinations(
            from: NSWorkspace.shared.runningApplications.map(descriptor(for:)),
            ownBundleIdentifier: Bundle.main.bundleIdentifier
        )
    }

    func application(for destination: InsertionDestination) -> NSRunningApplication? {
        guard let application = NSRunningApplication(processIdentifier: destination.processIdentifier),
              InsertionDestinationCatalog.isValid(destination, for: descriptor(for: application)) else {
            return nil
        }
        return application
    }

    private func destination(for application: NSRunningApplication) -> InsertionDestination? {
        InsertionDestinationCatalog.eligibleDestinations(
            from: [descriptor(for: application)],
            ownBundleIdentifier: Bundle.main.bundleIdentifier
        ).first
    }

    private func descriptor(for application: NSRunningApplication) -> RunningApplicationDescriptor {
        RunningApplicationDescriptor(
            processIdentifier: application.processIdentifier,
            bundleIdentifier: application.bundleIdentifier,
            name: application.localizedName,
            isRegular: application.activationPolicy == .regular,
            isTerminated: application.isTerminated
        )
    }
}

@MainActor
enum TextInsertionService {
    static func insert(
        _ text: String,
        into destination: InsertionDestination,
        using tracker: FrontmostApplicationTracker
    ) async throws {
        guard !text.isEmpty else { return }
        guard let application = tracker.application(for: destination) else {
            throw insertionError("\(destination.name) is no longer available. Choose another destination.")
        }
        application.activate()
        try await Task.sleep(for: .milliseconds(250))

        if PermissionManager.hasAccessibilityPermission, setFocusedValue(text, pid: application.processIdentifier) {
            return
        }
        guard tracker.application(for: destination) != nil,
              let frontmost = NSWorkspace.shared.frontmostApplication,
              frontmost.processIdentifier == destination.processIdentifier,
              frontmost.bundleIdentifier == destination.bundleIdentifier else {
            throw insertionError("\(destination.name) is no longer the active destination. The transcript remains copied.")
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

    @discardableResult
    static func pasteWithClipboardFallback(
        _ text: String,
        pasteboard: NSPasteboard = .general,
        hasAccessibilityPermission: Bool = PermissionManager.hasAccessibilityPermission,
        restoreDelay: Duration = .milliseconds(750),
        postPaste: @MainActor () throws -> Void = postPasteEvent
    ) throws -> Task<Void, Never> {
        guard hasAccessibilityPermission else {
            throw insertionError("Enable Ears in System Settings → Privacy & Security → Accessibility, then retry insertion. You can also use Copy and paste manually.")
        }
        let previous = ClipboardSnapshot(pasteboard: pasteboard)
        pasteboard.clearContents()
        guard pasteboard.setString(text, forType: .string) else {
            previous.restore(to: pasteboard, ifUnchanged: pasteboard.changeCount)
            throw insertionError("Could not copy the transcript for insertion.")
        }
        let stagedChangeCount = pasteboard.changeCount
        try postPaste()
        return Task { @MainActor in
            try? await Task.sleep(for: restoreDelay)
            previous.restore(to: pasteboard, ifUnchanged: stagedChangeCount)
        }
    }

    static func postPasteEvent() throws {
        guard let source = CGEventSource(stateID: .hidSystemState),
              let down = CGEvent(keyboardEventSource: source, virtualKey: 9, keyDown: true),
              let up = CGEvent(keyboardEventSource: source, virtualKey: 9, keyDown: false) else {
            throw insertionError("Could not create a paste keyboard event. The transcript remains copied.")
        }
        down.flags = .maskCommand
        up.flags = .maskCommand
        down.post(tap: .cghidEventTap)
        up.post(tap: .cghidEventTap)
    }

    private static func insertionError(_ message: String) -> NSError {
        NSError(domain: "Ears.TextInsertion", code: 1, userInfo: [NSLocalizedDescriptionKey: message])
    }
}

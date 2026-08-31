import AppKit
import AVFoundation
import ApplicationServices
import Foundation

@MainActor
enum PermissionManager {
    static let systemAudioRecordingSettingsURL = URL(
        string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AudioCapture"
    )!

    static var hasMicrophonePermission: Bool {
        AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
    }

    static func requestMicrophonePermission() async -> Bool {
        await AVCaptureDevice.requestAccess(for: .audio)
    }

    static var hasAccessibilityPermission: Bool { AXIsProcessTrusted() }

    @discardableResult
    static func requestAccessibilityPermission() -> Bool {
        let options = ["AXTrustedCheckOptionPrompt": true] as CFDictionary
        return AXIsProcessTrustedWithOptions(options)
    }

    static func openSystemAudioRecordingSettings() {
        NSWorkspace.shared.open(systemAudioRecordingSettingsURL)
    }
}

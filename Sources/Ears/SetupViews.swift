import AppKit
import SwiftUI

/// Shared by the first-run screen and Settings so installation always describes
/// the actual work, including verification after byte-download progress finishes.
struct ModelSetupView: View {
    @ObservedObject var model: AppModel

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if let stage = model.modelSetupStage {
                if stage.showsDownloadFraction, let progress = model.modelProgress {
                    ProgressView(value: progress) { Text(stage.title) }
                } else {
                    HStack(spacing: 10) {
                        ProgressView().controlSize(.small)
                        Text(stage.title)
                    }
                }
                Text("Keep Ears open while setup finishes. This can take a few minutes.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else if model.modelsInstalled {
                Label("Models ready", systemImage: "checkmark.circle.fill")
                    .foregroundStyle(.green)
                Button("Verify or Repair Models…") { model.downloadModel() }
                    .disabled(!model.canStart || !model.finalizingSessions.isEmpty)
                    .help("Download any missing files and verify the installed models.")
            } else {
                Text("Download about 1 GB of models once to transcribe audio and identify speakers on this Mac.")
                Button("Download Models") { model.downloadModel() }
                    .buttonStyle(.borderedProminent)
                    .disabled(!model.canStart || !model.finalizingSessions.isEmpty)
                if case let .modelUnavailable(message) = model.state,
                   model.statusMessage == "Model download failed" {
                    Label(message, systemImage: "exclamationmark.triangle")
                        .font(.caption)
                        .foregroundStyle(.red)
                        .textSelection(.enabled)
                }
            }
            Text("After setup, transcription works offline. Recording audio stays on this Mac.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .accessibilityElement(children: .contain)
    }
}

struct RecordingPermissionsView: View {
    @ObservedObject var model: AppModel

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 4) {
                LabeledContent("Microphone", value: model.microphonePermissionGranted ? "Allowed" : "Access needed")
                Text("Records your voice and people near your Mac.")
                    .font(.caption).foregroundStyle(.secondary)
                if !model.microphonePermissionGranted {
                    Button(PermissionManager.microphonePermissionDenied ? "Open Microphone Settings…" : "Allow Microphone…") {
                        model.requestMicrophonePermission()
                    }
                }
            }
            VStack(alignment: .leading, spacing: 4) {
                Text("System Audio Recording")
                Text("Records audio from your meeting app, not your screen. macOS requests access when you first start recording.")
                    .font(.caption).foregroundStyle(.secondary)
                Text("If Ears isn’t listed in System Settings, click + and choose Ears from Applications.")
                    .font(.caption).foregroundStyle(.secondary)
                Button("Open System Audio Settings…") {
                    PermissionManager.openSystemAudioRecordingSettings()
                }
            }
        }
        .onAppear { model.refreshRecordingPermissions() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            model.refreshRecordingPermissions()
        }
    }
}

struct RecordingSetupView: View {
    @ObservedObject var model: AppModel

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 24) {
                VStack(alignment: .leading, spacing: 6) {
                    Label("Set up Ears", systemImage: "waveform")
                        .font(.title2.weight(.semibold))
                    Text("A few steps before your first recording.")
                        .foregroundStyle(.secondary)
                }
                VStack(alignment: .leading, spacing: 10) {
                    Text("1. Prepare local transcription").font(.headline)
                    ModelSetupView(model: model)
                }
                Divider()
                VStack(alignment: .leading, spacing: 10) {
                    Text("2. Allow recording").font(.headline)
                    RecordingPermissionsView(model: model)
                }
                Divider()
                VStack(alignment: .leading, spacing: 6) {
                    Text("3. Try a short recording").font(.headline)
                    Text("Once the models and microphone are ready, use Start to record a short call. Check that both input meters respond, then stop and review the transcript.")
                        .foregroundStyle(.secondary)
                }
            }
            .frame(maxWidth: 460, alignment: .leading)
            .padding(28)
            .frame(maxWidth: .infinity)
        }
    }
}

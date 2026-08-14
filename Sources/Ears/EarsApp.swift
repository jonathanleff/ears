import AppKit
import EarsCore
import SwiftUI

@main
struct EarsApp: App {
    @StateObject private var model = AppModel()

    var body: some Scene {
        MenuBarExtra {
            MenuContent(model: model)
        } label: {
            Image(systemName: model.isRecording ? "waveform.circle.fill" : "waveform.circle")
        }

        Window("Ears", id: "transcript") {
            MainWindow(model: model)
                .frame(minWidth: 720, minHeight: 540)
        }
        .defaultSize(width: 860, height: 680)

        Settings {
            SettingsView(model: model)
                .frame(width: 520, height: 390)
        }
    }
}

private struct MenuContent: View {
    @ObservedObject var model: AppModel
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Button(model.isRecording ? "Stop Recording" : "Start Recording") {
            model.toggleRecording()
            openWindow(id: "transcript")
        }
        .keyboardShortcut("r", modifiers: [.command, .option])
        .disabled(!model.isRecording && !model.canStart)

        Button("Show Transcript") { openWindow(id: "transcript") }
        Divider()
        Text(model.statusMessage)
        if model.isRecording {
            Text(TranscriptFormatter.timestamp(model.elapsed))
        }
        Divider()
        SettingsLink { Text("Settings…") }
        Button("Quit Ears") { NSApplication.shared.terminate(nil) }
            .keyboardShortcut("q")
    }
}

private struct MainWindow: View {
    @ObservedObject var model: AppModel

    var body: some View {
        NavigationSplitView {
            List(selection: Binding<UUID?>(
                get: { model.currentSession?.id },
                set: { id in
                    if let session = model.history.first(where: { $0.id == id }) { model.selectHistory(session) }
                }
            )) {
                Section("History") {
                    ForEach(model.history) { session in
                        VStack(alignment: .leading) {
                            Text(session.startedAt.formatted(date: .abbreviated, time: .shortened))
                            Text("\(session.segments.count) segments")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        .tag(session.id)
                    }
                }
                if !model.recoveries.isEmpty {
                    Section("Interrupted") {
                        ForEach(model.recoveries, id: \.session.id) { record in
                            VStack(alignment: .leading, spacing: 6) {
                                Text(record.session.startedAt.formatted(date: .abbreviated, time: .shortened))
                                HStack {
                                    Button("Recover") { model.recover(record) }
                                    Button("Delete", role: .destructive) { model.deleteRecovery(record) }
                                }
                                .buttonStyle(.borderless)
                            }
                        }
                    }
                }
            }
            .navigationSplitViewColumnWidth(min: 210, ideal: 240)
        } detail: {
            VStack(spacing: 0) {
                statusBar
                Divider()
                transcriptContent
                Divider()
                actionBar
            }
        }
    }

    private var statusBar: some View {
        HStack {
            Circle()
                .fill(model.isRecording ? .red : statusColor)
                .frame(width: 10, height: 10)
            Text(model.state.label).font(.headline)
            if model.isRecording {
                Text(TranscriptFormatter.timestamp(model.elapsed)).monospacedDigit()
            }
            Spacer()
            Text(model.statusMessage).foregroundStyle(.secondary).lineLimit(1)
            Button(model.isRecording ? "Stop" : "Start") { model.toggleRecording() }
                .buttonStyle(.borderedProminent)
                .tint(model.isRecording ? .red : .accentColor)
                .disabled(!model.isRecording && !model.canStart)
        }
        .padding()
    }

    @ViewBuilder
    private var transcriptContent: some View {
        if model.state == .ready {
            TextEditor(text: $model.editedTranscript)
                .font(.body.monospaced())
                .padding(8)
                .onChange(of: model.editedTranscript) { _, _ in model.saveEdits() }
        } else if model.visibleSegments.isEmpty {
            ContentUnavailableView(
                model.isRecording ? "Listening" : "No Transcript Selected",
                systemImage: model.isRecording ? "waveform" : "text.bubble",
                description: Text(model.isRecording ? "Speech will appear here as it stabilizes." : "Start a recording or choose a saved transcript.")
            )
        } else {
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 12) {
                        ForEach(model.visibleSegments) { segment in
                            HStack(alignment: .top, spacing: 12) {
                                Text(TranscriptFormatter.timestamp(segment.startOffset))
                                    .foregroundStyle(.secondary)
                                    .monospacedDigit()
                                Text(segment.source.displayName).fontWeight(.semibold).frame(width: 54, alignment: .leading)
                                Text(segment.text).foregroundStyle(segment.isFinal ? .primary : .tertiary)
                                Spacer()
                            }
                            .id(segment.id)
                        }
                    }
                    .padding()
                }
                .onChange(of: model.visibleSegments.count) { _, _ in
                    if let id = model.visibleSegments.last?.id { proxy.scrollTo(id, anchor: .bottom) }
                }
            }
        }
    }

    private var actionBar: some View {
        HStack {
            if case let .failed(message) = model.state {
                Text(message).foregroundStyle(.red).lineLimit(2)
            } else if case let .permissionRequired(message) = model.state {
                Text(message).foregroundStyle(.orange).lineLimit(2)
                Button("Open Permissions") { model.requestPermissions() }
            } else if case let .modelUnavailable(message) = model.state {
                Text(message).foregroundStyle(.orange).lineLimit(2)
                Button("Download Model") { model.downloadModel() }
            }
            Spacer()
            Button("Copy") { model.copyTranscript() }.disabled(!model.canInsert)
            Button("Insert into \(model.targetApplicationName)") { model.insertTranscript() }
                .buttonStyle(.borderedProminent)
                .disabled(!model.canInsert)
        }
        .padding()
    }

    private var statusColor: Color {
        switch model.state {
        case .ready: .green
        case .preparing, .finalizing: .orange
        case .failed, .permissionRequired, .modelUnavailable: .red
        default: .secondary
        }
    }
}

private struct SettingsView: View {
    @ObservedObject var model: AppModel

    var body: some View {
        Form {
            Section("Local model") {
                Text(LocalTranscriptionService.modelName).font(.body.monospaced())
                if let progress = model.modelProgress {
                    ProgressView(value: progress) { Text("Downloading…") }
                } else {
                    Button("Download and Verify Model") { model.downloadModel() }
                }
                Text("Once installed, transcription runs offline.").foregroundStyle(.secondary)
            }
            Section("Permissions") {
                LabeledContent("Microphone", value: PermissionManager.hasMicrophonePermission ? "Granted" : "Required")
                LabeledContent("Accessibility", value: PermissionManager.hasAccessibilityPermission ? "Granted" : "Required")
                Button("Request Required Permissions") { model.requestPermissions() }
                Text("Screen & System Audio Recording permission is checked by macOS when capture starts.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section("Shortcut") {
                LabeledContent("Start / Stop", value: "⌥⌘R")
            }
        }
        .formStyle(.grouped)
        .padding()
    }
}

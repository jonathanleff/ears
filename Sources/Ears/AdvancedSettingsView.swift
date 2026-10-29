import SwiftUI
import EarsCore

/// Less common analysis and troubleshooting controls, collapsed by default.
struct AdvancedSettingsView: View {
    @ObservedObject var model: AppModel
    @State private var isExpanded = false

    var body: some View {
        Section {
            DisclosureGroup("Advanced", isExpanded: $isExpanded) {
                VStack(alignment: .leading, spacing: 18) {
                    VStack(alignment: .leading, spacing: 10) {
                        Text("Speaker analysis").font(.headline)
                        Picker("Speaker analysis engine", selection: $model.preferredDiarizationEngine) {
                            ForEach(DiarizationEngine.allCases, id: \.self) { engine in
                                Text(engine.displayName).tag(engine)
                            }
                        }
                        .disabled(model.modelProgress != nil)
                        Text("Sortformer hybrid is recommended for meetings. Ears automatically uses Standard VBx if Sortformer cannot analyze a recording. Changes apply to future recordings.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        Text("Speaker labels can be shown or hidden for each finished transcript without rerunning inference. Transcript body edits are preserved.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    }
                    Divider()
                    VStack(alignment: .leading, spacing: 10) {
                        Text("Diagnostics").font(.headline)
                        Toggle("Save local transcription diagnostics", isOn: $model.diagnosticsEnabled)
                        Text("When enabled, Ears saves candidate text, confidence metrics, channel, and processing latency beside the session. This setting does not retain audio.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        Text("~/Library/Application Support/Ears/Sessions/*.diagnostics.json")
                        .font(.caption.monospaced())
                        .textSelection(.enabled)
                        Toggle("Retain all captured audio", isOn: $model.retainAllCapturedAudio)
                        Text("Keeps both the microphone and the system audio track for every session, which may contain sensitive speech. Keeping both lets you re-analyze a session later. Audio stays until you delete the session. Nothing is uploaded.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        Text("~/Library/Application Support/Ears/Sessions/*.diarization.caf\n~/Library/Application Support/Ears/Sessions/*.microphone.caf\n~/Library/Application Support/Ears/Sessions/*.diarization.json")
                        .font(.caption.monospaced())
                        .textSelection(.enabled)
                    }
                }
                .padding(.vertical, 8)
            }
        }
    }
}

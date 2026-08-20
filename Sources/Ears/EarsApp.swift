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
                .onOpenURL { model.handleGoogleSignInURL($0) }
        }
        .defaultSize(width: 860, height: 680)

        Settings {
            SettingsView(model: model)
                .frame(width: 540, height: 560)
                .onOpenURL { model.handleGoogleSignInURL($0) }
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
    @State private var selection: Set<SidebarItemID> = []
    @State private var deletionRequest: DeletionRequest?
    @State private var renameRequest: RenameRequest?
    @State private var speakerRenameRequest: SpeakerRenameRequest?
    @State private var insertionRequest: InsertionRequest?

    var body: some View {
        NavigationSplitView {
            VStack(spacing: 0) {
                List(selection: $selection) {
                    Section("History") {
                        if model.searchResults.isEmpty {
                            Text(model.searchQuery.isEmpty ? "No saved transcripts" : "No matching transcripts")
                                .font(.callout)
                                .foregroundStyle(.secondary)
                        } else {
                            ForEach(model.searchResults) { result in
                                if let session = model.history.first(where: { $0.id == result.sessionID }) {
                                    VStack(alignment: .leading, spacing: 3) {
                                        highlightedText(result.title, range: result.titleMatch)
                                            .lineLimit(2)
                                        if model.searchQuery.isEmpty {
                                            Text("\(session.startedAt.formatted(date: .abbreviated, time: .shortened)) · \(session.segments.count) segments")
                                                .font(.caption)
                                                .foregroundStyle(.secondary)
                                        } else {
                                            highlightedText(result.snippet, range: result.snippetMatch)
                                                .font(.caption)
                                                .foregroundStyle(.secondary)
                                                .lineLimit(3)
                                        }
                                    }
                                    .tag(SidebarItemID.session(session.id))
                                    .contextMenu {
                                        Button("Rename…") { renameRequest = RenameRequest(session: session) }
                                            .disabled(!model.canSelectHistory)
                                        Divider()
                                        Button("Delete…", role: .destructive) {
                                            deletionRequest = DeletionRequest(sessionIDs: [session.id], recoveryIDs: [])
                                        }
                                        .disabled(!model.canSelectHistory)
                                    }
                                }
                            }
                        }
                    }

                    if model.searchQuery.isEmpty, !model.recoveries.isEmpty {
                        Section("Interrupted") {
                            ForEach(model.recoveries, id: \.session.id) { record in
                                VStack(alignment: .leading, spacing: 5) {
                                    Text(model.title(for: record.session)).lineLimit(2)
                                    recoveryState(for: record)
                                    TimelineView(.periodic(from: .now, by: 60)) { context in
                                        Text("Audio updated \(relativeAge(record.updatedAt, relativeTo: context.date))")
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                    }
                                    Text("Expires \(record.expiresAt.formatted(date: .abbreviated, time: .shortened))")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                    if let reason = record.failureReason, !reason.isEmpty {
                                        Text(reason)
                                            .font(.caption)
                                            .foregroundStyle(.red)
                                            .lineLimit(3)
                                    }
                                    Button(model.isRecovering(record) ? "Recovering…" : "Recover") {
                                        model.recover(record)
                                    }
                                    .buttonStyle(.borderless)
                                    .disabled(!model.canRecover(record))
                                }
                                .tag(SidebarItemID.recovery(record.session.id))
                                .contextMenu {
                                    Button("Recover") { model.recover(record) }
                                        .disabled(!model.canRecover(record))
                                    Divider()
                                    Button("Delete Temporary Audio…", role: .destructive) {
                                        deletionRequest = DeletionRequest(sessionIDs: [], recoveryIDs: [record.session.id])
                                    }
                                    .disabled(model.isRecovering(record) || model.isDeleting(record))
                                }
                            }
                        }
                    }
                }
                .searchable(text: $model.searchQuery, placement: .sidebar, prompt: "Search transcripts")
                .onChange(of: model.searchQuery) { _, _ in
                    pruneSelectionToVisibleItems()
                }
                .onChange(of: model.searchResults.map(\.sessionID)) { _, _ in
                    pruneSelectionToVisibleItems()
                }
                .onChange(of: model.recoveries.map(\.session.id)) { _, _ in
                    pruneSelectionToVisibleItems()
                }
                .onChange(of: selection) { _, newSelection in
                    let historySelections = Set(newSelection.filter { item in
                        if case .session = item { return true }
                        return false
                    })
                    guard model.canSelectHistory else {
                        selection.subtract(historySelections)
                        return
                    }
                    guard newSelection.count == 1,
                          case let .session(id) = newSelection.first,
                          let session = model.history.first(where: { $0.id == id }) else { return }
                    model.selectHistory(session)
                }
                .onChange(of: model.state) { _, _ in
                    guard !model.canSelectHistory else { return }
                    selection = Set(selection.filter { item in
                        if case .session = item { return false }
                        return true
                    })
                }

                Divider()
                sidebarActions
            }
            .navigationSplitViewColumnWidth(min: 210, ideal: 240)
        } detail: {
            VStack(spacing: 0) {
                statusBar
                if model.isRecording {
                    inputMeters
                }
                Divider()
                transcriptContent
                Divider()
                actionBar
            }
        }
        .alert("Delete selected items?", isPresented: Binding(
            get: { deletionRequest != nil },
            set: { if !$0 { deletionRequest = nil } }
        ), presenting: deletionRequest) { request in
            Button("Delete", role: .destructive) {
                if model.delete(sessionIDs: request.sessionIDs, recoveryIDs: request.recoveryIDs) {
                    selection.subtract(request.sidebarIDs)
                }
                deletionRequest = nil
            }
            Button("Cancel", role: .cancel) { deletionRequest = nil }
        } message: { request in
            Text(request.summary.confirmationMessage)
        }
        .sheet(item: $renameRequest) { request in
            RenameSessionSheet(session: request.session, currentTitle: model.title(for: request.session)) { title in
                model.renameSession(request.session, to: title)
            }
        }
        .sheet(item: $speakerRenameRequest) { request in
            RenameSpeakerSheet(request: request) { name in
                model.renameSpeaker(request.speakerID, to: name)
            }
        }
        .sheet(item: $insertionRequest) { request in
            InsertionDestinationSheet(request: request) { destination in
                model.insertTranscript(into: destination)
            }
        }
    }

    @ViewBuilder
    private var sidebarActions: some View {
        HStack {
            if let session = singleSelectedSession {
                Button("Rename") { renameRequest = RenameRequest(session: session) }
            } else if let recovery = singleSelectedRecovery {
                Button("Recover") { model.recover(recovery) }
                    .disabled(!model.canRecover(recovery))
            }
            Spacer()
            Button(role: .destructive) {
                deletionRequest = DeletionRequest(sessionIDs: selectedSessionIDs, recoveryIDs: selectedRecoveryIDs)
            } label: {
                Label("Delete", systemImage: "trash")
            }
            .disabled(selection.isEmpty || selectionContainsActiveRecovery || selectionContainsDeletingRecovery)
        }
        .padding(8)
    }

    @ViewBuilder
    private func recoveryState(for record: RecoveryRecord) -> some View {
        if model.isRecovering(record) {
            HStack(spacing: 5) {
                ProgressView().controlSize(.small)
                Text("Recovering")
            }
            .font(.caption)
        } else if !record.isMicrophoneCaptureComplete {
            Label("Microphone capture was incomplete", systemImage: "exclamationmark.triangle.fill")
                .font(.caption)
                .foregroundStyle(.orange)
        } else if record.failureReason != nil {
            Label("Recovery failed — ready to retry", systemImage: "exclamationmark.triangle.fill")
                .font(.caption)
                .foregroundStyle(.orange)
        } else {
            Label("Available to recover", systemImage: "arrow.clockwise.circle")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    private var selectedSessionIDs: Set<UUID> {
        Set(selection.compactMap { item in
            guard case let .session(id) = item else { return nil }
            return id
        })
    }

    private var selectedRecoveryIDs: Set<UUID> {
        Set(selection.compactMap { item in
            guard case let .recovery(id) = item else { return nil }
            return id
        })
    }

    private var singleSelectedSession: TranscriptSession? {
        guard selection.count == 1, let id = selectedSessionIDs.first else { return nil }
        return model.history.first { $0.id == id }
    }

    private var singleSelectedRecovery: RecoveryRecord? {
        guard selection.count == 1, let id = selectedRecoveryIDs.first else { return nil }
        return model.recoveries.first { $0.session.id == id }
    }

    private var selectionContainsActiveRecovery: Bool {
        guard let recoveringSessionID = model.recoveringSessionID else { return false }
        return selectedRecoveryIDs.contains(recoveringSessionID)
    }

    private var selectionContainsDeletingRecovery: Bool {
        !selectedRecoveryIDs.isDisjoint(with: model.recoveryOperations.deletingRecoveryIDs)
    }

    private func relativeAge(_ date: Date, relativeTo now: Date) -> String {
        let formatter = RelativeDateTimeFormatter()
        formatter.unitsStyle = .full
        return formatter.localizedString(for: date, relativeTo: now)
    }

    private func pruneSelectionToVisibleItems() {
        let visibleSessionIDs = Set(model.searchResults.map(\.sessionID))
        let visibleRecoveryIDs = model.searchQuery.isEmpty
            ? Set(model.recoveries.map(\.session.id))
            : []
        selection = Set(selection.filter { item in
            switch item {
            case let .session(id): visibleSessionIDs.contains(id)
            case let .recovery(id): visibleRecoveryIDs.contains(id)
            }
        })
    }

    private func highlightedText(_ text: String, range: TextMatchRange?) -> Text {
        guard let range,
              range.start >= 0,
              range.length > 0,
              range.start + range.length <= text.count else { return Text(text) }
        let start = text.index(text.startIndex, offsetBy: range.start)
        let end = text.index(start, offsetBy: range.length)
        return Text(String(text[..<start]))
            + Text(String(text[start..<end])).bold().foregroundColor(.accentColor)
            + Text(String(text[end...]))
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

    private var inputMeters: some View {
        HStack(spacing: 20) {
            inputMeter(for: .me)
            inputMeter(for: .others)
            Spacer()
            Text("Input levels")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .padding(.horizontal)
        .padding(.bottom, 10)
    }

    private func inputMeter(for source: AudioSource) -> some View {
        let level = Double(model.inputLevels[source] ?? 0)
        return HStack(spacing: 8) {
            Text(source.displayName)
                .font(.caption.weight(.semibold))
                .frame(width: 46, alignment: .leading)
            ProgressView(value: level, total: 1)
                .progressViewStyle(.linear)
                .frame(width: 110)
                .accessibilityLabel("\(source.displayName) input level")
                .accessibilityValue("\(Int(level * 100)) percent")
        }
    }

    @ViewBuilder
    private var transcriptContent: some View {
        if model.state == .ready {
            VStack(spacing: 0) {
                if !speakerIDs.isEmpty {
                    ScrollView(.horizontal) {
                        HStack(spacing: 8) {
                            Toggle("Speaker labels", isOn: Binding(
                                get: { model.currentSession?.diarizationEnabled ?? false },
                                set: { model.setDiarizationEnabled($0) }
                            ))
                            .toggleStyle(.switch)
                            .disabled(!model.canToggleDiarization)
                            if model.currentSession?.diarizationEngine == .experimentalSortformerHybrid {
                                Text("Beta")
                                    .font(.caption2.weight(.semibold))
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 2)
                                    .background(.orange.opacity(0.16), in: Capsule())
                            }
                            Divider().frame(height: 20)
                            Text("Speakers").font(.caption).foregroundStyle(.secondary)
                            ForEach(speakerIDs, id: \.self) { speakerID in
                                Button {
                                    speakerRenameRequest = SpeakerRenameRequest(
                                        speakerID: speakerID,
                                        currentName: model.currentSession?.speakerNames[speakerID]
                                            ?? TranscriptFormatter.defaultSpeakerName(for: speakerID),
                                        otherNames: Set(model.currentSession?.speakerNames.compactMap { key, value in
                                            key == speakerID ? nil : value
                                        } ?? [])
                                    )
                                } label: {
                                    Label(
                                        model.currentSession?.speakerNames[speakerID]
                                            ?? TranscriptFormatter.defaultSpeakerName(for: speakerID),
                                        systemImage: "person.wave.2"
                                    )
                                }
                                .buttonStyle(.bordered)
                                .disabled(!model.canRenameSpeakers)
                                .help("Rename this speaker throughout the session")
                            }
                        }
                        .padding(.horizontal)
                        .padding(.vertical, 8)
                    }
                    Divider()
                }
                TextEditor(text: $model.editedTranscript)
                    .font(.body.monospaced())
                    .padding(8)
                    .disabled(!model.canEditTranscript)
                    .onChange(of: model.editedTranscript) { _, _ in model.saveEdits() }
            }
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
                                Text(TranscriptFormatter.displayName(for: segment))
                                    .fontWeight(.semibold)
                                    .foregroundStyle(segment.speakerAssignment?.isTentative == true ? .secondary : .primary)
                                    .frame(width: 90, alignment: .leading)
                                if segment.confidence == .low || segment.speakerAssignment?.confidence == .low {
                                    Image(systemName: "exclamationmark.triangle.fill")
                                        .foregroundStyle(.orange)
                                        .accessibilityLabel("Uncertain transcription or speaker")
                                    Text(segment.text)
                                        .foregroundStyle(.orange)
                                } else {
                                    Text(segment.text).foregroundStyle(segment.isFinal ? .primary : .tertiary)
                                }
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

    private var speakerIDs: [String] {
        let named = Set(model.currentSession?.speakerNames.keys ?? Dictionary<String, String>().keys)
        let assigned = Set(model.currentSession?.segments.compactMap {
            $0.source == .others ? $0.speakerAssignment?.speakerID : nil
        } ?? [])
        return Array(named.union(assigned))
            .sorted { lhs, rhs in
                TranscriptFormatter.defaultSpeakerName(for: lhs)
                    .localizedStandardCompare(TranscriptFormatter.defaultSpeakerName(for: rhs)) == .orderedAscending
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
            if let feedback = model.actionFeedback {
                HStack(spacing: 6) {
                    actionFeedback(feedback)
                }
                .accessibilityElement(children: .combine)
                .accessibilityLabel(feedback.accessibilityText)
            }
            Spacer()
            Menu("Export") {
                Button("Plain Text…") { model.exportLocally(format: .plainText) }
                Button("Markdown…") { model.exportLocally(format: .markdown) }
                Button("Structured JSON…") { model.exportLocally(format: .structuredJSON) }
                Divider()
                Button("Google Docs…") { model.exportToGoogle() }
            }
            .disabled(!model.canExport)
            Button("Copy") { model.copyTranscript() }
                .disabled(!model.canInsert || model.isTranscriptActionInProgress)
            Button("Insert…") {
                insertionRequest = InsertionRequest(
                    destinations: model.insertionDestinations,
                    suggested: model.suggestedInsertionDestination
                )
            }
                .buttonStyle(.borderedProminent)
                .disabled(!model.canInsert || model.isTranscriptActionInProgress)
        }
        .padding()
    }

    @ViewBuilder
    private func actionFeedback(_ feedback: TranscriptActionFeedback) -> some View {
        switch feedback {
        case let .working(message):
            ProgressView().controlSize(.small).accessibilityHidden(true)
            Text(message).foregroundStyle(.secondary).lineLimit(2)
        case let .success(message):
            Label(message, systemImage: "checkmark.circle.fill")
                .foregroundStyle(.green)
                .lineLimit(2)
            if let url = model.lastGoogleDocumentURL {
                Link("Open", destination: url)
            }
        case let .failure(message):
            Label(message, systemImage: "exclamationmark.triangle.fill")
                .foregroundStyle(.red)
                .lineLimit(3)
        }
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

private enum SidebarItemID: Hashable {
    case session(UUID)
    case recovery(UUID)
}

private extension TranscriptActionFeedback {
    var accessibilityText: String {
        switch self {
        case let .working(message): "In progress: \(message)"
        case let .success(message): "Success: \(message)"
        case let .failure(message): "Error: \(message)"
        }
    }
}

private struct DeletionRequest: Identifiable {
    let id = UUID()
    let sessionIDs: Set<UUID>
    let recoveryIDs: Set<UUID>

    var summary: LibraryDeletionSummary {
        LibraryDeletionSummary(sessionCount: sessionIDs.count, recoveryCount: recoveryIDs.count)
    }

    var sidebarIDs: Set<SidebarItemID> {
        Set(sessionIDs.map(SidebarItemID.session)).union(recoveryIDs.map(SidebarItemID.recovery))
    }
}

private struct RenameRequest: Identifiable {
    let session: TranscriptSession
    var id: UUID { session.id }
}

private struct SpeakerRenameRequest: Identifiable {
    let speakerID: String
    let currentName: String
    let otherNames: Set<String>
    var id: String { speakerID }
}

private struct InsertionRequest: Identifiable {
    let id = UUID()
    let destinations: [InsertionDestination]
    let suggested: InsertionDestination?
}

private struct InsertionDestinationSheet: View {
    let request: InsertionRequest
    let onInsert: (InsertionDestination) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var selectedID: InsertionDestination.ID?

    init(request: InsertionRequest, onInsert: @escaping (InsertionDestination) -> Void) {
        self.request = request
        self.onInsert = onInsert
        let initial = InsertionDestinationCatalog.preselectedID(
            in: request.destinations,
            suggested: request.suggested
        )
        _selectedID = State(initialValue: initial)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Choose Insertion Destination").font(.headline)
            Text("Ears will activate the app you confirm and insert the current editor contents.")
                .foregroundStyle(.secondary)
            if request.destinations.isEmpty {
                ContentUnavailableView(
                    "No Eligible Applications",
                    systemImage: "macwindow.badge.xmark",
                    description: Text("Open the foreground application where you want to insert this transcript, then try again.")
                )
            } else {
                List(request.destinations, selection: $selectedID) { destination in
                    VStack(alignment: .leading, spacing: 2) {
                        Text(destination.name)
                        Text(destination.bundleIdentifier)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .tag(destination.id)
                }
                .frame(minHeight: 180)
                .accessibilityLabel("Eligible insertion destinations")
            }
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }
                Button("Insert") {
                    guard let selectedDestination else { return }
                    onInsert(selectedDestination)
                    dismiss()
                }
                .buttonStyle(.borderedProminent)
                .disabled(selectedDestination == nil)
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 480, height: request.destinations.isEmpty ? 330 : 360)
    }

    private var selectedDestination: InsertionDestination? {
        request.destinations.first { $0.id == selectedID }
    }
}

private struct RenameSessionSheet: View {
    let session: TranscriptSession
    let onSave: (String) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var title: String

    init(session: TranscriptSession, currentTitle: String, onSave: @escaping (String) -> Void) {
        self.session = session
        self.onSave = onSave
        _title = State(initialValue: currentTitle)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Rename Session").font(.headline)
            TextField("Session title", text: $title)
                .textFieldStyle(.roundedBorder)
                .onSubmit(save)
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }
                Button("Save", action: save)
                    .buttonStyle(.borderedProminent)
                    .disabled(cleanedTitle.isEmpty)
            }
        }
        .padding(20)
        .frame(width: 420)
    }

    private var cleanedTitle: String {
        title.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func save() {
        guard !cleanedTitle.isEmpty else { return }
        onSave(cleanedTitle)
        dismiss()
    }
}

private struct RenameSpeakerSheet: View {
    let request: SpeakerRenameRequest
    let onSave: (String) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var name: String

    init(request: SpeakerRenameRequest, onSave: @escaping (String) -> Void) {
        self.request = request
        self.onSave = onSave
        _name = State(initialValue: request.currentName)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Rename Speaker").font(.headline)
            TextField("Speaker name", text: $name)
                .textFieldStyle(.roundedBorder)
                .onSubmit(save)
            if hasCollision {
                Text("Speaker names must be unique within this session.")
                    .font(.caption)
                    .foregroundStyle(.red)
            } else if hasReservedName {
                Text("Me is reserved for the microphone speaker.")
                    .font(.caption)
                    .foregroundStyle(.red)
            }
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }
                Button("Save", action: save)
                    .buttonStyle(.borderedProminent)
                    .disabled(cleanedName.isEmpty || hasCollision || hasReservedName)
            }
        }
        .padding(20)
        .frame(width: 420)
    }

    private var cleanedName: String {
        name.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var hasCollision: Bool {
        request.otherNames.contains { $0.caseInsensitiveCompare(cleanedName) == .orderedSame }
    }

    private var hasReservedName: Bool {
        SessionStore.isReservedSpeakerName(cleanedName)
    }

    private func save() {
        guard !cleanedName.isEmpty, !hasCollision, !hasReservedName else { return }
        onSave(cleanedName)
        dismiss()
    }
}

private struct SettingsView: View {
    @ObservedObject var model: AppModel

    var body: some View {
        Form {
            Section("Local model") {
                Text(LocalTranscriptionService.modelName).font(.body.monospaced())
                Text("FluidAudio speaker diarization 0.15.5 (approximately 129 MB)")
                    .font(.caption)
                if let progress = model.modelProgress {
                    ProgressView(value: progress) { Text("Downloading…") }
                } else {
                    Button("Download and Verify Model") { model.downloadModel() }
                }
                Text("Once installed, transcription and speaker analysis run offline. Audio is never uploaded.")
                    .foregroundStyle(.secondary)
            }
            Section("Permissions") {
                LabeledContent("Microphone", value: PermissionManager.hasMicrophonePermission ? "Granted" : "Required")
                LabeledContent("Accessibility", value: PermissionManager.hasAccessibilityPermission ? "Granted" : "Required")
                Button("Request Required Permissions") { model.requestPermissions() }
                Text("Screen & System Audio Recording permission is checked by macOS when capture starts.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section("Experimental speaker diarization") {
                Toggle("Use Sortformer hybrid for future recordings", isOn: $model.experimentalSortformerEnabled)
                    .disabled(!model.experimentalSortformerModelInstalled || !model.canManageExperimentalDiarization)
                if model.experimentalSortformerModelProgress != nil {
                    ProgressView("Downloading and compiling beta model…")
                } else {
                    Button(
                        model.experimentalSortformerModelInstalled
                            ? "Verify or Reinstall Beta Model"
                            : "Install Beta Model"
                    ) {
                        model.downloadExperimentalSortformerModel()
                    }
                    .disabled(!model.canManageExperimentalDiarization)
                }
                Text("Optional approximately 252 MB high-context Sortformer model. It supplies speech boundaries, while the installed WeSpeaker model clusters identities beyond Sortformer's four slots. Processing remains offline and may add finalization time.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Text("Speaker labels can be shown or hidden for each finished transcript without rerunning inference. Transcript body edits are preserved.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            GoogleAccountSettingsView(
                account: model.googleAccount,
                isActionInProgress: model.isTranscriptActionInProgress,
                connect: model.connectGoogleAccount,
                disconnect: model.disconnectGoogleAccount
            )
            Section("Shortcut") {
                LabeledContent("Start / Stop", value: "⌥⌘R")
            }
            Section("Diagnostics") {
                Toggle("Save local transcription diagnostics", isOn: $model.diagnosticsEnabled)
                Text("When enabled, Ears saves candidate text, confidence metrics, channel, and processing latency beside the session. This setting does not retain audio.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Text("~/Library/Application Support/Ears/Sessions/*.diagnostics.json")
                    .font(.caption.monospaced())
                    .textSelection(.enabled)
                Toggle("Retain system audio for diarization debugging", isOn: $model.diarizationDebugAudioEnabled)
                Text("Developer setting. Retains the system-audio channel, which may contain sensitive speech from other call participants, until you delete the session. Microphone audio is still deleted. Nothing is uploaded.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Text("~/Library/Application Support/Ears/Sessions/*.diarization.caf\n~/Library/Application Support/Ears/Sessions/*.diarization.json")
                    .font(.caption.monospaced())
                    .textSelection(.enabled)
            }
        }
        .formStyle(.grouped)
        .padding()
    }
}

private struct GoogleAccountSettingsView: View {
    @ObservedObject var account: GoogleAccountService
    let isActionInProgress: Bool
    let connect: () -> Void
    let disconnect: () -> Void

    var body: some View {
        Section("Google Docs") {
            switch account.state {
            case let .unconfigured(message):
                Label("Not configured", systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
                Text(message).font(.caption).foregroundStyle(.secondary)
            case .signedOut:
                LabeledContent("Account", value: "Not connected")
                Button("Connect Google Account", action: connect)
                    .disabled(isActionInProgress)
            case .connecting:
                HStack {
                    ProgressView().controlSize(.small)
                    Text("Connecting…")
                }
            case let .connected(accountName):
                LabeledContent("Account", value: accountName)
                Button("Disconnect", action: disconnect)
                    .disabled(isActionInProgress)
            case let .failed(message):
                Label(message, systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(.red)
                Button("Try Again", action: connect)
                    .disabled(isActionInProgress)
                Button("Disconnect", action: disconnect)
                    .disabled(isActionInProgress)
            }
            Text("Google export sends the current transcript only after you choose Google Docs and grant Drive file access.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }
}

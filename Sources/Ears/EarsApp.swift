import AppKit
import EarsCore
import SwiftUI

@main
struct EarsApp: App {
    @NSApplicationDelegateAdaptor(EarsAppDelegate.self) private var appDelegate
    @StateObject private var model: AppModel

    init() {
        // Register before any window opens, so menu-bar-only quit also flushes.
        let model = AppModel()
        _model = StateObject(wrappedValue: model)
        appDelegate.prepareToQuit = { await model.prepareToQuit() }
    }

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
                .background {
                    TranscriptWindowRegistration(appDelegate: appDelegate)
                }
        }
        .defaultSize(width: 860, height: 680)
        .commands { TranscriptFindCommands() }

        Settings {
            SettingsView(model: model)
                .frame(width: 540, height: 560)
                .onOpenURL { model.handleGoogleSignInURL($0) }
        }
    }
}

@MainActor
private final class EarsAppDelegate: NSObject, NSApplicationDelegate {
    var openTranscriptWindow: (() -> Void)?
    var prepareToQuit: (() async -> Bool)?
    private var terminationPending = false

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard !terminationPending else { return .terminateLater }
        guard let prepareToQuit else { return .terminateNow }
        terminationPending = true
        Task { @MainActor in
            let saved = await prepareToQuit()
            terminationPending = false
            if !saved {
                openTranscriptWindow?()
                sender.activate()
            }
            sender.reply(toApplicationShouldTerminate: saved)
        }
        return .terminateLater
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApplication.shared.setActivationPolicy(.regular)
        if let iconURL = Bundle.main.url(forResource: "Ears", withExtension: "icns"),
           let icon = NSImage(contentsOf: iconURL) {
            NSApplication.shared.applicationIconImage = icon
        }
    }

    func applicationShouldHandleReopen(
        _ sender: NSApplication,
        hasVisibleWindows flag: Bool
    ) -> Bool {
        openTranscriptWindow?()
        sender.activate()
        return true
    }
}

private struct TranscriptWindowRegistration: View {
    @Environment(\.openWindow) private var openWindow
    let appDelegate: EarsAppDelegate

    var body: some View {
        Color.clear
            .frame(width: 0, height: 0)
            .accessibilityHidden(true)
            .onAppear {
                appDelegate.openTranscriptWindow = showTranscriptWindow
            }
    }

    private func showTranscriptWindow() {
        openWindow(id: "transcript")
        NSApplication.shared.activate()
    }
}

private struct MenuContent: View {
    @ObservedObject var model: AppModel
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Button(model.isRecording ? "Stop Recording" : "Start Recording") {
            model.toggleRecording()
            showTranscriptWindow()
        }
        .keyboardShortcut("r", modifiers: [.command, .option])
        .disabled(!model.isRecording && !model.canStart)

        Button("Show Transcript") { showTranscriptWindow() }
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

    private func showTranscriptWindow() {
        openWindow(id: "transcript")
        NSApplication.shared.activate()
    }
}

private struct MainWindow: View {
    @ObservedObject var model: AppModel
    @State private var selection: Set<SidebarItemID> = []
    @State private var deletionRequest: DeletionRequest?
    @State private var renameRequest: RenameRequest?
    @State private var speakerRenameRequest: SpeakerRenameRequest?
    @State private var insertionRequest: InsertionRequest?
    @State private var isContextEditorPresented = false
    @State private var viewedCallContext: ViewedCallContextRequest?
    @State private var isCoachingInspectorPresented = false
    @State private var speakerHighlights = SpeakerHighlightSelection()
    @State private var findController = TranscriptFindController()

    var body: some View {
        NavigationSplitView {
            VStack(spacing: 0) {
                List(selection: $selection) {
                    if !model.finalizingSessions.isEmpty {
                        Section("Finalizing") {
                            ForEach(model.finalizingSessions) { session in
                                HStack {
                                    ProgressView().controlSize(.small)
                                    VStack(alignment: .leading, spacing: 3) {
                                        Text(model.title(for: session)).lineLimit(2)
                                        Text("Finishing in the background")
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                    }
                                }
                            }
                        }
                    }
                    if !model.backgroundFinalizationErrors.isEmpty {
                        Section("Finalization issues") {
                            ForEach(model.backgroundFinalizationErrors.keys.sorted(by: { $0.uuidString < $1.uuidString }), id: \.self) { id in
                                Label(model.backgroundFinalizationErrors[id] ?? "", systemImage: "exclamationmark.triangle")
                                    .font(.caption)
                                    .foregroundStyle(.orange)
                            }
                        }
                    }
                    if !model.finalizationWarnings.isEmpty {
                        Section("Transcript warnings") {
                            ForEach(model.finalizationWarnings.keys.sorted(by: { $0.uuidString < $1.uuidString }), id: \.self) { id in
                                Label(model.finalizationWarnings[id] ?? "", systemImage: "exclamationmark.triangle")
                                    .font(.caption)
                                    .foregroundStyle(.orange)
                            }
                        }
                    }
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
                                            deletionRequest = makeDeletionRequest(sessionIDs: [session.id], recoveryIDs: [])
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
                                        deletionRequest = makeDeletionRequest(sessionIDs: [], recoveryIDs: [record.session.id])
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
                if let error = model.libraryError {
                    HStack {
                        Label(error, systemImage: "exclamationmark.triangle")
                        Spacer()
                        Button("Dismiss") { model.dismissLibraryError() }
                    }
                    .padding(.horizontal)
                    .foregroundStyle(.red)
                }
                if !model.editSaveErrors.isEmpty {
                    HStack {
                        Text("Some transcript edits have not been saved. Keep Ears open and retry.")
                        Spacer()
                        Button("Retry Save") { model.retryTranscriptEdits() }
                    }
                    .padding(.horizontal)
                    .foregroundStyle(.red)
                }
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
            } onMerge: { targetID in
                mergeSpeaker(request.speakerID, into: targetID)
            }
        }
        .sheet(item: $insertionRequest) { request in
            InsertionDestinationSheet(request: request) { destination in
                model.insertTranscript(into: destination)
            }
        }
        .sheet(isPresented: Binding(
            get: { isContextEditorPresented },
            set: { isPresented in
                isContextEditorPresented = isPresented
                model.setContextEditorPresented(isPresented)
            }
        )) {
            CallContextEditorSheet(model: model)
        }
        .sheet(item: $viewedCallContext) { request in
            AppliedCallContextSheet(appliedContext: request.appliedContext)
        }
        .inspector(isPresented: $isCoachingInspectorPresented) {
            CoachingInspector(model: model)
                .inspectorColumnWidth(min: 300, ideal: 360, max: 440)
        }
        .focusedSceneValue(\.transcriptFindController, canFindInTranscript ? findController : nil)
        .onChange(of: model.currentSession?.id) { _, _ in
            speakerHighlights.clear()
        }
        .onChange(of: model.currentSession?.diarizationEnabled) { _, isEnabled in
            if isEnabled != true { speakerHighlights.clear() }
        }
        .onChange(of: model.speakerChangeHistory.revision) { _, _ in
            followSpeakerChange()
        }
    }

    /// Edit ▸ Find reaches the transcript editor only while it is on screen and
    /// no sheet or alert covers the window.
    private var canFindInTranscript: Bool {
        model.state == .ready
            && deletionRequest == nil
            && renameRequest == nil
            && speakerRenameRequest == nil
            && insertionRequest == nil
            && !isContextEditorPresented
            && viewedCallContext == nil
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
                deletionRequest = makeDeletionRequest(
                    sessionIDs: selectedSessionIDs,
                    recoveryIDs: selectedRecoveryIDs
                )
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

    private func makeDeletionRequest(
        sessionIDs: Set<UUID>,
        recoveryIDs: Set<UUID>
    ) -> DeletionRequest {
        let sessionContextCount = model.history.filter {
            sessionIDs.contains($0.id) && $0.appliedCallContext != nil
        }.count
        let recoveryContextCount = model.recoveries.filter {
            recoveryIDs.contains($0.session.id) && $0.session.appliedCallContext != nil
        }.count
        return DeletionRequest(
            sessionIDs: sessionIDs,
            recoveryIDs: recoveryIDs,
            contextCount: sessionContextCount + recoveryContextCount
        )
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
            VStack(alignment: .trailing, spacing: 1) {
                Text("Next call")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                Text(model.nextCallContextSummary)
                    .font(.caption)
                    .lineLimit(1)
                    .frame(maxWidth: 190, alignment: .trailing)
            }
            Button("Context…") {
                model.setContextEditorPresented(true)
                isContextEditorPresented = true
            }
                .disabled(!model.canStart)
                .help("Set names, terminology, and goals for the next call")
            Button {
                isCoachingInspectorPresented.toggle()
            } label: {
                Label("Coaching", systemImage: "sparkles")
            }
            .disabled(model.currentSession == nil)
            .help("Show live suggestions and post-call analysis")
            Button(model.isRecording ? "Stop" : "Start") { model.toggleRecording() }
                .buttonStyle(.borderedProminent)
                .tint(model.isRecording ? .red : .accentColor)
                .disabled(!model.isRecording && !model.canStart)
        }
        .padding()
    }

    private var inputMeters: some View {
        HStack(spacing: 20) {
            InputMeter(source: .me, meter: model.inputLevelMeter)
            InputMeter(source: .others, meter: model.inputLevelMeter)
            Spacer()
            Text("Input levels")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .padding(.horizontal)
        .padding(.bottom, 10)
    }

    @ViewBuilder
    private var transcriptContent: some View {
        if model.state == .ready {
            VStack(spacing: 0) {
                if !speakerIDs.isEmpty || model.currentSession?.appliedCallContext != nil {
                    ScrollView(.horizontal) {
                        HStack(spacing: 8) {
                            if !speakerIDs.isEmpty {
                                Toggle("Speaker labels", isOn: Binding(
                                    get: { model.currentSession?.diarizationEnabled ?? false },
                                    set: { model.setDiarizationEnabled($0) }
                                ))
                                .toggleStyle(.switch)
                                .disabled(!model.canToggleDiarization)
                                if let engine = model.currentSession?.diarizationEngine {
                                    Text(engine.displayName)
                                        .font(.caption2.weight(.semibold))
                                        .padding(.horizontal, 6)
                                        .padding(.vertical, 2)
                                        .background(.secondary.opacity(0.16), in: Capsule())
                                        .help("Speaker analysis engine that produced these labels")
                                }
                                if model.isInPersonSession {
                                    Text("In person")
                                        .font(.caption2.weight(.semibold))
                                        .padding(.horizontal, 6)
                                        .padding(.vertical, 2)
                                        .background(.blue.opacity(0.16), in: Capsule())
                                        .help("Speakers were separated on the microphone track")
                                }
                                Divider().frame(height: 20)
                                Text("Speakers").font(.caption).foregroundStyle(.secondary)
                                ForEach(Array(speakerIDs.enumerated()), id: \.element) { index, speakerID in
                                    SpeakerHighlightChip(
                                        name: speakerName(speakerID),
                                        color: SpeakerHighlightPalette.color(at: index),
                                        isHighlighted: highlightedSpeakerIDs.contains(speakerID),
                                        canHighlight: model.currentSession?.diarizationEnabled == true,
                                        canRename: model.canRenameSpeakers,
                                        mergeTargets: speakerIDs.filter { $0 != speakerID }.map { ($0, speakerName($0)) },
                                        onToggleHighlight: { toggleHighlight(speakerID) },
                                        onRename: { requestSpeakerRename(speakerID) },
                                        onMerge: { mergeSpeaker(speakerID, into: $0) }
                                    )
                                }
                            }
                            if let appliedContext = model.currentSession?.appliedCallContext {
                                if !speakerIDs.isEmpty { Divider().frame(height: 20) }
                                Button {
                                    viewedCallContext = ViewedCallContextRequest(appliedContext: appliedContext)
                                } label: {
                                    Label("Call Context", systemImage: "text.badge.checkmark")
                                }
                                .buttonStyle(.bordered)
                                .help("View the immutable context applied to this recording")
                            }
                        }
                        .padding(.horizontal)
                        .padding(.vertical, 8)
                    }
                    Divider()
                }
                TranscriptTextEditor(
                    text: model.editedTranscript,
                    documentID: model.currentSession?.id,
                    isEditable: model.canEditTranscript,
                    speakerNames: speakerIDs.map(speakerName),
                    highlights: speakerHighlightsForEditor,
                    findController: findController,
                    modelUndo: model.speakerChangeUndoAction,
                    modelRedo: model.speakerChangeRedoAction,
                    onEdit: { model.setTranscriptFromEditor($0) }
                )
                .padding(8)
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
                                Text(TranscriptFormatter.displayName(
                                    for: segment,
                                    diarizationEnabled: true,
                                    diarizedSources: model.currentSession?.captureTopology.diarizedSources ?? [.others],
                                    microphoneLabel: model.currentSession.map(TranscriptFormatter.microphoneFallbackLabel(for:))
                                ))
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

    private func speakerName(_ speakerID: String) -> String {
        model.currentSession?.speakerNames[speakerID] ?? TranscriptFormatter.defaultSpeakerName(for: speakerID)
    }

    private func requestSpeakerRename(_ speakerID: String) {
        speakerRenameRequest = SpeakerRenameRequest(
            speakerID: speakerID,
            currentName: speakerName(speakerID),
            otherSpeakers: speakerIDs.filter { $0 != speakerID }.map { (id: $0, name: speakerName($0)) }
        )
    }

    private func mergeSpeaker(_ speakerID: String, into targetID: String) {
        model.mergeSpeaker(speakerID, into: targetID)
    }

    /// Highlights follow speakers through merges and their undo and redo,
    /// once the model has made them.
    private func followSpeakerChange() {
        guard let sessionID = model.speakerChangeHistory.sessionID,
              let (change, undone) = model.speakerChangeHistory.lastApplied,
              case let .merge(merge) = change else { return }
        if undone {
            speakerHighlights.unmerge(merge.speakerID, from: merge.targetID, sessionID: sessionID)
        } else {
            speakerHighlights.merge(merge.speakerID, into: merge.targetID, sessionID: sessionID)
        }
    }

    private var highlightedSpeakerIDs: Set<String> {
        speakerHighlights.highlightedSpeakerIDs(
            sessionID: model.currentSession?.id,
            labelsShown: model.currentSession?.diarizationEnabled == true
        )
    }

    private func toggleHighlight(_ speakerID: String) {
        guard let session = model.currentSession, session.diarizationEnabled else { return }
        speakerHighlights.toggle(speakerID, sessionID: session.id)
    }

    /// Highlights follow each speaker's current name, so a rename keeps them.
    private var speakerHighlightsForEditor: [SpeakerHighlight] {
        let highlighted = highlightedSpeakerIDs
        guard !highlighted.isEmpty else { return [] }
        return speakerIDs.enumerated().compactMap { index, speakerID in
            guard highlighted.contains(speakerID) else { return nil }
            return SpeakerHighlight(name: speakerName(speakerID), color: SpeakerHighlightPalette.color(at: index))
        }
    }

    private var speakerIDs: [String] {
        let named = Set(model.currentSession?.speakerNames.keys ?? Dictionary<String, String>().keys)
        let topology = model.currentSession?.captureTopology ?? .remoteCall
        let assigned = Set(model.currentSession?.segments.compactMap {
            topology.diarizes($0.source) ? $0.speakerAssignment?.speakerID : nil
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
            if let syncError = model.transcriptSyncError {
                Label(syncError, systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
                    .lineLimit(2)
                Button("Retry Sync") { model.retryTranscriptFolderSync() }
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

private struct CoachingInspector: View {
    @ObservedObject var model: AppModel
    @State private var isConsentPresented = false
    @State private var isClearConfirmationPresented = false
    @State private var consentSessionID: UUID?
    @State private var consentModel = ""

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    disclosure
                    controls
                    if let error = model.coachingErrorMessage {
                        Label(error, systemImage: "exclamationmark.triangle.fill")
                            .foregroundStyle(.red)
                            .font(.callout)
                            .accessibilityLabel("Coaching error: \(error)")
                    }
                    if model.coachingIsWorking {
                        HStack(spacing: 8) {
                            ProgressView().controlSize(.small)
                            Text(model.coachingStatusMessage)
                                .font(.callout)
                                .foregroundStyle(.secondary)
                        }
                    }
                    coachingContent
                }
                .padding(16)
            }
        }
        .sheet(isPresented: $isConsentPresented) {
            CoachingConsentSheet(
                model: model,
                expectedSessionID: consentSessionID,
                configuredModel: consentModel,
                isPresented: $isConsentPresented
            )
        }
        .confirmationDialog(
            "Clear coaching context and results?",
            isPresented: $isClearConfirmationPresented,
            titleVisibility: .visible
        ) {
            Button("Clear Coaching Data", role: .destructive) {
                Task { await model.clearCoaching() }
            }
            .disabled(model.isClearingCoaching)
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This removes saved suggestions, analysis, provider state, and consent. The transcript and call context remain local.")
        }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Label("Coaching", systemImage: "sparkles")
                    .font(.headline)
                Spacer()
                Text(modeLabel)
                    .font(.caption.weight(.semibold))
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(modeColor.opacity(0.15), in: Capsule())
                    .foregroundStyle(modeColor)
            }
            Text(model.coachingStatusMessage)
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(16)
    }

    private var disclosure: some View {
        VStack(alignment: .leading, spacing: 6) {
            LabeledContent("Provider", value: "Claude Code")
            LabeledContent("Model", value: model.coachingRecord?.provider.displayModel
                ?? (model.claudeModel.isEmpty ? "CLI default" : model.claudeModel))
            LabeledContent("Transmission", value: "Claude CLI provider")
            LabeledContent("Retention", value: "Saved with this session")
            Text("Only applied context and finalized transcript text, timestamps, and speaker labels are sent. Audio and interim text stay on this Mac.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    @ViewBuilder
    private var controls: some View {
        HStack(spacing: 8) {
            switch model.coachingMode {
            case .disabled:
                Button(model.coachingRecord == nil ? "Enable…" : "Enable Again…") {
                    presentConsent()
                }
                .buttonStyle(.borderedProminent)
                .disabled(!model.canEnableCoaching || !model.claudeExecutableAvailable)
            case .active:
                Button("Pause") { model.pauseCoaching() }
                Button("Disable") { model.disableCoaching() }
            case .paused:
                Button(model.currentSession?.status == .ready ? "Resume & Analyze" : "Resume") {
                    model.resumeCoaching()
                }
                    .buttonStyle(.borderedProminent)
                Button("Disable") { model.disableCoaching() }
            }
            Spacer()
            if model.canClearCoaching {
                Button(model.coachingPersistenceError == nil ? "Clear…" : "Retry Clear…", role: .destructive) {
                    isClearConfirmationPresented = true
                }
            }
        }
        if !model.claudeExecutableAvailable {
            Label("Choose a valid Claude Code executable in Settings.", systemImage: "terminal")
                .font(.caption)
                .foregroundStyle(.orange)
        }
        if let reason = model.coachingUnavailableReason {
            Label(reason, systemImage: "person.3")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        if model.currentSession?.status == .ready, model.coachingRecord != nil {
            Button("Regenerate Post-Call Analysis…") {
                if model.coachingMode == .active {
                    model.regenerateCoaching()
                } else {
                    presentConsent()
                }
            }
            .disabled(model.coachingIsWorking || !model.claudeExecutableAvailable)
        }
    }

    private func presentConsent() {
        consentSessionID = model.currentSession?.id
        consentModel = model.claudeModel
        isConsentPresented = consentSessionID != nil
    }

    @ViewBuilder
    private var coachingContent: some View {
        if let analysis = model.coachingRecord?.postCallAnalysis, !analysis.isEmpty {
            analysisSection("Summary", findings: analysis.summary)
            analysisSection("Decisions", findings: analysis.decisions)
            analysisSection("Action Items", findings: analysis.actionItems)
            analysisSection("Unresolved Questions", findings: analysis.unresolvedQuestions)
            analysisSection("Risks", findings: analysis.risks)
            analysisSection("Coaching Feedback", findings: analysis.feedback)
        }
        if let suggestions = model.coachingRecord?.liveSuggestions, !suggestions.isEmpty {
            VStack(alignment: .leading, spacing: 10) {
                Text("Live Suggestions").font(.headline)
                ForEach(suggestions.reversed()) { suggestion in
                    suggestionCard(suggestion)
                }
            }
        } else if model.coachingRecord?.postCallAnalysis == nil, !model.coachingIsWorking {
            ContentUnavailableView(
                model.coachingMode == .disabled ? "Coaching Is Off" : "Waiting for Finalized Speech",
                systemImage: "sparkles",
                description: Text(model.coachingMode == .disabled
                    ? "Enable coaching for this session when you are ready to send finalized transcript text."
                    : "Suggestions will appear here without changing the transcript.")
            )
        }
    }

    private func suggestionCard(_ suggestion: LiveCoachingSuggestion) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Label(suggestion.category.displayName, systemImage: suggestion.category.systemImage)
                .font(.caption.weight(.semibold))
            Text(suggestion.message)
                .fixedSize(horizontal: false, vertical: true)
            evidenceList(suggestion.evidence)
        }
        .padding(12)
        .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 10))
        .accessibilityElement(children: .combine)
    }

    private func analysisSection(_ title: String, findings: [CoachingFinding]) -> some View {
        Group {
            if !findings.isEmpty {
                VStack(alignment: .leading, spacing: 10) {
                    Text(title).font(.headline)
                    ForEach(findings) { finding in
                        VStack(alignment: .leading, spacing: 6) {
                            Text(finding.kind.displayName.uppercased())
                                .font(.caption2.weight(.bold))
                                .foregroundStyle(findingColor(finding.kind))
                            Text(finding.text).fixedSize(horizontal: false, vertical: true)
                            evidenceList(finding.evidence)
                        }
                        .padding(12)
                        .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 10))
                    }
                }
            }
        }
    }

    private func evidenceList(_ evidence: [CoachingEvidence]) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            ForEach(evidence) { item in
                Text("\(TranscriptFormatter.timestamp(item.startOffset)) · \(item.speakerName): “\(item.quote)”")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var modeLabel: String {
        switch model.coachingMode {
        case .disabled: "Off"
        case .active: "Active"
        case .paused: "Paused"
        }
    }

    private var modeColor: Color {
        switch model.coachingMode {
        case .disabled: .secondary
        case .active: .green
        case .paused: .orange
        }
    }

    private func findingColor(_ kind: CoachingFindingKind) -> Color {
        switch kind {
        case .fact: .blue
        case .inference: .orange
        case .recommendation: .green
        }
    }
}

private struct CoachingConsentSheet: View {
    @ObservedObject var model: AppModel
    let expectedSessionID: UUID?
    let configuredModel: String
    @Binding var isPresented: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            Label("Enable Claude Coaching", systemImage: "network")
                .font(.title2.weight(.semibold))
            Text("Ears will send the applied call context and finalized transcript text—with timestamps and speaker labels—through your installed Claude Code CLI to the model provider configured for that CLI.")
                .fixedSize(horizontal: false, vertical: true)
            VStack(alignment: .leading, spacing: 8) {
                Label("Audio and interim transcript text are never sent.", systemImage: "waveform.slash")
                Label("Claude Code runs without tools, project files, plugins, hooks, or saved sessions.", systemImage: "lock.shield")
                Label("Suggestions and analysis are saved locally with this session until you clear or delete it.", systemImage: "internaldrive")
                Label("Remote retention follows your Claude Code backend and provider settings.", systemImage: "person.crop.circle.badge.checkmark")
            }
            .font(.callout)
            Text("Model: \(configuredModel.isEmpty ? "CLI default" : configuredModel)")
                .font(.callout.monospaced())
                .foregroundStyle(.secondary)
            Spacer()
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { isPresented = false }
                    .keyboardShortcut(.cancelAction)
                Button("Enable & Send") {
                    if let expectedSessionID {
                        model.enableCoaching(
                            for: expectedSessionID,
                            configuredModel: configuredModel
                        )
                    }
                    isPresented = false
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(
                    model.currentSession?.id != expectedSessionID
                        || model.claudeModel != configuredModel
                        || !model.canEnableCoaching
                )
            }
        }
        .padding(24)
        .frame(width: 520, height: 360)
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
    let contextCount: Int

    var summary: LibraryDeletionSummary {
        LibraryDeletionSummary(
            sessionCount: sessionIDs.count,
            recoveryCount: recoveryIDs.count,
            contextCount: contextCount
        )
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
    /// The session's other speakers, as (ID, name).
    let otherSpeakers: [(id: String, name: String)]
    var id: String { speakerID }
}

private struct InsertionRequest: Identifiable {
    let id = UUID()
    let destinations: [InsertionDestination]
    let suggested: InsertionDestination?
}

private struct ViewedCallContextRequest: Identifiable {
    let id = UUID()
    let appliedContext: AppliedCallContext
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
    let onMerge: (String) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var name: String

    init(request: SpeakerRenameRequest, onSave: @escaping (String) -> Void, onMerge: @escaping (String) -> Void) {
        self.request = request
        self.onSave = onSave
        self.onMerge = onMerge
        _name = State(initialValue: request.currentName)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Rename Speaker").font(.headline)
            TextField("Speaker name", text: $name)
                .textFieldStyle(.roundedBorder)
                .onSubmit(save)
            if let collidingSpeaker {
                Text("\(collidingSpeaker.name) is already a speaker in this session. Merge to make these lines theirs.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            } else if hasReservedName {
                Text("Me is reserved for the microphone speaker.")
                    .font(.caption)
                    .foregroundStyle(.red)
            }
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }
                if let collidingSpeaker {
                    Button("Merge into \(collidingSpeaker.name)") {
                        onMerge(collidingSpeaker.id)
                        dismiss()
                    }
                    .buttonStyle(.borderedProminent)
                } else {
                    Button("Save", action: save)
                        .buttonStyle(.borderedProminent)
                        .disabled(cleanedName.isEmpty || hasReservedName)
                }
            }
        }
        .padding(20)
        .frame(width: 420)
    }

    private var cleanedName: String {
        name.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var collidingSpeaker: (id: String, name: String)? {
        request.otherSpeakers.first { $0.name.caseInsensitiveCompare(cleanedName) == .orderedSame }
    }

    private var hasReservedName: Bool {
        SessionStore.isReservedSpeakerName(cleanedName, for: request.speakerID)
    }

    private func save() {
        guard !cleanedName.isEmpty, collidingSpeaker == nil, !hasReservedName else { return }
        onSave(cleanedName)
        dismiss()
    }
}

enum CallContextEditorTransitionPolicy {
    static func requiresDiscardConfirmation(isDirty: Bool, selectionChanged: Bool) -> Bool {
        isDirty && selectionChanged
    }
}

private struct CallContextEditorSheet: View {
    private enum Mode: String, CaseIterable, Identifiable {
        case oneSession = "This session only"
        case savedTemplate = "Saved template"

        var id: Self { self }
    }

    @ObservedObject var model: AppModel
    @Environment(\.dismiss) private var dismiss
    @State private var mode: Mode
    @State private var selectedTemplateID: UUID?
    @State private var templateName: String
    @State private var participantNames: String
    @State private var vocabulary: String
    @State private var meetingPurpose: String
    @State private var desiredOutcomes: String
    @State private var instructions: String
    @State private var initialState: EditorState
    @State private var isSaving = false
    @State private var showDiscardConfirmation = false
    @State private var pendingDiscardAction: PendingDiscardAction?
    @State private var showDeleteConfirmation = false
    @State private var errorMessage: String?

    init(model: AppModel) {
        self.model = model
        let template = model.selectedContextTemplate
        let mode: Mode = template == nil ? .oneSession : .savedTemplate
        let context = template?.context ?? model.oneSessionCallContext
        let state = EditorState(
            mode: mode,
            selectedTemplateID: template?.id,
            templateName: template?.name ?? "",
            context: context
        )
        _mode = State(initialValue: mode)
        _selectedTemplateID = State(initialValue: template?.id)
        _templateName = State(initialValue: template?.name ?? "")
        _participantNames = State(initialValue: context.participantNames.joined(separator: "\n"))
        _vocabulary = State(initialValue: context.vocabulary.joined(separator: "\n"))
        _meetingPurpose = State(initialValue: context.meetingPurpose)
        _desiredOutcomes = State(initialValue: context.desiredOutcomes)
        _instructions = State(initialValue: context.instructions)
        _initialState = State(initialValue: state)
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                VStack(alignment: .leading, spacing: 3) {
                    Text("Pre-call Context").font(.title2.weight(.semibold))
                    Text("Optional details for the next recording. Start remains one click.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
                Spacer()
            }
            .padding(20)

            Divider()

            Form {
                Picker("Use context for", selection: Binding(
                    get: { mode },
                    set: { requestModeChange(to: $0) }
                )) {
                    ForEach(Mode.allCases) { Text($0.rawValue).tag($0) }
                }
                .pickerStyle(.segmented)
                .labelsHidden()

                if mode == .savedTemplate {
                    Section("Template") {
                        Picker("Saved template", selection: Binding(
                            get: { selectedTemplateID },
                            set: { requestTemplateChange(to: $0) }
                        )) {
                            Text("New template").tag(nil as UUID?)
                            ForEach(model.contextTemplates) { template in
                                Text(template.name).tag(template.id as UUID?)
                            }
                        }
                        Text("Choosing a template loads it for editing. Save & Use Template makes it active for the next call.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        TextField("Template name", text: $templateName)
                        Text("Template names are limited to 128 Unicode scalar values.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }

                Section("People and terminology") {
                    MultilineContextListEditor(
                        title: "Participant names",
                        prompt: "One name per line. Press Return after each name.",
                        placeholder: "Jake\nSam\nPriya",
                        text: $participantNames
                    )
                    MultilineContextListEditor(
                        title: "Vocabulary",
                        prompt: "One name, acronym, or specialized term per line. Commas also work.",
                        placeholder: "XCODA\nWhisperKit\nProject Atlas",
                        text: $vocabulary
                    )
                    Text("Names and vocabulary are kept with the session for coaching and do not change transcription. Each list keeps up to 128 entries and 128 Unicode scalar values per entry; duplicate entries are removed and longer input is truncated.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Section("Meeting context") {
                    TextField("Meeting purpose", text: $meetingPurpose, axis: .vertical)
                        .lineLimit(1...3)
                    TextField("Desired outcomes", text: $desiredOutcomes, axis: .vertical)
                        .lineLimit(1...4)
                    VStack(alignment: .leading, spacing: 6) {
                        Text("Instructions")
                        TextEditor(text: $instructions)
                            .frame(minHeight: 72)
                            .overlay {
                                RoundedRectangle(cornerRadius: 5)
                                    .stroke(.quaternary)
                            }
                    }
                    Text("Purpose, outcomes, and instructions are kept with the session for coaching. They are limited to 8,000 Unicode scalar values per field, with longer input truncated. They are not sent to Whisper or included in transcript exports.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .formStyle(.grouped)
            .disabled(isSaving)

            Divider()

            HStack {
                if mode == .savedTemplate, selectedTemplateID != nil {
                    Button("Delete Template…", role: .destructive) { showDeleteConfirmation = true }
                        .disabled(isSaving)
                } else if mode == .oneSession, !context.isEmpty {
                    Button("Clear", role: .destructive) { setFields(from: CallContext()) }
                }
                Spacer()
                Button("Cancel", role: .cancel) { cancel() }
                    .keyboardShortcut(.cancelAction)
                    .disabled(isSaving)
                if mode == .oneSession {
                    Button("Apply") { applyOneSession() }
                        .buttonStyle(.borderedProminent)
                        .keyboardShortcut(.defaultAction)
                } else {
                    Button("Save & Use Template") { saveTemplate() }
                        .buttonStyle(.borderedProminent)
                        .keyboardShortcut(.defaultAction)
                        .disabled(cleanedTemplateName.isEmpty || context.isEmpty || isSaving)
                }
            }
            .padding(20)
        }
        .frame(width: 620, height: 700)
        .interactiveDismissDisabled(isDirty || isSaving)
        .confirmationDialog("Discard unsaved context?", isPresented: $showDiscardConfirmation) {
            Button("Discard Changes", role: .destructive) { confirmDiscard() }
            Button("Keep Editing", role: .cancel) { pendingDiscardAction = nil }
        } message: {
            Text(discardConfirmationMessage)
        }
        .confirmationDialog("Delete this template?", isPresented: $showDeleteConfirmation) {
            Button("Delete Template", role: .destructive) { deleteTemplate() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Historical sessions keep their immutable context snapshots. This action cannot be undone.")
        }
        .alert("Context could not be saved", isPresented: Binding(
            get: { errorMessage != nil },
            set: { if !$0 { errorMessage = nil } }
        )) {
            Button("OK", role: .cancel) { errorMessage = nil }
        } message: {
            Text(errorMessage ?? "Unknown error")
        }
    }

    private var context: CallContext {
        CallContext(
            participantNames: CallContext.entries(from: participantNames),
            vocabulary: CallContext.entries(from: vocabulary),
            meetingPurpose: meetingPurpose,
            desiredOutcomes: desiredOutcomes,
            instructions: instructions
        ).normalized
    }

    private var cleanedTemplateName: String {
        templateName.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var currentState: EditorState {
        EditorState(
            mode: mode,
            selectedTemplateID: selectedTemplateID,
            templateName: templateName,
            context: context
        )
    }

    private var isDirty: Bool { currentState != initialState }

    private var discardConfirmationMessage: String {
        switch pendingDiscardAction {
        case .switchMode, .loadTemplate:
            "Changing the selection will replace your current unsaved entries."
        case .dismiss, .none:
            "Your changes have not been applied to the next call."
        }
    }

    private func setFields(from context: CallContext) {
        let normalized = context.normalized
        participantNames = normalized.participantNames.joined(separator: "\n")
        vocabulary = normalized.vocabulary.joined(separator: "\n")
        meetingPurpose = normalized.meetingPurpose
        desiredOutcomes = normalized.desiredOutcomes
        instructions = normalized.instructions
    }

    private func requestModeChange(to newMode: Mode) {
        requestDiscardIfNeeded(
            .switchMode(newMode),
            selectionChanged: newMode != mode
        )
    }

    private func requestTemplateChange(to id: UUID?) {
        requestDiscardIfNeeded(
            .loadTemplate(id),
            selectionChanged: id != selectedTemplateID
        )
    }

    private func requestDiscardIfNeeded(
        _ action: PendingDiscardAction,
        selectionChanged: Bool
    ) {
        guard selectionChanged else { return }
        if CallContextEditorTransitionPolicy.requiresDiscardConfirmation(
            isDirty: isDirty,
            selectionChanged: selectionChanged
        ) {
            pendingDiscardAction = action
            showDiscardConfirmation = true
        } else {
            perform(action)
        }
    }

    private func switchMode(to newMode: Mode) {
        mode = newMode
        if newMode == .oneSession {
            selectedTemplateID = nil
            templateName = ""
            setFields(from: model.oneSessionCallContext)
        } else if let template = model.selectedContextTemplate ?? model.contextTemplates.first {
            selectedTemplateID = template.id
            templateName = template.name
            setFields(from: template.context)
        } else {
            selectedTemplateID = nil
            templateName = ""
            setFields(from: CallContext())
        }
    }

    private func loadTemplate(_ id: UUID?) {
        guard mode == .savedTemplate else { return }
        selectedTemplateID = id
        guard let id, let template = model.contextTemplates.first(where: { $0.id == id }) else {
            templateName = ""
            setFields(from: CallContext())
            return
        }
        templateName = template.name
        setFields(from: template.context)
    }

    private func applyOneSession() {
        model.applyOneSessionContext(context)
        dismiss()
    }

    private func saveTemplate() {
        guard !isSaving else { return }
        let submittedTemplateID = selectedTemplateID
        let submittedName = cleanedTemplateName
        let submittedContext = context
        do {
            let operation = try model.saveContextTemplate(
                id: submittedTemplateID,
                name: submittedName,
                context: submittedContext
            )
            isSaving = true
            Task {
                do {
                    _ = try await operation.value
                    dismiss()
                } catch {
                    isSaving = false
                    errorMessage = error.localizedDescription
                }
            }
        } catch {
            isSaving = false
            errorMessage = error.localizedDescription
        }
    }

    private func deleteTemplate() {
        guard !isSaving else { return }
        guard let selectedTemplateID else { return }
        do {
            let operation = try model.deleteContextTemplate(id: selectedTemplateID)
            isSaving = true
            Task {
                do {
                    try await operation.value
                    isSaving = false
                    self.selectedTemplateID = nil
                    templateName = ""
                    setFields(from: CallContext())
                    initialState = currentState
                } catch {
                    isSaving = false
                    errorMessage = error.localizedDescription
                }
            }
        } catch {
            isSaving = false
            errorMessage = error.localizedDescription
        }
    }

    private func cancel() {
        guard !isSaving else { return }
        if isDirty {
            pendingDiscardAction = .dismiss
            showDiscardConfirmation = true
        } else {
            dismiss()
        }
    }

    private func confirmDiscard() {
        guard let action = pendingDiscardAction else { return }
        pendingDiscardAction = nil
        perform(action)
    }

    private func perform(_ action: PendingDiscardAction) {
        switch action {
        case .dismiss:
            dismiss()
        case let .switchMode(mode):
            switchMode(to: mode)
            initialState = currentState
        case let .loadTemplate(id):
            loadTemplate(id)
            initialState = currentState
        }
    }

    private enum PendingDiscardAction {
        case dismiss
        case switchMode(Mode)
        case loadTemplate(UUID?)
    }

    private struct EditorState: Equatable {
        let mode: Mode
        let selectedTemplateID: UUID?
        let templateName: String
        let context: CallContext
    }
}

private struct MultilineContextListEditor: View {
    let title: String
    let prompt: String
    let placeholder: String
    @Binding var text: String

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title)
                .font(.body.weight(.medium))
            Text(prompt)
                .font(.caption)
                .foregroundStyle(.secondary)
            ZStack(alignment: .topLeading) {
                if text.isEmpty {
                    Text(placeholder)
                        .foregroundStyle(.tertiary)
                        .padding(.horizontal, 9)
                        .padding(.vertical, 8)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
                TextEditor(text: $text)
                    .font(.body)
                    .scrollContentBackground(.hidden)
                    .padding(4)
                    .accessibilityLabel(title)
                    .accessibilityHint(prompt)
            }
            .frame(minHeight: 82, maxHeight: 110)
            .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 6))
            .overlay {
                RoundedRectangle(cornerRadius: 6)
                    .stroke(.quaternary)
            }
        }
        .padding(.vertical, 2)
    }
}

private struct AppliedCallContextSheet: View {
    let appliedContext: AppliedCallContext
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                VStack(alignment: .leading, spacing: 3) {
                    Text("Call Context").font(.title2.weight(.semibold))
                    Text(sourceDescription).foregroundStyle(.secondary)
                }
                Spacer()
            }
            .padding(20)
            Divider()
            Form {
                contextSection("Participant names", values: appliedContext.context.participantNames)
                contextSection("Vocabulary", values: appliedContext.context.vocabulary)
                textSection("Meeting purpose", value: appliedContext.context.meetingPurpose)
                textSection("Desired outcomes", value: appliedContext.context.desiredOutcomes)
                textSection("Instructions", value: appliedContext.context.instructions)
                Section("Snapshot") {
                    LabeledContent("Applied", value: appliedContext.appliedAt.formatted(date: .abbreviated, time: .shortened))
                    Text("This is the immutable local snapshot used for this recording. Transcript exports omit it.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .formStyle(.grouped)
            Divider()
            HStack {
                Spacer()
                Button("Done") { dismiss() }
                    .keyboardShortcut(.defaultAction)
            }
            .padding(20)
        }
        .frame(width: 540, height: 560)
    }

    private var sourceDescription: String {
        switch appliedContext.source.kind {
        case .oneSession: "Applied for this session only"
        case .savedTemplate: "Saved template: \(appliedContext.source.templateName ?? "Unknown")"
        }
    }

    @ViewBuilder
    private func contextSection(_ title: String, values: [String]) -> some View {
        if !values.isEmpty {
            Section(title) {
                ForEach(Array(values.enumerated()), id: \.offset) { _, value in Text(value) }
            }
        }
    }

    @ViewBuilder
    private func textSection(_ title: String, value: String) -> some View {
        if !value.isEmpty {
            Section(title) { Text(value).textSelection(.enabled) }
        }
    }
}

private struct SettingsView: View {
    @ObservedObject var model: AppModel

    var body: some View {
        Form {
            Section("Local model") {
                Text(LocalTranscriptionService.modelName).font(.body.monospaced())
                Text("FluidAudio speaker diarization 0.15.5 (approximately 129 MB) and NVIDIA Sortformer high-context speaker model (approximately 252 MB)")
                    .font(.caption)
                if let progress = model.modelProgress {
                    ProgressView(value: progress) { Text("Downloading…") }
                } else {
                    Button("Download and Verify Model") { model.downloadModel() }
                }
                Text("Once installed, transcription and speaker analysis run offline. Audio is never uploaded.")
                    .foregroundStyle(.secondary)
                Picker("Speaker analysis engine", selection: $model.preferredDiarizationEngine) {
                    ForEach(DiarizationEngine.allCases, id: \.self) { engine in
                        Text(engine.displayName).tag(engine)
                    }
                }
                .disabled(model.modelProgress != nil)
                Text("Sortformer hybrid (default) uses Sortformer speech boundaries with WeSpeaker clustering and treats the in-person speaker count as an upper limit. Standard VBx is FluidAudio's offline clusterer and separates exactly that count. If Sortformer is unavailable, fails, or finds no speech, Ears uses Standard VBx automatically. The choice applies to the next recording.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Text("Speaker labels can be shown or hidden for each finished transcript without rerunning inference. Transcript body edits are preserved.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Section("Claude coaching") {
                TextField("Claude executable", text: $model.claudeExecutablePath)
                    .font(.body.monospaced())
                    .textFieldStyle(.roundedBorder)
                    .accessibilityHint("Enter the full path to the installed Claude Code executable")
                HStack {
                    Label(
                        model.claudeExecutableAvailable ? "Executable found" : "Executable not found",
                        systemImage: model.claudeExecutableAvailable ? "checkmark.circle.fill" : "exclamationmark.triangle.fill"
                    )
                    .foregroundStyle(model.claudeExecutableAvailable ? .green : .orange)
                    Spacer()
                    Button("Use Detected Path") {
                        model.claudeExecutablePath = AppModel.defaultClaudeExecutablePath()
                    }
                }
                TextField("Model alias or full ID (optional)", text: $model.claudeModel)
                    .textFieldStyle(.roundedBorder)
                    .accessibilityHint("Leave empty to use the Claude Code CLI default model")
                Text("Coaching is always off for a new call. Enabling it shows a consent sheet before finalized transcript text or call context is sent through Claude Code to its configured model provider. Ears uses the CLI's existing authentication and stores no provider credentials.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Section("Permissions") {
                LabeledContent("Microphone", value: PermissionManager.hasMicrophonePermission ? "Granted" : "Required")
                LabeledContent("Accessibility", value: PermissionManager.hasAccessibilityPermission ? "Granted" : "Required")
                Button("Request Required Permissions") { model.requestPermissions() }
                Text("System Audio Recording permission is checked by macOS when capture starts.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section("Synced transcript folder") {
                if let path = model.transcriptSyncFolderPath {
                    LabeledContent("Folder") {
                        Text(path)
                            .font(.caption.monospaced())
                            .textSelection(.enabled)
                            .lineLimit(2)
                    }
                    HStack {
                        Button("Choose Another Folder…") { model.chooseTranscriptSyncFolder() }
                        Button("Stop Syncing", role: .destructive) { model.stopTranscriptFolderSync() }
                    }
                } else {
                    Button("Choose Folder…") { model.chooseTranscriptSyncFolder() }
                }
                if let error = model.transcriptSyncError {
                    Label(error, systemImage: "exclamationmark.triangle.fill")
                        .font(.caption)
                        .foregroundStyle(.orange)
                }
                Text("Ears writes a Markdown copy after finalization and keeps it updated when transcript edits are saved. Choose a folder managed by Google Drive for desktop to sync copies to Drive. Stopping sync does not delete existing files.")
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
                Toggle("Retain all captured audio", isOn: $model.retainAllCapturedAudio)
                Text("Keeps both the microphone and the system audio track for every session, which may contain sensitive speech. Keeping both means a session can be re-analyzed later even when the wrong capture mode was selected while recording it. Audio stays until you delete the session. Nothing is uploaded.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Text("~/Library/Application Support/Ears/Sessions/*.diarization.caf\n~/Library/Application Support/Ears/Sessions/*.microphone.caf\n~/Library/Application Support/Ears/Sessions/*.diarization.json")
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

/// Observes only the meter levels, so their 20 Hz refresh redraws just this row.
private struct InputMeter: View {
    let source: AudioSource
    @ObservedObject var meter: InputLevelMeter

    var body: some View {
        let level = Double(meter.levels[source] ?? 0)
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
}

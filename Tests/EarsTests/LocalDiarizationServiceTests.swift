import EarsCore
import Foundation
import Testing
import WhisperKit
@testable import Ears
@testable import EarsDiarization

private actor FakeDiarizationBackend: SpeakerDiarizationBackend {
    enum Failure: Error { case requested }

    var fileResults: [DiarizationRange] = []
    var prepared = false
    var processedFile: URL?
    var processedOptions: DiarizationOptions?
    var fileDiarizationCount = 0
    var failFileDiarization = false
    var failPreparation = false
    var thrownError: Error?
    var timings: DiarizationTimingReport?
    var resetCount = 0

    func prepareModels(allowDownload: Bool) async throws {
        if failPreparation { throw Failure.requested }
        prepared = true
    }

    func diarize(fileURL: URL, options: DiarizationOptions) async throws -> [DiarizationRange] {
        fileDiarizationCount += 1
        processedFile = fileURL
        processedOptions = options
        if let thrownError { throw thrownError }
        if failFileDiarization { throw Failure.requested }
        return fileResults
    }

    func lastTimings() async -> DiarizationTimingReport? {
        timings
    }

    func setFileResults(_ results: [DiarizationRange]) {
        fileResults = results
    }

    func setThrownError(_ error: Error?) {
        thrownError = error
    }

    func setTimings(_ report: DiarizationTimingReport?) {
        timings = report
    }

    func setFailFileDiarization(_ shouldFail: Bool) {
        failFileDiarization = shouldFail
    }

    func setFailPreparation(_ shouldFail: Bool) {
        failPreparation = shouldFail
    }

    func resetSession() async {
        resetCount += 1
    }
}

private actor DiarizationConcurrencyProbe {
    private(set) var active = 0
    private(set) var maximum = 0

    func begin() {
        active += 1
        maximum = max(maximum, active)
    }

    func end() {
        active -= 1
    }
}

private final class SlowDiarizationBackend: SpeakerDiarizationBackend, @unchecked Sendable {
    let probe = DiarizationConcurrencyProbe()

    func prepareModels(allowDownload: Bool) async throws {
        await probe.begin()
        try await Task.sleep(for: .milliseconds(20))
        await probe.end()
    }

    func diarize(fileURL: URL, options: DiarizationOptions) async throws -> [DiarizationRange] {
        await probe.begin()
        try await Task.sleep(for: .milliseconds(50))
        await probe.end()
        return []
    }
    func resetSession() async {}
}

// TS-B4: The hybrid clusterer is not capped at Sortformer's four output slots.
@Test func experimentalClustererSupportsMoreThanFourSpeakers() {
    let embeddings: [[Float]] = [
        [1, 0, 0, 0, 0],
        [0, 1, 0, 0, 0],
        [0, 0, 1, 0, 0],
        [0, 0, 0, 1, 0],
        [0, 0, 0, 0, 1],
    ]
    let assignments = ExperimentalSortformerClustering.assignments(
        embeddings: embeddings,
        durations: Array(repeating: 12, count: embeddings.count),
        threshold: 0.55,
        minimumClusterDuration: 10
    )

    #expect(Set(assignments).count == 5)
}

// TS-B4b: Brief fragments are folded into their nearest substantial voice cluster.
@Test func experimentalClustererMergesShortClusters() {
    let assignments = ExperimentalSortformerClustering.assignments(
        embeddings: [[1, 0], [0.99, 0.01], [0, 1]],
        durations: [12, 1, 12],
        threshold: 0.000001,
        minimumClusterDuration: 10
    )

    #expect(assignments[0] == assignments[1])
    #expect(assignments[2] != assignments[0])
}

// TSK-71: Workloads past the safe bounds are refused with a specific, user-readable reason.
@Test func sortformerBackendRejectsWorkloadsBeyondSafeBound() async {
    let audioLimit = ExperimentalSortformerDiarizationBackend.maximumAudioDuration
    let windowLimit = ExperimentalSortformerDiarizationBackend.maximumEmbeddingWindowCount
    #expect(throws: ExperimentalSortformerError.audioTooLong(duration: 5 * 3600, limit: audioLimit)) {
        try ExperimentalSortformerDiarizationBackend.validateWorkload(audioDuration: 5 * 3600)
    }
    #expect(throws: Never.self) {
        try ExperimentalSortformerDiarizationBackend.validateWorkload(audioDuration: 193 * 60)
    }
    #expect(throws: ExperimentalSortformerError.tooManyEmbeddingWindows(count: windowLimit + 1, limit: windowLimit)) {
        try ExperimentalSortformerDiarizationBackend.validateWorkload(windowCount: windowLimit + 1)
    }
    #expect(throws: Never.self) {
        try ExperimentalSortformerDiarizationBackend.validateWorkload(windowCount: windowLimit)
    }

    let backend = FakeDiarizationBackend()
    await backend.setThrownError(ExperimentalSortformerError.tooManyEmbeddingWindows(count: 6412, limit: 6000))
    let service = LocalDiarizationService(backend: backend)
    let finalization = await service.finalizeWithFallback(audioURL: URL(fileURLWithPath: "/tmp/system.caf"))

    #expect(!finalization.isAuthoritative)
    #expect(finalization.ranges.isEmpty)
    #expect(finalization.warning == "Sortformer speaker analysis was skipped: 6,412 speaker windows exceed the 6,000-window safe bound.")
}

// TSK-71: Backend stage timings ride along with a successful finalization.
@Test func diarizationFinalizationCarriesBackendTimings() async {
    let backend = FakeDiarizationBackend()
    let timings = DiarizationTimingReport(
        audioDuration: 60,
        inference: 3,
        embeddingWindowCount: 12,
        embeddingExtraction: 2,
        clustering: 0.1,
        clusterCount: 2,
        total: 5.1
    )
    await backend.setTimings(timings)
    await backend.setFileResults([
        DiarizationRange(speakerID: "hybrid-0", startOffset: 0, endOffset: 1, qualityScore: 1),
    ])
    let service = LocalDiarizationService(backend: backend)
    let finalization = await service.finalizeWithFallback(audioURL: URL(fileURLWithPath: "/tmp/system.caf"))

    #expect(finalization.isAuthoritative)
    #expect(finalization.timings == timings)
    #expect(abs((finalization.timings?.realTimeFactor ?? 0) - 0.085) < 0.0001)
}

// TS-B5: A partial Sortformer cache is never treated as an installed model.
@Test func experimentalSortformerVerificationRejectsPartialInstallation() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let required = [
        "sortformer/config.json",
        "sortformer/v3/fp16/SortformerNvidiaHigh_v2.1.mlmodelc/coremldata.bin",
        "sortformer/v3/fp16/SortformerNvidiaHigh_v2.1.mlmodelc/model0/coremldata.bin",
        "sortformer/v3/fp16/SortformerNvidiaHigh_v2.1.mlmodelc/model1/coremldata.bin",
    ]
    for path in required.dropLast() {
        let url = root.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data([0x01]).write(to: url)
    }
    #expect(!ExperimentalSortformerDiarizationBackend.hasInstalledModels(in: root))

    let finalURL = root.appendingPathComponent(required.last!)
    try FileManager.default.createDirectory(at: finalURL.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data([0x01]).write(to: finalURL)
    #expect(ExperimentalSortformerDiarizationBackend.hasInstalledModels(in: root))
}

// TS-55-11: The final pass uses the full file and creates a fresh first-appearance mapping.
@Test func finalDiarizationReplacesLiveIdentityMapping() async throws {
    let backend = FakeDiarizationBackend()
    await backend.setFileResults([
        DiarizationRange(speakerID: "later", startOffset: 5, endOffset: 6, qualityScore: 0.8),
        DiarizationRange(speakerID: "first", startOffset: 0, endOffset: 1, qualityScore: 0.9),
    ])
    let service = LocalDiarizationService(backend: backend)
    let url = URL(fileURLWithPath: "/tmp/system.caf")

    let ranges = try await service.finalize(audioURL: url)

    #expect(ranges.map(\.speakerID) == ["remote-1", "remote-2"])
    #expect(ranges.map(\.startOffset) == [0, 5])
    #expect(await backend.processedFile == url)
    #expect(await backend.processedOptions == DiarizationOptions())
}

// TSK-207: An in-person speaker count reaches the backend as an exact constraint.
@Test func expectedSpeakerCountReachesTheDiarizationBackend() async throws {
    let backend = FakeDiarizationBackend()
    let service = LocalDiarizationService(backend: backend)
    let url = URL(fileURLWithPath: "/tmp/microphone.caf")

    let result = await service.finalizeWithFallback(
        audioURL: url,
        options: DiarizationOptions(expectedSpeakerCount: 5)
    )

    #expect(result.isAuthoritative)
    #expect(await backend.processedFile == url)
    #expect(await backend.processedOptions?.expectedSpeakerCount == 5)
}

// TSK-207: A silent diarized track is a completed analysis with nothing to separate, not a failure.
@Test func emptyDiarizationResultIsAuthoritativeWithNoSpeechWarning() async {
    let backend = FakeDiarizationBackend()
    let service = LocalDiarizationService(backend: backend)

    let result = await service.finalizeWithFallback(audioURL: URL(fileURLWithPath: "/tmp/microphone.caf"))

    #expect(result.isAuthoritative)
    #expect(result.ranges.isEmpty)
    #expect(result.warning == LocalDiarizationService.noSpeechWarning)
}

// TSK-207: The exact count is the only clustering knob FluidAudio's offline path honors.
@Test func offlineConfigurationForwardsExpectedSpeakerCountAsNumSpeakers() {
    let constrained = FluidAudioDiarizationBackend.offlineConfiguration(
        for: DiarizationOptions(expectedSpeakerCount: 5)
    )
    let unconstrained = FluidAudioDiarizationBackend.offlineConfiguration(for: DiarizationOptions())

    #expect(constrained.clustering.numSpeakers == 5)
    #expect(unconstrained.clustering.numSpeakers == nil)
    #expect(unconstrained.clustering.minSpeakers == nil)
    #expect(unconstrained.clustering.maxSpeakers == nil)
}

// TS-55-12: Reset clears backend session state without unloading models.
@Test func diarizationResetClearsSessionState() async throws {
    let backend = FakeDiarizationBackend()
    let service = LocalDiarizationService(backend: backend)
    try await service.prepareModels()

    await service.reset()

    #expect(await backend.resetCount == 1)
    #expect(await backend.prepared)
}

// TS-55-13: Whisper word timings survive conversion and receive the rolling-window offset.
@Test func whisperWordTimingsBecomeAbsoluteTranscriptWords() {
    let words = [
        WordTiming(word: " Hello", tokens: [1], start: 0.25, end: 0.75, probability: 0.91),
        WordTiming(word: " world", tokens: [2], start: 0.8, end: 1.2, probability: 0.82),
    ]

    let converted = LocalTranscriptionService.transcriptWords(from: words, offset: 12)

    #expect(converted.map(\.text) == [" Hello", " world"])
    #expect(abs(converted[0].startOffset - 12.25) < 0.0001)
    #expect(abs(converted[1].startOffset - 12.8) < 0.0001)
    #expect(abs(converted[0].endOffset - 12.75) < 0.0001)
    #expect(abs(converted[1].endOffset - 13.2) < 0.0001)
    #expect(converted.map(\.probability) == [0.91, 0.82])
}

// TS-55-35: An offline failure reports unseparated speakers; there is no live fallback.
@Test func offlineDiarizationFailureExplainsFallback() async {
    let backend = FakeDiarizationBackend()
    await backend.setFailFileDiarization(true)
    let service = LocalDiarizationService(backend: backend)

    let result = await service.finalizeWithFallback(
        audioURL: URL(fileURLWithPath: "/tmp/system.caf")
    )

    #expect(result.ranges.isEmpty)
    #expect(result.isAuthoritative == false)
    #expect(result.warning == "Whole-call speaker analysis failed. Transcript was saved without speaker separation.")
}

// TS-55-18: Model setup does not report success when diarization assets are incomplete.
@Test func diarizationModelPreparationFailurePropagates() async {
    let backend = FakeDiarizationBackend()
    await backend.setFailPreparation(true)
    let service = LocalDiarizationService(backend: backend)

    await #expect(throws: FakeDiarizationBackend.Failure.self) {
        try await service.prepareModels()
    }
    #expect(await backend.prepared == false)
}

// TS-55-27: Runtime model loading failure becomes a warning and never blocks transcription.
@Test func diarizationPreparationCanFallBackWithoutThrowing() async {
    let backend = FakeDiarizationBackend()
    await backend.setFailPreparation(true)
    let service = LocalDiarizationService(backend: backend)

    let warning = await service.prepareModelsWithFallback()

    #expect(warning != nil)
}

// TS-55-32: Failed runtime preparation must not fall through to FluidAudio's auto-downloading finalizer.
@Test func failedPreparationSkipsOfflineInference() async {
    let backend = FakeDiarizationBackend()
    await backend.setFailPreparation(true)
    let service = LocalDiarizationService(backend: backend)

    _ = await service.prepareModelsWithFallback()
    let result = await service.finalizeWithFallback(
        audioURL: URL(fileURLWithPath: "/tmp/system.caf")
    )

    #expect(await service.modelsPrepared == false)
    #expect(await backend.fileDiarizationCount == 0)
    #expect(result.isAuthoritative == false)
    #expect(result.warning != nil)
}

// TS-55-28: Partial diarization assets never satisfy installed-model verification.
@Test func diarizationModelVerificationRejectsPartialInstallation() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let requiredPaths = [
        "speaker-diarization/pyannote_segmentation.mlmodelc",
        "speaker-diarization/wespeaker_v2.mlmodelc",
        "FluidAudio/speaker-diarization/Segmentation.mlmodelc",
        "FluidAudio/speaker-diarization/Embedding.mlmodelc",
        "FluidAudio/speaker-diarization/PldaRho.mlmodelc",
        "FluidAudio/speaker-diarization/FBank.mlmodelc",
        "FluidAudio/speaker-diarization/plda-parameters.json",
    ]

    try FileManager.default.createDirectory(
        at: root.appendingPathComponent(requiredPaths[0]),
        withIntermediateDirectories: true
    )
    #expect(!FluidAudioDiarizationBackend.hasInstalledModels(in: root))

    for path in requiredPaths.dropFirst() {
        let url = root.appendingPathComponent(path)
        if path.hasSuffix(".mlmodelc") {
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        } else {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("{}".utf8).write(to: url)
        }
    }
    #expect(!FluidAudioDiarizationBackend.hasInstalledModels(in: root))
    for path in requiredPaths where path.hasSuffix(".mlmodelc") {
        try Data([0x01]).write(to: root.appendingPathComponent(path).appendingPathComponent("coremldata.bin"))
    }
    #expect(FluidAudioDiarizationBackend.hasInstalledModels(in: root))
}

// TS-55-37: Runtime model loading uses the non-purging local path; only setup may repair downloads.
@Test func runtimePreparationUsesNonPurgingOfflineLoad() {
    #expect(FluidAudioDiarizationBackend.offlineLoadingStrategy(allowDownload: false) == .preserveLocalAssets)
    #expect(FluidAudioDiarizationBackend.offlineLoadingStrategy(allowDownload: true) == .repairFromNetwork)
}

// TS-55-23: Preliminary diarization stays hidden until whole-call finalization.
@Test @MainActor func liveTranscriptRowsRemainOthersUntilFinalization() {
    let visible = [TranscriptSegment(
        source: .others,
        startOffset: 0,
        endOffset: 1,
        text: "Already visible",
        isFinal: false,
        words: [TranscriptWord(text: "Already visible", startOffset: 0, endOffset: 1, probability: 0.9)]
    )]
    let updated = AppModel.presentingLiveTranscript(visible)

    #expect(updated[0].speakerAssignment == nil)
    #expect(TranscriptFormatter.displayName(for: updated[0]) == "Others")
}

// TS-55-24: Actor reentrancy never allows concurrent access to a model backend.
@Test func concurrentFinalizationsAreSerialized() async throws {
    let backend = SlowDiarizationBackend()
    let service = LocalDiarizationService(backend: backend)

    async let first = service.finalize(audioURL: URL(fileURLWithPath: "/tmp/first.caf"))
    try await Task.sleep(for: .milliseconds(5))
    async let second = service.finalize(audioURL: URL(fileURLWithPath: "/tmp/second.caf"))
    _ = try await (first, second)

    #expect(await backend.probe.maximum == 1)
}

// TS-55-33: Runtime model preparation waits for a finalization already using the backend.
@Test func modelPreparationWaitsForActiveFinalization() async throws {
    let backend = SlowDiarizationBackend()
    let service = LocalDiarizationService(backend: backend)

    async let final = service.finalize(audioURL: URL(fileURLWithPath: "/tmp/system.caf"))
    try await Task.sleep(for: .milliseconds(5))
    async let preparation: Void = service.prepareModels(allowDownload: false)
    _ = try await (final, preparation)

    #expect(await backend.probe.maximum == 1)
}

// TS-55-38: Multiple operations queued behind backend work reacquire it one at a time.
@Test func queuedBackendWaitersRemainSerialized() async throws {
    let backend = SlowDiarizationBackend()
    let service = LocalDiarizationService(backend: backend)

    async let first = service.finalize(audioURL: URL(fileURLWithPath: "/tmp/first.caf"))
    try await Task.sleep(for: .milliseconds(5))
    async let preparation: Void = service.prepareModels(allowDownload: false)
    async let second = service.finalize(audioURL: URL(fileURLWithPath: "/tmp/second.caf"))
    _ = try await (first, preparation, second)

    #expect(await backend.probe.maximum == 1)
}

// TS-55-31: Completing an old rename cannot replace a newer history selection.
@Test @MainActor func speakerRenameOnlyRefreshesItsStillVisibleSession() {
    let renamedID = UUID()

    #expect(AppModel.shouldPresentRenamedSession(renamedID, currentSessionID: renamedID))
    #expect(!AppModel.shouldPresentRenamedSession(renamedID, currentSessionID: UUID()))
    #expect(!AppModel.shouldPresentRenamedSession(renamedID, currentSessionID: nil))
}

// TS-55-34: Body edits made during a rename are retained while generated prefixes are updated.
@Test @MainActor func speakerRenameMergesTheLatestEditorText() {
    let latest = "[00:00] Speaker 1: revised body\n\n[00:02] Me: unchanged"

    let merged = AppModel.mergingSpeakerRename(
        into: latest,
        oldName: "Speaker 1",
        newName: "José"
    )

    #expect(merged == "[00:00] José: revised body\n\n[00:02] Me: unchanged")
}

// TS-55-36: Editor/history interaction is locked while an atomic speaker rename is in flight.
@Test @MainActor func speakerRenameTemporarilyLocksTranscriptInteraction() {
    #expect(AppModel.allowsTranscriptInteraction(isRenamingSpeaker: false))
    #expect(!AppModel.allowsTranscriptInteraction(isRenamingSpeaker: true))
}

// TS-55-39: Copy/export cannot export stale prefixes during an atomic rename.
@Test @MainActor func speakerRenameTemporarilyLocksTranscriptExport() {
    #expect(AppModel.allowsTranscriptExport(isReady: true, hasText: true, isRenamingSpeaker: false))
    #expect(!AppModel.allowsTranscriptExport(isReady: true, hasText: true, isRenamingSpeaker: true))
}

// TS-B6: Sortformer runs only when it is preferred and its models loaded; Standard VBx otherwise.
@Test @MainActor func sessionDiarizationEngineFollowsPreferenceAndPreparation() {
    #expect(AppModel.sessionDiarizationEngine(preference: .sortformerHybrid, sortformerPrepared: true) == .sortformerHybrid)
    #expect(AppModel.sessionDiarizationEngine(preference: .sortformerHybrid, sortformerPrepared: false) == .fluidAudioVBx)
    #expect(AppModel.sessionDiarizationEngine(preference: .fluidAudioVBx, sortformerPrepared: true) == .fluidAudioVBx)
    #expect(AppModel.sessionDiarizationEngine(preference: .fluidAudioVBx, sortformerPrepared: false) == .fluidAudioVBx)
}

// TS-B7: An empty high-context result falls back instead of erasing standard assignments.
@Test @MainActor func sortformerDiarizationRejectsEmptyAuthoritativeResults() {
    #expect(AppModel.sortformerResultIsUsable(isAuthoritative: true, hasRanges: true))
    #expect(!AppModel.sortformerResultIsUsable(isAuthoritative: true, hasRanges: false))
    #expect(!AppModel.sortformerResultIsUsable(isAuthoritative: false, hasRanges: true))
}

// TS-B9: Setup readiness needs the Whisper folder, the VBx assets, and the Sortformer model.
@Test @MainActor func modelInstallStateRequiresBothSpeakerModelSets() {
    #expect(AppModel.modelInstallState(
        whisperFolderExists: true, diarizationInstalledFlag: true, vbxInstalled: true, sortformerInstalled: true
    ) == .ready)
    #expect(AppModel.modelInstallState(
        whisperFolderExists: true, diarizationInstalledFlag: true, vbxInstalled: true, sortformerInstalled: false
    ) == .missingSortformer)
    #expect(AppModel.modelInstallState(
        whisperFolderExists: false, diarizationInstalledFlag: true, vbxInstalled: true, sortformerInstalled: true
    ) == .missingAll)
    #expect(AppModel.modelInstallState(
        whisperFolderExists: true, diarizationInstalledFlag: false, vbxInstalled: true, sortformerInstalled: true
    ) == .missingAll)
    #expect(AppModel.modelInstallState(
        whisperFolderExists: true, diarizationInstalledFlag: true, vbxInstalled: false, sortformerInstalled: true
    ) == .missingAll)
}

import EarsCore
import Foundation
import Testing
import WhisperKit
@testable import Ears

private actor FakeDiarizationBackend: SpeakerDiarizationBackend {
    enum Failure: Error { case requested }

    var windowResults: [[DiarizationRange]] = []
    var fileResults: [DiarizationRange] = []
    var prepared = false
    var windowSizes: [Int] = []
    var processedFile: URL?
    var fileDiarizationCount = 0
    var failFileDiarization = false
    var windowFailureCount = 0
    var failPreparation = false
    var resetCount = 0

    func prepareModels(allowDownload: Bool) async throws {
        if failPreparation { throw Failure.requested }
        prepared = true
    }

    func diarize(samples: [Float]) async throws -> [DiarizationRange] {
        windowSizes.append(samples.count)
        if windowFailureCount > 0 {
            windowFailureCount -= 1
            throw Failure.requested
        }
        return windowResults.isEmpty ? [] : windowResults.removeFirst()
    }

    func diarize(fileURL: URL) async throws -> [DiarizationRange] {
        fileDiarizationCount += 1
        processedFile = fileURL
        if failFileDiarization { throw Failure.requested }
        return fileResults
    }

    func setWindowResults(_ results: [[DiarizationRange]]) {
        windowResults = results
    }

    func setFileResults(_ results: [DiarizationRange]) {
        fileResults = results
    }

    func setFailFileDiarization(_ shouldFail: Bool) {
        failFileDiarization = shouldFail
    }

    func failNextWindows(_ count: Int) {
        windowFailureCount = count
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

    func diarize(samples: [Float]) async throws -> [DiarizationRange] {
        await probe.begin()
        try await Task.sleep(for: .milliseconds(50))
        await probe.end()
        return []
    }

    func diarize(fileURL: URL) async throws -> [DiarizationRange] {
        await probe.begin()
        try await Task.sleep(for: .milliseconds(50))
        await probe.end()
        return []
    }
    func resetSession() async {}
}

// TS-B4: The beta clusterer is not capped at Sortformer's four output slots.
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

// TS-B5: A partial Sortformer cache is never offered as an installed beta model.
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

// TS-55-10: Live diarization starts at ten seconds, advances every two seconds, and bounds audio memory.
@Test func liveDiarizationUsesBoundedOverlappingWindows() async throws {
    let backend = FakeDiarizationBackend()
    await backend.setWindowResults([
        [DiarizationRange(speakerID: "model-a", startOffset: 8, endOffset: 9, qualityScore: 0.9)],
        [DiarizationRange(speakerID: "model-a", startOffset: 8, endOffset: 10, qualityScore: 0.8)],
    ])
    let service = LocalDiarizationService(backend: backend)
    let eightSeconds = Array(repeating: Float(0.1), count: 8 * LocalDiarizationService.sampleRate)
    let twoSeconds = Array(repeating: Float(0.1), count: 2 * LocalDiarizationService.sampleRate)
    let oneSecond = Array(repeating: Float(0.1), count: LocalDiarizationService.sampleRate)

    #expect(try await service.ingest(samples: eightSeconds, at: 0) == nil)
    let first = try await service.ingest(samples: twoSeconds, at: 8)
    #expect(first?.first?.speakerID == "remote-1")
    #expect(first?.first?.startOffset == 8)
    #expect(try await service.ingest(samples: oneSecond, at: 10) == nil)
    let second = try await service.ingest(samples: oneSecond, at: 11)

    #expect(second?.first?.speakerID == "remote-1")
    #expect(second?.first?.startOffset == 10)
    #expect(await service.bufferedSampleCount <= 10 * LocalDiarizationService.sampleRate)
    #expect(await backend.windowSizes == [10 * LocalDiarizationService.sampleRate, 10 * LocalDiarizationService.sampleRate])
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

    let ranges = try await service.finalize(systemAudioURL: url)

    #expect(ranges.map(\.speakerID) == ["remote-1", "remote-2"])
    #expect(ranges.map(\.startOffset) == [0, 5])
    #expect(await backend.processedFile == url)
}

// TS-55-12: Reset clears tentative ranges and buffered audio without unloading models.
@Test func diarizationResetClearsSessionState() async throws {
    let backend = FakeDiarizationBackend()
    await backend.setWindowResults([[DiarizationRange(speakerID: "speaker", startOffset: 0, endOffset: 1, qualityScore: 1)]])
    let service = LocalDiarizationService(backend: backend)
    let samples = Array(repeating: Float(0.1), count: 10 * LocalDiarizationService.sampleRate)
    _ = try await service.ingest(samples: samples, at: 0)

    await service.reset()

    #expect(await service.bufferedSampleCount == 0)
    #expect(await service.currentLiveRanges().isEmpty)
    #expect(await backend.resetCount == 1)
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

// TS-55-14: An offline runtime failure preserves tentative live ranges instead of failing finalization.
@Test func offlineDiarizationFailureReturnsTentativeFallback() async throws {
    let backend = FakeDiarizationBackend()
    await backend.setWindowResults([[
        DiarizationRange(speakerID: "live-speaker", startOffset: 0, endOffset: 1, qualityScore: 0.75),
    ]])
    await backend.setFailFileDiarization(true)
    let service = LocalDiarizationService(backend: backend)
    let samples = Array(repeating: Float(0.1), count: 10 * LocalDiarizationService.sampleRate)
    _ = try await service.ingest(samples: samples, at: 0)

    let result = await service.finalizeWithFallback(systemAudioURL: URL(fileURLWithPath: "/tmp/system.caf"))

    #expect(result.ranges.map(\.speakerID) == ["remote-1"])
    #expect(result.isAuthoritative == false)
    #expect(result.warning != nil)
}

// TS-55-35: With preliminary diarization disabled, an offline failure reports unseparated speakers.
@Test func offlineDiarizationFailureWithoutLiveRangesExplainsFallback() async {
    let backend = FakeDiarizationBackend()
    await backend.setFailFileDiarization(true)
    let service = LocalDiarizationService(backend: backend)

    let result = await service.finalizeWithFallback(
        systemAudioURL: URL(fileURLWithPath: "/tmp/system.caf")
    )

    #expect(result.ranges.isEmpty)
    #expect(result.isAuthoritative == false)
    #expect(result.warning == "Whole-call speaker analysis failed. Transcript was saved without speaker separation.")
}

// TS-55-16: A failed live pass does not retry on every incoming audio chunk.
@Test func failedLiveDiarizationKeepsTwoSecondCadence() async throws {
    let backend = FakeDiarizationBackend()
    await backend.failNextWindows(1)
    let service = LocalDiarizationService(backend: backend)
    let tenSeconds = Array(repeating: Float(0.1), count: 10 * LocalDiarizationService.sampleRate)
    let oneSecond = Array(repeating: Float(0.1), count: LocalDiarizationService.sampleRate)

    await #expect(throws: FakeDiarizationBackend.Failure.self) {
        try await service.ingest(samples: tenSeconds, at: 0)
    }
    #expect(try await service.ingest(samples: oneSecond, at: 10) == nil)
    _ = try await service.ingest(samples: oneSecond, at: 11)

    #expect(await backend.windowSizes.count == 2)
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
        systemAudioURL: URL(fileURLWithPath: "/tmp/system.caf")
    )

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

// TS-55-19: Whole-call assignments replace tentative live speaker grouping.
@Test func authoritativeFinalPassReplacesTentativeLiveAssignments() async throws {
    let backend = FakeDiarizationBackend()
    await backend.setWindowResults([[
        DiarizationRange(speakerID: "live", startOffset: 0, endOffset: 2, qualityScore: 0.9),
    ]])
    await backend.setFileResults([
        DiarizationRange(speakerID: "first", startOffset: 0, endOffset: 1, qualityScore: 0.9),
        DiarizationRange(speakerID: "second", startOffset: 1, endOffset: 2, qualityScore: 0.9),
    ])
    let service = LocalDiarizationService(backend: backend)
    let samples = Array(repeating: Float(0.1), count: 10 * LocalDiarizationService.sampleRate)
    _ = try await service.ingest(samples: samples, at: 0)
    let segment = TranscriptSegment(
        source: .others,
        startOffset: 0,
        endOffset: 2,
        text: "One two",
        isFinal: true,
        words: [
            TranscriptWord(text: "One", startOffset: 0, endOffset: 0.9, probability: 0.9),
            TranscriptWord(text: " two", startOffset: 1.1, endOffset: 2, probability: 0.9),
        ]
    )

    let live = SpeakerAttributor.align([segment], to: await service.currentLiveRanges(), tentative: true)
    let finalRanges = try await service.finalize(systemAudioURL: URL(fileURLWithPath: "/tmp/system.caf"))
    let final = SpeakerAttributor.align([segment], to: finalRanges, tentative: false)

    #expect(live.count == 1)
    #expect(live[0].speakerAssignment?.isTentative == true)
    #expect(final.map(\.speakerAssignment?.speakerID) == ["remote-1", "remote-2"])
    #expect(final.allSatisfy { $0.speakerAssignment?.isTentative == false })
}

// TS-55-22: A 30-minute live session never retains more than its ten-second PCM window.
@Test func thirtyMinuteDiarizationRunKeepsAudioBufferBounded() async throws {
    let backend = FakeDiarizationBackend()
    let service = LocalDiarizationService(backend: backend)
    let oneSecond = Array(repeating: Float.zero, count: LocalDiarizationService.sampleRate)

    for second in 0..<(30 * 60) {
        _ = try await service.ingest(samples: oneSecond, at: TimeInterval(second))
    }

    #expect(await service.bufferedSampleCount <= 10 * LocalDiarizationService.sampleRate)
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
@Test func liveModelInvocationsAreSerialized() async throws {
    let backend = SlowDiarizationBackend()
    let service = LocalDiarizationService(backend: backend)
    let tenSeconds = Array(repeating: Float.zero, count: 10 * LocalDiarizationService.sampleRate)
    let twoSeconds = Array(repeating: Float.zero, count: 2 * LocalDiarizationService.sampleRate)

    async let first = service.ingest(samples: tenSeconds, at: 0)
    try await Task.sleep(for: .milliseconds(5))
    async let second = service.ingest(samples: twoSeconds, at: 10)
    _ = try await (first, second)

    #expect(await backend.probe.maximum == 1)
}

// TS-55-33: Runtime model preparation waits for a live inference already using the backend.
@Test func modelPreparationWaitsForActiveLiveInference() async throws {
    let backend = SlowDiarizationBackend()
    let service = LocalDiarizationService(backend: backend)
    let tenSeconds = Array(repeating: Float.zero, count: 10 * LocalDiarizationService.sampleRate)

    async let live = service.ingest(samples: tenSeconds, at: 0)
    try await Task.sleep(for: .milliseconds(5))
    async let preparation: Void = service.prepareModels(allowDownload: false)
    _ = try await (live, preparation)

    #expect(await backend.probe.maximum == 1)
}

// TS-55-35: Whole-call and live model work never overlap on the backend.
@Test func offlineFinalizationBlocksLiveInference() async throws {
    let backend = SlowDiarizationBackend()
    let service = LocalDiarizationService(backend: backend)
    let tenSeconds = Array(repeating: Float.zero, count: 10 * LocalDiarizationService.sampleRate)

    async let final = service.finalize(systemAudioURL: URL(fileURLWithPath: "/tmp/system.caf"))
    try await Task.sleep(for: .milliseconds(5))
    async let live = service.ingest(samples: tenSeconds, at: 0)
    _ = try await (final, live)

    #expect(await backend.probe.maximum == 1)
}

// TS-55-38: Multiple operations queued behind live work reacquire the backend one at a time.
@Test func queuedBackendWaitersRemainSerialized() async throws {
    let backend = SlowDiarizationBackend()
    let service = LocalDiarizationService(backend: backend)
    let tenSeconds = Array(repeating: Float.zero, count: 10 * LocalDiarizationService.sampleRate)

    async let live = service.ingest(samples: tenSeconds, at: 0)
    try await Task.sleep(for: .milliseconds(5))
    async let preparation: Void = service.prepareModels(allowDownload: false)
    async let final = service.finalize(systemAudioURL: URL(fileURLWithPath: "/tmp/system.caf"))
    _ = try await (live, preparation, final)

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

// TS-55-39: Copy/insert cannot export stale prefixes during an atomic rename.
@Test @MainActor func speakerRenameTemporarilyLocksTranscriptExport() {
    #expect(AppModel.allowsTranscriptExport(isReady: true, hasText: true, isRenamingSpeaker: false))
    #expect(!AppModel.allowsTranscriptExport(isReady: true, hasText: true, isRenamingSpeaker: true))
}

// TS-B6: The beta engine is selected only after explicit enablement and verified installation.
@Test @MainActor func experimentalDiarizationSelectionRequiresOptInAndModels() {
    #expect(AppModel.shouldUseExperimentalDiarization(isEnabled: true, modelsInstalled: true))
    #expect(!AppModel.shouldUseExperimentalDiarization(isEnabled: false, modelsInstalled: true))
    #expect(!AppModel.shouldUseExperimentalDiarization(isEnabled: true, modelsInstalled: false))
}

// TS-B7: An empty high-context result falls back instead of erasing standard assignments.
@Test @MainActor func experimentalDiarizationRejectsEmptyAuthoritativeResults() {
    #expect(AppModel.experimentalDiarizationResultIsUsable(isAuthoritative: true, hasRanges: true))
    #expect(!AppModel.experimentalDiarizationResultIsUsable(isAuthoritative: true, hasRanges: false))
    #expect(!AppModel.experimentalDiarizationResultIsUsable(isAuthoritative: false, hasRanges: true))
}

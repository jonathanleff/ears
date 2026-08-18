import EarsCore
import FluidAudio
import Foundation

protocol SpeakerDiarizationBackend: Sendable {
    func prepareModels(allowDownload: Bool) async throws
    func diarize(samples: [Float]) async throws -> [DiarizationRange]
    func diarize(fileURL: URL) async throws -> [DiarizationRange]
    func resetSession() async
}

struct DiarizationFinalization: Sendable {
    var ranges: [DiarizationRange]
    var isAuthoritative: Bool
    var warning: String?
}

actor LocalDiarizationService {
    static let sampleRate = 16_000
    static let liveWindowDuration: TimeInterval = 10
    static let liveCadence: TimeInterval = 2

    private let backend: any SpeakerDiarizationBackend
    private var audioWindow = RollingAudioWindow(sampleRate: sampleRate)
    private var liveRegistry = SpeakerIDRegistry()
    private var liveRanges: [DiarizationRange] = []
    private var nextAnalysisTime: TimeInterval?
    private var isAnalyzingLiveWindow = false
    private var analysisWaiters: [CheckedContinuation<Void, Never>] = []
    private var sessionGeneration = 0
    private var modelPreparationFailed = false

    init(backend: any SpeakerDiarizationBackend = FluidAudioDiarizationBackend()) {
        self.backend = backend
    }

    var bufferedSampleCount: Int { audioWindow.samples.count }

    static func modelsAreInstalled(in modelRoot: URL) -> Bool {
        FluidAudioDiarizationBackend.hasInstalledModels(in: modelRoot)
    }

    func prepareModels(allowDownload: Bool = true) async throws {
        await waitForLiveAnalysis()
        isAnalyzingLiveWindow = true
        defer { finishLiveAnalysis() }
        do {
            try await backend.prepareModels(allowDownload: allowDownload)
            modelPreparationFailed = false
        } catch {
            modelPreparationFailed = true
            throw error
        }
    }

    func prepareModelsWithFallback() async -> String? {
        do {
            try await prepareModels(allowDownload: false)
            return nil
        } catch {
            return "Local speaker models are unavailable. Transcription will continue with Others? labels."
        }
    }

    func ingest(samples: [Float], at timestamp: TimeInterval) async throws -> [DiarizationRange]? {
        guard !samples.isEmpty else { return nil }
        audioWindow.append(samples, at: timestamp)
        let bufferedEnd = audioWindow.startTime
            + Double(audioWindow.samples.count) / Double(Self.sampleRate)

        if nextAnalysisTime == nil {
            nextAnalysisTime = audioWindow.startTime + Self.liveWindowDuration
        }
        guard let due = nextAnalysisTime, bufferedEnd >= due else {
            audioWindow.trim(keeping: Self.liveWindowDuration)
            return nil
        }
        guard !isAnalyzingLiveWindow else {
            audioWindow.trim(keeping: Self.liveWindowDuration)
            return nil
        }

        let snapshot = audioWindow.suffix(maxDuration: Self.liveWindowDuration)
        nextAnalysisTime = due + Self.liveCadence
        audioWindow.trim(keeping: Self.liveWindowDuration)
        isAnalyzingLiveWindow = true
        let generation = sessionGeneration
        defer { finishLiveAnalysis() }
        let rawRanges = try await backend.diarize(samples: snapshot.samples).map { range in
            DiarizationRange(
                speakerID: range.speakerID,
                startOffset: range.startOffset + snapshot.startTime,
                endOffset: range.endOffset + snapshot.startTime,
                qualityScore: range.qualityScore
            )
        }
        guard generation == sessionGeneration else { return nil }
        let canonicalRanges = liveRegistry.canonicalize(rawRanges)
        mergeLiveRanges(canonicalRanges, replacingFrom: snapshot.startTime)
        return canonicalRanges
    }

    func finalize(systemAudioURL: URL) async throws -> [DiarizationRange] {
        await waitForLiveAnalysis()
        guard !modelPreparationFailed else {
            throw FluidAudioBackendError.modelsNotPrepared
        }
        isAnalyzingLiveWindow = true
        defer { finishLiveAnalysis() }
        let ranges = try await backend.diarize(fileURL: systemAudioURL)
        var finalRegistry = SpeakerIDRegistry()
        return finalRegistry.canonicalize(ranges)
    }

    func finalizeWithFallback(systemAudioURL: URL) async -> DiarizationFinalization {
        do {
            return DiarizationFinalization(
                ranges: try await finalize(systemAudioURL: systemAudioURL),
                isAuthoritative: true,
                warning: nil
            )
        } catch {
            return DiarizationFinalization(
                ranges: liveRanges,
                isAuthoritative: false,
                warning: liveRanges.isEmpty
                    ? "Whole-call speaker analysis failed. Transcript was saved without speaker separation."
                    : "Whole-call speaker analysis failed. Tentative speaker labels were preserved."
            )
        }
    }

    func currentLiveRanges() -> [DiarizationRange] {
        liveRanges
    }

    func reset() async {
        sessionGeneration += 1
        await waitForLiveAnalysis()
        await backend.resetSession()
        audioWindow.removeAll()
        liveRegistry = SpeakerIDRegistry()
        liveRanges.removeAll(keepingCapacity: false)
        nextAnalysisTime = nil
    }

    private func waitForLiveAnalysis() async {
        while isAnalyzingLiveWindow {
            await withCheckedContinuation { continuation in
                analysisWaiters.append(continuation)
            }
        }
    }

    private func finishLiveAnalysis() {
        isAnalyzingLiveWindow = false
        let waiters = analysisWaiters
        analysisWaiters.removeAll(keepingCapacity: false)
        for waiter in waiters { waiter.resume() }
    }

    private func mergeLiveRanges(_ ranges: [DiarizationRange], replacingFrom cutoff: TimeInterval) {
        liveRanges.removeAll { $0.endOffset > cutoff }
        liveRanges.append(contentsOf: ranges)
        liveRanges.sort { lhs, rhs in
            if lhs.startOffset == rhs.startOffset { return lhs.speakerID < rhs.speakerID }
            return lhs.startOffset < rhs.startOffset
        }
    }
}

final class FluidAudioDiarizationBackend: SpeakerDiarizationBackend, @unchecked Sendable {
    enum OfflineLoadingStrategy: Equatable {
        case preserveLocalAssets
        case repairFromNetwork
    }

    private let liveManager = DiarizerManager()
    private let offlineManager = OfflineDiarizerManager()
    private let modelDirectory: URL
    private var modelsPrepared = false

    init(modelDirectory: URL? = nil) {
        self.modelDirectory = modelDirectory
            ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
                .appendingPathComponent("Ears/Models/FluidAudio", isDirectory: true)
    }

    static func hasInstalledModels(in modelRoot: URL) -> Bool {
        let requiredPaths = [
            "speaker-diarization/pyannote_segmentation.mlmodelc/coremldata.bin",
            "speaker-diarization/wespeaker_v2.mlmodelc/coremldata.bin",
            "FluidAudio/speaker-diarization/Segmentation.mlmodelc/coremldata.bin",
            "FluidAudio/speaker-diarization/Embedding.mlmodelc/coremldata.bin",
            "FluidAudio/speaker-diarization/PldaRho.mlmodelc/coremldata.bin",
            "FluidAudio/speaker-diarization/FBank.mlmodelc/coremldata.bin",
            "FluidAudio/speaker-diarization/plda-parameters.json",
        ]
        return requiredPaths.allSatisfy { relativePath in
            FileManager.default.fileExists(
                atPath: modelRoot.appendingPathComponent(relativePath).path
            )
        }
    }

    static func offlineLoadingStrategy(allowDownload: Bool) -> OfflineLoadingStrategy {
        allowDownload ? .repairFromNetwork : .preserveLocalAssets
    }

    func prepareModels(allowDownload: Bool) async throws {
        modelsPrepared = false
        ModelHub.offlineMode = !allowDownload
        // Setup is the sole network-enabled path. Leave the SDK offline so its
        // internal recovery behavior cannot download during recording/finalization.
        defer { ModelHub.offlineMode = true }
        let modelRoot = modelDirectory.deletingLastPathComponent()
        guard allowDownload || Self.hasInstalledModels(in: modelRoot) else {
            throw FluidAudioBackendError.modelsNotInstalled
        }
        let models = try await DiarizerModels.downloadIfNeeded(to: modelDirectory)
        liveManager.initialize(models: models)
        switch Self.offlineLoadingStrategy(allowDownload: allowDownload) {
        case .repairFromNetwork:
            try await offlineManager.prepareModels(directory: modelDirectory)
        case .preserveLocalAssets:
            // OfflineDiarizerManager.prepareModels deletes the local repo when
            // its first load fails. Runtime preparation must never mutate the
            // setup-managed assets, so load and initialize them directly.
            let offlineModels = try await OfflineDiarizerModels.load(from: modelDirectory)
            offlineManager.initialize(models: offlineModels)
        }
        modelsPrepared = true
    }

    func diarize(samples: [Float]) async throws -> [DiarizationRange] {
        guard modelsPrepared else { throw FluidAudioBackendError.modelsNotPrepared }
        return map(try liveManager.performCompleteDiarization(samples))
    }

    func diarize(fileURL: URL) async throws -> [DiarizationRange] {
        guard modelsPrepared else { throw FluidAudioBackendError.modelsNotPrepared }
        return map(try await offlineManager.process(fileURL))
    }

    func resetSession() async {
        liveManager.speakerManager.reset()
    }

    private func map(_ result: DiarizationResult) -> [DiarizationRange] {
        result.segments.map { segment in
            DiarizationRange(
                speakerID: segment.speakerId,
                startOffset: TimeInterval(segment.startTimeSeconds),
                endOffset: TimeInterval(segment.endTimeSeconds),
                qualityScore: segment.qualityScore
            )
        }
    }
}

private enum FluidAudioBackendError: LocalizedError {
    case modelsNotInstalled
    case modelsNotPrepared

    var errorDescription: String? {
        switch self {
        case .modelsNotInstalled:
            "The local speaker diarization assets are missing or incomplete."
        case .modelsNotPrepared:
            "The local speaker diarization models could not be loaded."
        }
    }
}

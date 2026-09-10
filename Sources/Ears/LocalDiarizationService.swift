import EarsCore
import FluidAudio
import Foundation

/// Per-finalization knobs forwarded to the diarizer.
struct DiarizationOptions: Sendable, Equatable {
    /// Number of speakers on the diarized track. The Sortformer hybrid treats it as an
    /// upper bound on identities. FluidAudio VBx treats it as exact: in measurement its
    /// offline clusterer did not reliably respect min/max bounds and collapsed a room
    /// into one cluster unconstrained, so only an exact count separated the speakers.
    /// `nil` leaves clustering unconstrained.
    var expectedSpeakerCount: Int? = nil
}

protocol SpeakerDiarizationBackend: Sendable {
    func prepareModels(allowDownload: Bool) async throws
    func diarize(fileURL: URL, options: DiarizationOptions) async throws -> [DiarizationRange]
    func resetSession() async
    /// Stage timings of the most recent `diarize` call, when the backend measures them.
    func lastTimings() async -> DiarizationTimingReport?
}

extension SpeakerDiarizationBackend {
    func lastTimings() async -> DiarizationTimingReport? { nil }
}

struct DiarizationFinalization: Sendable {
    var ranges: [DiarizationRange]
    var isAuthoritative: Bool
    var warning: String?
    var timings: DiarizationTimingReport? = nil
}

/// Whole-call speaker analysis over one retained audio track. Model preparation
/// and finalization each hold the service busy so concurrent callers queue
/// rather than interleave across the actor's suspension points.
actor LocalDiarizationService {
    static let sampleRate = 16_000

    private let backend: any SpeakerDiarizationBackend
    private var isBusy = false
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private var modelPreparationFailed = false

    init(backend: any SpeakerDiarizationBackend = FluidAudioDiarizationBackend()) {
        self.backend = backend
    }

    static func modelsAreInstalled(in modelRoot: URL) -> Bool {
        FluidAudioDiarizationBackend.hasInstalledModels(in: modelRoot)
    }

    /// Whether the last preparation succeeded, so callers can tell a genuine
    /// analysis failure apart from models that were never available.
    var modelsPrepared: Bool { !modelPreparationFailed }

    func prepareModels(allowDownload: Bool = true) async throws {
        await waitUntilIdle()
        isBusy = true
        defer { finishWork() }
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

    func finalize(audioURL: URL, options: DiarizationOptions = DiarizationOptions()) async throws -> [DiarizationRange] {
        await waitUntilIdle()
        guard !modelPreparationFailed else {
            throw FluidAudioBackendError.modelsNotPrepared
        }
        isBusy = true
        defer { finishWork() }
        let ranges = try await backend.diarize(fileURL: audioURL, options: options)
        var finalRegistry = SpeakerIDRegistry()
        return finalRegistry.canonicalize(ranges)
    }

    static let noSpeechWarning =
        "Whole-call speaker analysis found no speech on the diarized track, so there were no speakers to separate."

    func finalizeWithFallback(audioURL: URL, options: DiarizationOptions = DiarizationOptions()) async -> DiarizationFinalization {
        do {
            let ranges = try await finalize(audioURL: audioURL, options: options)
            // An empty result is a completed analysis of a silent track, not a
            // failure: nothing to retain for a re-run, but the user should know.
            return DiarizationFinalization(
                ranges: ranges,
                isAuthoritative: true,
                warning: ranges.isEmpty ? Self.noSpeechWarning : nil,
                timings: await backend.lastTimings()
            )
        } catch let error as ExperimentalSortformerError where error.isWorkloadBound {
            // TSK-71: a refused workload is reported in its own words so the fallback
            // to the standard engine is visible, not folded into a generic failure.
            return DiarizationFinalization(
                ranges: [],
                isAuthoritative: false,
                warning: error.errorDescription
            )
        } catch {
            return DiarizationFinalization(
                ranges: [],
                isAuthoritative: false,
                warning: "Whole-call speaker analysis failed. Transcript was saved without speaker separation."
            )
        }
    }

    func reset() async {
        await waitUntilIdle()
        await backend.resetSession()
    }

    private func waitUntilIdle() async {
        while isBusy {
            await withCheckedContinuation { continuation in
                waiters.append(continuation)
            }
        }
    }

    private func finishWork() {
        isBusy = false
        let resumed = waiters
        waiters.removeAll(keepingCapacity: false)
        for waiter in resumed { waiter.resume() }
    }
}

final class FluidAudioDiarizationBackend: SpeakerDiarizationBackend, @unchecked Sendable {
    enum OfflineLoadingStrategy: Equatable {
        case preserveLocalAssets
        case repairFromNetwork
    }

    private let modelDirectory: URL
    /// `OfflineDiarizerManager` takes its configuration at construction, so the
    /// loaded models are cached here and a manager is built per finalization
    /// with that call's speaker-count constraint.
    private var offlineModels: OfflineDiarizerModels?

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

    static func offlineConfiguration(for options: DiarizationOptions) -> OfflineDiarizerConfig {
        var config = OfflineDiarizerConfig.default
        config.clustering.numSpeakers = options.expectedSpeakerCount
        return config
    }

    func prepareModels(allowDownload: Bool) async throws {
        offlineModels = nil
        ModelHub.offlineMode = !allowDownload
        // Setup is the sole network-enabled path. Leave the SDK offline so its
        // internal recovery behavior cannot download during recording/finalization.
        defer { ModelHub.offlineMode = true }
        let modelRoot = modelDirectory.deletingLastPathComponent()
        guard allowDownload || Self.hasInstalledModels(in: modelRoot) else {
            throw FluidAudioBackendError.modelsNotInstalled
        }
        switch Self.offlineLoadingStrategy(allowDownload: allowDownload) {
        case .repairFromNetwork:
            // The embedding/segmentation assets are shared with the Sortformer
            // hybrid engine and checked by `hasInstalledModels`; setup keeps them current.
            // Runtime preparation never loads them: only the offline set is used.
            _ = try await DiarizerModels.downloadIfNeeded(to: modelDirectory)
            try await OfflineDiarizerManager().prepareModels(directory: modelDirectory)
        case .preserveLocalAssets:
            // OfflineDiarizerManager.prepareModels deletes the local repo when
            // its first load fails. Runtime preparation must never mutate the
            // setup-managed assets, so load them directly.
            break
        }
        offlineModels = try await OfflineDiarizerModels.load(from: modelDirectory)
    }

    func diarize(fileURL: URL, options: DiarizationOptions) async throws -> [DiarizationRange] {
        guard let offlineModels else { throw FluidAudioBackendError.modelsNotPrepared }
        let manager = OfflineDiarizerManager(config: Self.offlineConfiguration(for: options))
        manager.initialize(models: offlineModels)
        do {
            return map(try await manager.process(fileURL))
        } catch OfflineDiarizationError.noSpeechDetected {
            // A silent track (an in-person session whose microphone delivered
            // nothing, or a call where nobody else spoke) is a valid result.
            return []
        }
    }

    func resetSession() async {}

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

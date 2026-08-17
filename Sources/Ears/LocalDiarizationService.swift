import EarsCore
import FluidAudio
import Foundation

protocol SpeakerDiarizationBackend: Sendable {
    func prepareModels() async throws
    func diarize(samples: [Float]) async throws -> [DiarizationRange]
    func diarize(fileURL: URL) async throws -> [DiarizationRange]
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

    init(backend: any SpeakerDiarizationBackend = FluidAudioDiarizationBackend()) {
        self.backend = backend
    }

    var bufferedSampleCount: Int { audioWindow.samples.count }

    func prepareModels() async throws {
        try await backend.prepareModels()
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
                warning: "Whole-call speaker analysis failed. Tentative speaker labels were preserved."
            )
        }
    }

    func currentLiveRanges() -> [DiarizationRange] {
        liveRanges
    }

    func reset() {
        sessionGeneration += 1
        audioWindow.removeAll()
        liveRegistry = SpeakerIDRegistry()
        liveRanges.removeAll(keepingCapacity: false)
        nextAnalysisTime = nil
    }

    private func waitForLiveAnalysis() async {
        guard isAnalyzingLiveWindow else { return }
        await withCheckedContinuation { continuation in
            analysisWaiters.append(continuation)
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
    private let liveManager = DiarizerManager()
    private let offlineManager = OfflineDiarizerManager()
    private let modelDirectory: URL

    init(modelDirectory: URL? = nil) {
        self.modelDirectory = modelDirectory
            ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
                .appendingPathComponent("Ears/Models/FluidAudio", isDirectory: true)
    }

    func prepareModels() async throws {
        let models = try await DiarizerModels.downloadIfNeeded(to: modelDirectory)
        liveManager.initialize(models: models)
        try await offlineManager.prepareModels(directory: modelDirectory)
    }

    func diarize(samples: [Float]) async throws -> [DiarizationRange] {
        map(try liveManager.performCompleteDiarization(samples))
    }

    func diarize(fileURL: URL) async throws -> [DiarizationRange] {
        map(try await offlineManager.process(fileURL))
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

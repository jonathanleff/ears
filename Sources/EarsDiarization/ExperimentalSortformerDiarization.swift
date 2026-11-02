import EarsCore
import FluidAudio
import Foundation
import os

public final class ExperimentalSortformerDiarizationBackend: SpeakerDiarizationBackend, @unchecked Sendable {
    static let clusteringThreshold: Float = 0.55
    /// Clusters lighter than this are absorbed into their nearest neighbour. Ten seconds
    /// erased any participant who mostly listened; three keeps a couple of clean replies.
    static let minimumClusterDuration: TimeInterval = 3
    static let minimumEmbeddingDuration: TimeInterval = 0.8
    static let maximumEmbeddingDuration: TimeInterval = 8
    /// Windows shorter than this do not vote in clustering; see `SortformerVotingPlan`.
    static let minimumVotingDuration: TimeInterval = 2
    static let sortformerConfig = SortformerConfig.highContextV2_1

    /// TSK-71 safe bounds. Ears validates 30–60 minute recordings; anything past four hours
    /// is refused before inference rather than explored blind. Inference memory grows only
    /// linearly with duration (6.2 GB peak footprint measured on a 193-minute track); the
    /// clustering cost is bounded by the window cap below, not by duration. Three hours cut
    /// off a 193-minute leadership meeting by 13 minutes. Windows are disjoint and at
    /// least 0.8 s, so a 60-minute call yields at most 4,500 and typically 500–2,000; 6,000
    /// needs more than 80 minutes of clean speech and bounds the distance matrix at 144 MB.
    /// See Development/DiarizationValidation.md for the measured clustering times behind the value.
    static let maximumAudioDuration: TimeInterval = 4 * 3600
    static let maximumEmbeddingWindowCount = 6000

    private static let logger = Logger(subsystem: "com.jonathan.ears", category: "diarization")

    private let sortformerDirectory: URL
    private let embeddingModelDirectory: URL
    private let sortformer = SortformerDiarizer(config: sortformerConfig)
    private let embeddingManager = DiarizerManager()
    private var prepared = false
    private var lastTimingReport: DiarizationTimingReport?

    public init(modelRoot: URL? = nil) {
        let root = modelRoot
            ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
                .appendingPathComponent("Ears/Models", isDirectory: true)
        sortformerDirectory = root.appendingPathComponent("SortformerAB", isDirectory: true)
        embeddingModelDirectory = root.appendingPathComponent("FluidAudio", isDirectory: true)
    }

    public static func hasInstalledModels(in modelRoot: URL) -> Bool {
        let model = "sortformer/v3/fp16/SortformerNvidiaHigh_v2.1.mlmodelc"
        let requiredPaths = [
            "sortformer/config.json",
            "\(model)/coremldata.bin",
            "\(model)/model0/coremldata.bin",
            "\(model)/model1/coremldata.bin",
        ]
        return requiredPaths.allSatisfy { relativePath in
            let url = modelRoot.appendingPathComponent(relativePath)
            guard let values = try? url.resourceValues(forKeys: [.fileSizeKey]),
                  let size = values.fileSize else { return false }
            return size > 0
        }
    }

    public func prepareModels(allowDownload: Bool) async throws {
        prepared = false
        ModelHub.offlineMode = !allowDownload
        defer { ModelHub.offlineMode = true }
        guard allowDownload || Self.hasInstalledModels(in: sortformerDirectory) else {
            throw ExperimentalSortformerError.modelsNotInstalled
        }
        let sortformerModels = try await SortformerModels.loadFromHuggingFace(
            config: Self.sortformerConfig,
            cacheDirectory: sortformerDirectory
        )
        sortformer.initialize(models: sortformerModels)
        let embeddingModels = try await DiarizerModels.downloadIfNeeded(to: embeddingModelDirectory)
        embeddingManager.initialize(models: embeddingModels)
        prepared = true
    }

    public func diarize(samples: [Float], maximumClusterCount: Int? = nil) async throws -> [DiarizationRange] {
        guard prepared else { throw ExperimentalSortformerError.modelsNotPrepared }
        return try performDiarization(samples: samples, maximumClusterCount: maximumClusterCount)
    }

    /// `expectedSpeakerCount` is an upper bound here: clustering never yields more identities
    /// than the count, but it may yield fewer. The rare no-clean-speech path returns raw
    /// Sortformer slots (at most four) and cannot apply the cap.
    public func diarize(fileURL: URL, options: DiarizationOptions) async throws -> [DiarizationRange] {
        guard prepared else { throw ExperimentalSortformerError.modelsNotPrepared }
        let samples = try AudioConverter(sampleRate: 16_000).resampleAudioFile(fileURL)
        return try performDiarization(samples: samples, maximumClusterCount: options.expectedSpeakerCount)
    }

    public func resetSession() async {
        sortformer.reset()
        embeddingManager.speakerManager.reset()
    }

    public func lastTimings() async -> DiarizationTimingReport? {
        lastTimingReport
    }

    static func validateWorkload(audioDuration: TimeInterval) throws {
        guard audioDuration <= maximumAudioDuration else {
            throw ExperimentalSortformerError.audioTooLong(duration: audioDuration, limit: maximumAudioDuration)
        }
    }

    static func validateWorkload(windowCount: Int) throws {
        guard windowCount <= maximumEmbeddingWindowCount else {
            throw ExperimentalSortformerError.tooManyEmbeddingWindows(
                count: windowCount,
                limit: maximumEmbeddingWindowCount
            )
        }
    }

    /// FluidAudio's high-context loader emits a chunk only when a full right context follows
    /// it, so without padding the final chunk of every recording (up to 27.2 s plus 3.2 s
    /// with this preset) is silently dropped and its speech ends up unattributed. Silence is
    /// appended to the next chunk boundary plus the right context and a one-second margin
    /// for mel framing; the resulting ranges are clipped back to the real duration.
    static func paddedSampleCount(for sampleCount: Int, config: SortformerConfig = sortformerConfig) -> Int {
        let frameSamples = config.subsamplingFactor * config.melStride
        let chunkSamples = config.chunkLen * frameSamples
        let rightContextSamples = config.chunkRightContext * frameSamples
        let chunks = max(1, (sampleCount + chunkSamples - 1) / chunkSamples)
        return chunks * chunkSamples + rightContextSamples + config.sampleRate
    }

    static func clipped(_ ranges: [DiarizationRange], to duration: TimeInterval) -> [DiarizationRange] {
        ranges.compactMap { range in
            guard range.startOffset < duration else { return nil }
            var clipped = range
            clipped.endOffset = min(range.endOffset, duration)
            return clipped
        }
    }

    static func planWindows(from ranges: [DiarizationRange]) -> [DiarizationRange] {
        SortformerSpanPlanner.singleSpeakerSpans(from: ranges).flatMap { span in
            SortformerSpanPlanner.embeddingWindows(
                for: span,
                minimum: minimumEmbeddingDuration,
                maximum: maximumEmbeddingDuration
            )
        }
    }

    private func performDiarization(samples: [Float], maximumClusterCount: Int?) throws -> [DiarizationRange] {
        let startedAt = ProcessInfo.processInfo.systemUptime
        let audioDuration = Double(samples.count) / 16_000
        try Self.validateWorkload(audioDuration: audioDuration)

        var padded = samples
        padded.append(contentsOf: repeatElement(0, count: Self.paddedSampleCount(for: samples.count) - samples.count))
        let timeline = try sortformer.processComplete(padded, sourceSampleRate: 16_000)
        padded = []
        let inferenceFinishedAt = ProcessInfo.processInfo.systemUptime
        let sortformerRanges = Self.clipped(
            timeline.speakers.flatMap { speakerIndex, speaker in
                speaker.finalizedSegments.map { segment in
                    DiarizationRange(
                        speakerID: "sortformer-\(speakerIndex)",
                        startOffset: TimeInterval(segment.startTime),
                        endOffset: TimeInterval(segment.endTime),
                        qualityScore: segment.activity
                    )
                }
            },
            to: audioDuration
        )
        .sorted { lhs, rhs in
            if lhs.startOffset == rhs.startOffset { return lhs.speakerID < rhs.speakerID }
            return lhs.startOffset < rhs.startOffset
        }

        let windows = Self.planWindows(from: sortformerRanges)
        try Self.validateWorkload(windowCount: windows.count)
        let spans = try extractEmbeddings(for: windows, samples: samples)
        let embeddingFinishedAt = ProcessInfo.processInfo.systemUptime

        var timings = DiarizationTimingReport(
            audioDuration: audioDuration,
            inference: inferenceFinishedAt - startedAt,
            embeddingWindowCount: spans.count,
            embeddingExtraction: embeddingFinishedAt - inferenceFinishedAt,
            clustering: 0,
            clusterCount: 0,
            total: embeddingFinishedAt - startedAt
        )
        guard !spans.isEmpty else {
            timings.clusterCount = Set(sortformerRanges.map(\.speakerID)).count
            record(timings)
            return sortformerRanges
        }

        let plan = SortformerVotingPlan.make(spans: spans, minimumVotingDuration: Self.minimumVotingDuration)
        let itemAssignments = ExperimentalSortformerClustering.assignments(
            embeddings: plan.items.map(\.embedding),
            durations: plan.items.map(\.duration),
            threshold: Self.clusteringThreshold,
            minimumClusterDuration: Self.minimumClusterDuration,
            maximumClusterCount: maximumClusterCount
        )
        let assignments = plan.windowItems.map { itemAssignments[$0] }
        let clusteringFinishedAt = ProcessInfo.processInfo.systemUptime
        let index = EmbeddingSpanIndex(candidates: spans)
        let ranges = sortformerRanges.map { range in
            let cluster = index.bestIndex(for: range).map { assignments[$0] } ?? -1
            return DiarizationRange(
                speakerID: "hybrid-\(cluster)",
                startOffset: range.startOffset,
                endOffset: range.endOffset,
                qualityScore: range.qualityScore
            )
        }
        timings.clustering = clusteringFinishedAt - embeddingFinishedAt
        timings.clusterCount = Set(assignments).count
        timings.total = ProcessInfo.processInfo.systemUptime - startedAt
        record(timings)
        Self.writeDebugDumpIfRequested(sortformerRanges: sortformerRanges, spans: spans, assignments: assignments)
        return ranges
    }

    /// Developer aid: with `EARS_SORTFORMER_DEBUG_DUMP=<file.json>` set, writes the raw
    /// Sortformer slot ranges, every embedding window with its vector, and the cluster
    /// assignments, so thresholds and caps can be explored offline without rerunning models.
    private static func writeDebugDumpIfRequested(
        sortformerRanges: [DiarizationRange],
        spans: [ExperimentalSortformerEmbeddingSpan],
        assignments: [Int]
    ) {
        guard let path = ProcessInfo.processInfo.environment["EARS_SORTFORMER_DEBUG_DUMP"], !path.isEmpty else { return }
        struct Window: Encodable {
            var slot: String
            var start: TimeInterval
            var end: TimeInterval
            var cluster: Int
            var embedding: [Float]
        }
        struct Dump: Encodable {
            var sortformerRanges: [DiarizationRange]
            var windows: [Window]
        }
        let dump = Dump(
            sortformerRanges: sortformerRanges,
            windows: spans.enumerated().map { index, span in
                Window(
                    slot: span.sourceSpeakerID,
                    start: span.startOffset,
                    end: span.endOffset,
                    cluster: assignments[index],
                    embedding: span.embedding
                )
            }
        )
        do {
            try JSONEncoder().encode(dump).write(to: URL(fileURLWithPath: path))
        } catch {
            logger.error("Sortformer debug dump failed: \(error.localizedDescription, privacy: .public)")
        }
    }

    private func extractEmbeddings(
        for windows: [DiarizationRange],
        samples: [Float]
    ) throws -> [ExperimentalSortformerEmbeddingSpan] {
        try windows.map { window in
            let lower = max(0, Int((window.startOffset * 16_000).rounded(.down)))
            let upper = min(samples.count, Int((window.endOffset * 16_000).rounded(.up)))
            return ExperimentalSortformerEmbeddingSpan(
                sourceSpeakerID: window.speakerID,
                startOffset: window.startOffset,
                endOffset: window.endOffset,
                embedding: try embeddingManager.extractSpeakerEmbedding(from: Array(samples[lower..<upper]))
            )
        }
    }

    private func record(_ timings: DiarizationTimingReport) {
        lastTimingReport = timings
        let line = String(
            format: "SORTFORMER_DIARIZATION_METRICS audio_s=%.1f inference_s=%.2f windows=%d embedding_s=%.2f clustering_s=%.3f clusters=%d total_s=%.2f rtf=%.3f",
            timings.audioDuration,
            timings.inference,
            timings.embeddingWindowCount,
            timings.embeddingExtraction,
            timings.clustering,
            timings.clusterCount,
            timings.total,
            timings.realTimeFactor
        )
        print(line)
        Self.logger.info("\(line, privacy: .public)")
    }
}

public enum ExperimentalSortformerError: LocalizedError, Equatable {
    case modelsNotInstalled
    case modelsNotPrepared
    case audioTooLong(duration: TimeInterval, limit: TimeInterval)
    case tooManyEmbeddingWindows(count: Int, limit: Int)

    /// The TSK-71 safe-bound refusals, which are reported to the user verbatim so a fallback
    /// to the standard engine is never silent.
    public var isWorkloadBound: Bool {
        switch self {
        case .audioTooLong, .tooManyEmbeddingWindows: true
        case .modelsNotInstalled, .modelsNotPrepared: false
        }
    }

    public var errorDescription: String? {
        switch self {
        case .modelsNotInstalled:
            "The Sortformer speaker model is not installed. Choose Download and Verify Model in Settings."
        case .modelsNotPrepared:
            "The Sortformer speaker model could not be loaded."
        case let .audioTooLong(duration, limit):
            "Sortformer speaker analysis was skipped: \(Int(duration / 60)) minutes of audio exceed the \(Int(limit / 60))-minute safe bound."
        case let .tooManyEmbeddingWindows(count, limit):
            "Sortformer speaker analysis was skipped: \(count.formatted()) speaker windows exceed the \(limit.formatted())-window safe bound."
        }
    }
}

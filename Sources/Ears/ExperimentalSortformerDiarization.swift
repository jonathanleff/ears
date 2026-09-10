import EarsCore
import FluidAudio
import Foundation

struct ExperimentalSortformerEmbeddingSpan: Sendable {
    var sourceSpeakerID: String
    var startOffset: TimeInterval
    var endOffset: TimeInterval
    var embedding: [Float]

    var duration: TimeInterval { endOffset - startOffset }
}

enum ExperimentalSortformerClustering {
    private struct Cluster {
        var members: [Int]
        var centroid: [Float]
        var weight: TimeInterval
    }

    static func assignments(
        embeddings: [[Float]],
        durations: [TimeInterval],
        threshold: Float,
        minimumClusterDuration: TimeInterval
    ) -> [Int] {
        guard !embeddings.isEmpty, embeddings.count == durations.count else { return [] }
        var clusters = embeddings.indices.map { index in
            Cluster(members: [index], centroid: normalized(embeddings[index]), weight: durations[index])
        }
        while clusters.count > 1, let closest = closestPair(in: clusters), closest.distance <= threshold {
            merge(source: closest.right, into: closest.left, clusters: &clusters)
        }
        while clusters.count > 1,
              let source = clusters.indices.min(by: { clusters[$0].weight < clusters[$1].weight }),
              clusters[source].weight < minimumClusterDuration {
            let destination = clusters.indices
                .filter { $0 != source }
                .min {
                    cosineDistance(clusters[source].centroid, clusters[$0].centroid)
                        < cosineDistance(clusters[source].centroid, clusters[$1].centroid)
                }!
            merge(source: source, into: destination, clusters: &clusters)
        }
        var result = [Int](repeating: -1, count: embeddings.count)
        for (clusterIndex, cluster) in clusters.enumerated() {
            for member in cluster.members { result[member] = clusterIndex }
        }
        return result
    }

    private static func closestPair(in clusters: [Cluster]) -> (left: Int, right: Int, distance: Float)? {
        var best: (left: Int, right: Int, distance: Float)?
        for left in clusters.indices {
            for right in clusters.indices where right > left {
                let distance = cosineDistance(clusters[left].centroid, clusters[right].centroid)
                if best == nil || distance < best!.distance { best = (left, right, distance) }
            }
        }
        return best
    }

    private static func merge(source: Int, into destination: Int, clusters: inout [Cluster]) {
        let sourceCluster = clusters[source]
        let destinationCluster = clusters[destination]
        let totalWeight = sourceCluster.weight + destinationCluster.weight
        let centroid = normalized(zip(sourceCluster.centroid, destinationCluster.centroid).map { pair in
            Float(
                (Double(pair.0) * sourceCluster.weight + Double(pair.1) * destinationCluster.weight)
                    / totalWeight
            )
        })
        clusters[destination] = Cluster(
            members: destinationCluster.members + sourceCluster.members,
            centroid: centroid,
            weight: totalWeight
        )
        clusters.remove(at: source)
    }

    private static func normalized(_ vector: [Float]) -> [Float] {
        let magnitude = sqrt(vector.reduce(Float.zero) { $0 + $1 * $1 })
        guard magnitude > 0 else { return vector }
        return vector.map { $0 / magnitude }
    }

    private static func cosineDistance(_ lhs: [Float], _ rhs: [Float]) -> Float {
        1 - zip(lhs, rhs).reduce(Float.zero) { $0 + $1.0 * $1.1 }
    }
}

final class ExperimentalSortformerDiarizationBackend: SpeakerDiarizationBackend, @unchecked Sendable {
    static let clusteringThreshold: Float = 0.55
    static let minimumClusterDuration: TimeInterval = 10
    static let minimumEmbeddingDuration: TimeInterval = 0.8
    static let maximumEmbeddingDuration: TimeInterval = 8

    private let sortformerDirectory: URL
    private let embeddingModelDirectory: URL
    private let sortformer = SortformerDiarizer(config: .highContextV2_1)
    private let embeddingManager = DiarizerManager()
    private var prepared = false

    init(modelRoot: URL? = nil) {
        let root = modelRoot
            ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
                .appendingPathComponent("Ears/Models", isDirectory: true)
        sortformerDirectory = root.appendingPathComponent("SortformerAB", isDirectory: true)
        embeddingModelDirectory = root.appendingPathComponent("FluidAudio", isDirectory: true)
    }

    static func hasInstalledModels(in modelRoot: URL) -> Bool {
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

    func prepareModels(allowDownload: Bool) async throws {
        prepared = false
        ModelHub.offlineMode = !allowDownload
        defer { ModelHub.offlineMode = true }
        guard allowDownload || Self.hasInstalledModels(in: sortformerDirectory) else {
            throw ExperimentalSortformerError.modelsNotInstalled
        }
        let sortformerModels = try await SortformerModels.loadFromHuggingFace(
            config: .highContextV2_1,
            cacheDirectory: sortformerDirectory
        )
        sortformer.initialize(models: sortformerModels)
        let embeddingModels = try await DiarizerModels.downloadIfNeeded(to: embeddingModelDirectory)
        embeddingManager.initialize(models: embeddingModels)
        prepared = true
    }

    func diarize(samples: [Float]) async throws -> [DiarizationRange] {
        guard prepared else { throw ExperimentalSortformerError.modelsNotPrepared }
        return try performDiarization(samples: samples)
    }

    /// The Sortformer hybrid has no speaker-count constraint; `options` is ignored.
    func diarize(fileURL: URL, options: DiarizationOptions) async throws -> [DiarizationRange] {
        guard prepared else { throw ExperimentalSortformerError.modelsNotPrepared }
        let samples = try AudioConverter(sampleRate: 16_000).resampleAudioFile(fileURL)
        return try performDiarization(samples: samples)
    }

    func resetSession() async {
        sortformer.reset()
        embeddingManager.speakerManager.reset()
    }

    private func performDiarization(samples: [Float]) throws -> [DiarizationRange] {
        let timeline = try sortformer.processComplete(samples, sourceSampleRate: 16_000)
        let sortformerRanges = timeline.speakers.flatMap { speakerIndex, speaker in
            speaker.finalizedSegments.map { segment in
                DiarizationRange(
                    speakerID: "sortformer-\(speakerIndex)",
                    startOffset: TimeInterval(segment.startTime),
                    endOffset: TimeInterval(segment.endTime),
                    qualityScore: segment.activity
                )
            }
        }
        .sorted { lhs, rhs in
            if lhs.startOffset == rhs.startOffset { return lhs.speakerID < rhs.speakerID }
            return lhs.startOffset < rhs.startOffset
        }
        let spans = try embeddingSpans(from: sortformerRanges, samples: samples)
        guard !spans.isEmpty else { return sortformerRanges }
        let assignments = ExperimentalSortformerClustering.assignments(
            embeddings: spans.map(\.embedding),
            durations: spans.map(\.duration),
            threshold: Self.clusteringThreshold,
            minimumClusterDuration: Self.minimumClusterDuration
        )
        return sortformerRanges.map { range in
            let index = bestEmbeddingIndex(for: range, candidates: spans)
            let cluster = index.map { assignments[$0] } ?? -1
            return DiarizationRange(
                speakerID: "hybrid-\(cluster)",
                startOffset: range.startOffset,
                endOffset: range.endOffset,
                qualityScore: range.qualityScore
            )
        }
    }

    private func embeddingSpans(
        from ranges: [DiarizationRange],
        samples: [Float]
    ) throws -> [ExperimentalSortformerEmbeddingSpan] {
        try singleSpeakerSpans(from: ranges).flatMap { span in
            try embeddingWindows(for: span).map { window in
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
    }

    private func singleSpeakerSpans(from ranges: [DiarizationRange]) -> [DiarizationRange] {
        let boundaries = Set(ranges.flatMap { [$0.startOffset, $0.endOffset] }).sorted()
        return zip(boundaries, boundaries.dropFirst()).compactMap { start, end in
            guard end - start >= 0.5 else { return nil }
            let midpoint = (start + end) / 2
            let active = ranges.filter { $0.startOffset < midpoint && $0.endOffset > midpoint }
            guard active.count == 1, let source = active.first else { return nil }
            return DiarizationRange(
                speakerID: source.speakerID,
                startOffset: start,
                endOffset: end,
                qualityScore: source.qualityScore
            )
        }
    }

    private func embeddingWindows(for span: DiarizationRange) -> [DiarizationRange] {
        guard span.endOffset - span.startOffset >= Self.minimumEmbeddingDuration else { return [] }
        var windows: [DiarizationRange] = []
        var start = span.startOffset
        while span.endOffset - start > Self.maximumEmbeddingDuration {
            windows.append(DiarizationRange(
                speakerID: span.speakerID,
                startOffset: start,
                endOffset: start + Self.maximumEmbeddingDuration,
                qualityScore: span.qualityScore
            ))
            start += Self.maximumEmbeddingDuration
        }
        if span.endOffset - start >= Self.minimumEmbeddingDuration {
            windows.append(DiarizationRange(
                speakerID: span.speakerID,
                startOffset: start,
                endOffset: span.endOffset,
                qualityScore: span.qualityScore
            ))
        } else if !windows.isEmpty {
            windows[windows.count - 1].endOffset = span.endOffset
        }
        return windows
    }

    private func bestEmbeddingIndex(
        for range: DiarizationRange,
        candidates: [ExperimentalSortformerEmbeddingSpan]
    ) -> Int? {
        let sameSlot = candidates.indices.filter { candidates[$0].sourceSpeakerID == range.speakerID }
        let pool = sameSlot.isEmpty ? Array(candidates.indices) : sameSlot
        let midpoint = (range.startOffset + range.endOffset) / 2
        return pool.min { lhs, rhs in
            embeddingDistance(candidates[lhs], from: midpoint)
                < embeddingDistance(candidates[rhs], from: midpoint)
        }
    }

    private func embeddingDistance(
        _ span: ExperimentalSortformerEmbeddingSpan,
        from time: TimeInterval
    ) -> TimeInterval {
        if span.startOffset <= time, span.endOffset >= time { return 0 }
        return min(abs(time - span.startOffset), abs(time - span.endOffset))
    }
}

private enum ExperimentalSortformerError: LocalizedError {
    case modelsNotInstalled
    case modelsNotPrepared

    var errorDescription: String? {
        switch self {
        case .modelsNotInstalled:
            "The optional Sortformer beta model is not installed."
        case .modelsNotPrepared:
            "The optional Sortformer beta model could not be loaded."
        }
    }
}

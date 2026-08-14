import EarsCore
import Foundation
import WhisperKit

actor LocalTranscriptionService {
    static let modelName = "large-v3-v20240930_626MB"
    static let sampleRate = 16_000

    private var engines: [AudioSource: WhisperKit] = [:]
    private var windows: [AudioSource: RollingAudioWindow] = [
        .me: RollingAudioWindow(sampleRate: sampleRate),
        .others: RollingAudioWindow(sampleRate: sampleRate),
    ]
    private var latestTimes: [AudioSource: TimeInterval] = [.me: 0, .others: 0]
    private var lastDecodeTimes: [AudioSource: TimeInterval] = [.me: 0, .others: 0]
    private var stabilizer = SegmentStabilizer(overlap: 2)
    private let modelDirectory: URL
    private var loadedFolder: URL?

    init(modelDirectory: URL) {
        self.modelDirectory = modelDirectory
    }

    static func downloadModel(to directory: URL, progress: @escaping @Sendable (Double) -> Void) async throws -> URL {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return try await WhisperKit.download(variant: modelName, downloadBase: directory) { value in
            progress(value.fractionCompleted)
        }
    }

    func load(modelFolder: URL) async throws {
        if loadedFolder == modelFolder, engines.count == AudioSource.allCases.count { return }
        var loaded: [AudioSource: WhisperKit] = [:]
        for source in AudioSource.allCases {
            let config = WhisperKitConfig(
                model: Self.modelName,
                downloadBase: modelDirectory,
                modelFolder: modelFolder.path,
                verbose: false,
                prewarm: source == .me,
                load: true,
                download: false
            )
            loaded[source] = try await WhisperKit(config)
        }
        engines = loaded
        loadedFolder = modelFolder
    }

    func reset() {
        windows = [
            .me: RollingAudioWindow(sampleRate: Self.sampleRate),
            .others: RollingAudioWindow(sampleRate: Self.sampleRate),
        ]
        latestTimes = [.me: 0, .others: 0]
        lastDecodeTimes = [.me: 0, .others: 0]
        stabilizer = SegmentStabilizer(overlap: 2)
    }

    func ingest(_ chunk: AudioChunk) async throws -> [TranscriptSegment]? {
        windows[chunk.source, default: RollingAudioWindow(sampleRate: Self.sampleRate)]
            .append(chunk.samples, at: chunk.timestamp)
        let duration = Double(chunk.samples.count) / Double(Self.sampleRate)
        latestTimes[chunk.source] = max(latestTimes[chunk.source] ?? 0, chunk.timestamp + duration)
        let latest = latestTimes[chunk.source] ?? 0
        guard latest - (lastDecodeTimes[chunk.source] ?? 0) >= 8 else { return nil }
        lastDecodeTimes[chunk.source] = latest
        let result = try await decode(source: chunk.source, forceFinal: false)
        trimToOverlap(source: chunk.source)
        return result
    }

    func finalize() async throws -> [TranscriptSegment] {
        for source in AudioSource.allCases {
            _ = try await decode(source: source, forceFinal: true)
        }
        return stabilizer.finalSegments
    }

    func recover(microphoneURL: URL, systemURL: URL) async throws -> [TranscriptSegment] {
        var recovered: [TranscriptSegment] = []
        var readableSourceCount = 0
        let options = DecodingOptions(
            language: "en",
            temperatureFallbackCount: 2,
            skipSpecialTokens: true,
            wordTimestamps: true,
            suppressBlank: true,
            noSpeechThreshold: 0.3,
            concurrentWorkerCount: 1,
            chunkingStrategy: .vad
        )
        for (source, url) in [(AudioSource.me, microphoneURL), (.others, systemURL)] {
            guard FileManager.default.fileExists(atPath: url.path), let engine = engines[source] else { continue }
            readableSourceCount += 1
            let results = try await engine.transcribe(audioPath: url.path, decodeOptions: options)
            recovered.append(contentsOf: results.flatMap(\.segments).filter {
                $0.noSpeechProb < 0.5 && !TranscriptSanitizer.clean($0.text).isEmpty
            }.map {
                TranscriptSegment(
                    source: source,
                    startOffset: Double($0.start),
                    endOffset: Double($0.end),
                    text: $0.text,
                    isFinal: true
                )
            })
        }
        guard readableSourceCount > 0 else { throw LocalTranscriptionError.noRecoveryAudio }
        return recovered.sorted { $0.startOffset < $1.startOffset }
    }

    private func decode(source: AudioSource, forceFinal: Bool) async throws -> [TranscriptSegment] {
        guard let engine = engines[source] else { throw NSError(domain: "Ears", code: 1, userInfo: [NSLocalizedDescriptionKey: "The local model is not loaded."]) }
        guard let rollingWindow = windows[source], !rollingWindow.samples.isEmpty else { return stabilizer.visibleSegments }
        let snapshot = rollingWindow.suffix(maxDuration: 10)
        let windowStart = snapshot.startTime
        let window = snapshot.samples
        guard AudioActivityDetector.hasAudibleSignal(window) else {
            return stabilizer.update(
                source: source,
                candidates: [],
                latestAudioTime: latestTimes[source] ?? 0,
                forceFinal: forceFinal
            )
        }
        let options = DecodingOptions(
            language: "en",
            temperatureFallbackCount: 2,
            skipSpecialTokens: true,
            wordTimestamps: true,
            suppressBlank: true,
            noSpeechThreshold: 0.3,
            concurrentWorkerCount: 1,
            chunkingStrategy: .vad
        )
        let results = try await engine.transcribe(audioArray: window, decodeOptions: options)
        let candidates = results.flatMap(\.segments).filter {
            $0.noSpeechProb < 0.5 && !TranscriptSanitizer.clean($0.text).isEmpty
        }.map {
            TranscriptSegment(
                source: source,
                startOffset: windowStart + Double($0.start),
                endOffset: windowStart + Double($0.end),
                text: $0.text,
                isFinal: forceFinal
            )
        }
        return stabilizer.update(
            source: source,
            candidates: candidates,
            latestAudioTime: latestTimes[source] ?? 0,
            forceFinal: forceFinal
        )
    }

    private func trimToOverlap(source: AudioSource) {
        windows[source]?.trim(keeping: 2)
    }
}

private enum LocalTranscriptionError: LocalizedError {
    case noRecoveryAudio

    var errorDescription: String? {
        "The temporary recovery audio is missing or unreadable."
    }
}

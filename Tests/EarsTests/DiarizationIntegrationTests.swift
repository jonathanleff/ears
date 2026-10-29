import AVFoundation
import EarsCore
import Foundation
import Testing
@testable import Ears
@testable import EarsDiarization

private func twoSpeakerFixtureSamples() throws -> [Float] {
    let fixture = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .appendingPathComponent("Fixtures/diarization-two-speakers.wav")
    #expect(FileManager.default.fileExists(atPath: fixture.path), "Run Scripts/generate-diarization-fixture.swift first.")
    let audioFile = try AVAudioFile(forReading: fixture)
    let buffer = AVAudioPCMBuffer(
        pcmFormat: audioFile.processingFormat,
        frameCapacity: AVAudioFrameCount(audioFile.length)
    )!
    try audioFile.read(into: buffer)
    return Array(UnsafeBufferPointer(
        start: buffer.floatChannelData![0],
        count: Int(buffer.frameLength)
    ))
}

// TSK-71: A 30–60 minute recording finalizes faster than real time end to end (opt-in).
// Tiles the two-speaker fixture to EARS_LONG_FIXTURE_MINUTES (default 45), or diarizes a
// real retained track when EARS_LONG_FIXTURE_AUDIO points at one. Wrap the command in
// `/usr/bin/time -l` to capture peak RSS for Development/DiarizationValidation.md.
@Test func realExperimentalSortformerLongRecordingStaysUnderRealTime() async throws {
    let environment = ProcessInfo.processInfo.environment
    guard environment["EARS_RUN_SORTFORMER_LONG_BENCHMARK"] == "1" else { return }

    let backend = ExperimentalSortformerDiarizationBackend()
    try await backend.prepareModels(allowDownload: false)
    let ranges: [DiarizationRange]
    let audioDuration: TimeInterval
    let startedAt = ProcessInfo.processInfo.systemUptime
    if let path = environment["EARS_LONG_FIXTURE_AUDIO"] {
        let url = URL(fileURLWithPath: path)
        let file = try AVAudioFile(forReading: url)
        audioDuration = Double(file.length) / file.processingFormat.sampleRate
        ranges = try await backend.diarize(fileURL: url, options: DiarizationOptions())
    } else {
        let minutes = Double(environment["EARS_LONG_FIXTURE_MINUTES"] ?? "") ?? 45
        let fixtureSamples = try twoSpeakerFixtureSamples()
        let tiles = max(1, Int((minutes * 60 * 16_000 / Double(fixtureSamples.count)).rounded(.up)))
        var samples: [Float] = []
        samples.reserveCapacity(fixtureSamples.count * tiles)
        for _ in 0..<tiles { samples.append(contentsOf: fixtureSamples) }
        audioDuration = Double(samples.count) / 16_000
        ranges = try await backend.diarize(samples: samples)
    }
    let elapsed = ProcessInfo.processInfo.systemUptime - startedAt
    let timings = await backend.lastTimings()

    print(String(
        format: "SORTFORMER_LONG_METRICS audio_s=%.1f total_s=%.2f rtf=%.3f inference_s=%.2f windows=%d embedding_s=%.2f clustering_ms=%.1f clusters=%d",
        audioDuration,
        elapsed,
        elapsed / audioDuration,
        timings?.inference ?? 0,
        timings?.embeddingWindowCount ?? 0,
        timings?.embeddingExtraction ?? 0,
        (timings?.clustering ?? 0) * 1000,
        timings?.clusterCount ?? 0
    ))
    #expect(timings != nil)
    #expect(elapsed < audioDuration)
    #expect(Set(ranges.map(\.speakerID)).count >= 2)
    #expect(ranges.allSatisfy { $0.startOffset >= 0 && $0.endOffset > $0.startOffset })
    #expect((timings?.embeddingWindowCount ?? 0) <= ExperimentalSortformerDiarizationBackend.maximumEmbeddingWindowCount)
}

// This intentionally installs, then offline-loads, the real Core ML models and is opt-in for local validation.
@Test func realModelDiarizationDetectsTwoFixtureSpeakers() async throws {
    guard ProcessInfo.processInfo.environment["EARS_RUN_DIARIZATION_INTEGRATION"] == "1" else { return }
    let fixture = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .appendingPathComponent("Fixtures/diarization-two-speakers.wav")
    #expect(FileManager.default.fileExists(atPath: fixture.path), "Run Scripts/generate-diarization-fixture.swift first.")

    let installer = FluidAudioDiarizationBackend()
    try await installer.prepareModels(allowDownload: true)
    let backend = FluidAudioDiarizationBackend()
    try await backend.prepareModels(allowDownload: false)
    let audioFile = try AVAudioFile(forReading: fixture)
    let buffer = AVAudioPCMBuffer(
        pcmFormat: audioFile.processingFormat,
        frameCapacity: AVAudioFrameCount(audioFile.length)
    )!
    try audioFile.read(into: buffer)
    let samples = Array(UnsafeBufferPointer(
        start: buffer.floatChannelData![0],
        count: Int(buffer.frameLength)
    ))
    let offlineStartedAt = ProcessInfo.processInfo.systemUptime
    let ranges = try await backend.diarize(fileURL: fixture, options: DiarizationOptions())
    let offlineElapsed = ProcessInfo.processInfo.systemUptime - offlineStartedAt
    let audioDuration = Double(samples.count) / Double(LocalDiarizationService.sampleRate)
    // TSK-207: an exact speaker count is honored by the offline clusterer.
    let constrained = try await backend.diarize(
        fileURL: fixture,
        options: DiarizationOptions(expectedSpeakerCount: 2)
    )

    #expect(Set(ranges.map(\.speakerID)).count >= 2)
    #expect(ranges.allSatisfy { $0.startOffset >= 0 && $0.endOffset > $0.startOffset })
    #expect(Set(constrained.map(\.speakerID)).count == 2)
    #expect(offlineElapsed < audioDuration)
    print(String(format: "DIARIZATION_METRICS offline_elapsed=%.3fs duration=%.3fs rtf=%.3f", offlineElapsed, audioDuration, offlineElapsed / audioDuration))
}

// TS-B8: The optional Sortformer/embedding hybrid produces timestamped multi-speaker ranges.
@Test func realExperimentalSortformerHybridDetectsTwoFixtureSpeakers() async throws {
    guard ProcessInfo.processInfo.environment["EARS_RUN_SORTFORMER_INTEGRATION"] == "1" else { return }
    let fixture = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .appendingPathComponent("Fixtures/diarization-two-speakers.wav")
    #expect(FileManager.default.fileExists(atPath: fixture.path), "Run Scripts/generate-diarization-fixture.swift first.")

    let backend = ExperimentalSortformerDiarizationBackend()
    try await backend.prepareModels(allowDownload: false)
    let audioFile = try AVAudioFile(forReading: fixture)
    let buffer = AVAudioPCMBuffer(
        pcmFormat: audioFile.processingFormat,
        frameCapacity: AVAudioFrameCount(audioFile.length)
    )!
    try audioFile.read(into: buffer)
    let fixtureSamples = Array(UnsafeBufferPointer(
        start: buffer.floatChannelData![0],
        count: Int(buffer.frameLength)
    ))
    // High-context Sortformer needs more than its ~30-second right-context window.
    let ranges = try await backend.diarize(samples: fixtureSamples + fixtureSamples + fixtureSamples)

    #expect(Set(ranges.map(\.speakerID)).count >= 2)
    #expect(ranges.allSatisfy { $0.startOffset >= 0 && $0.endOffset > $0.startOffset })
}

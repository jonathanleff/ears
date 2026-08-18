import AVFoundation
import Foundation
import Testing
@testable import Ears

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
    let windowSize = 10 * LocalDiarizationService.sampleRate
    let stepSize = 2 * LocalDiarizationService.sampleRate
    var liveLatencies: [TimeInterval] = []
    if samples.count >= windowSize {
        // Exclude one cold Core ML invocation, matching the long-run P95 acceptance measurement.
        _ = try await backend.diarize(samples: Array(samples[0..<windowSize]))
        for start in stride(from: 0, through: samples.count - windowSize, by: stepSize) {
            let startedAt = ProcessInfo.processInfo.systemUptime
            _ = try await backend.diarize(samples: Array(samples[start..<(start + windowSize)]))
            liveLatencies.append(ProcessInfo.processInfo.systemUptime - startedAt)
        }
    }
    let offlineStartedAt = ProcessInfo.processInfo.systemUptime
    let ranges = try await backend.diarize(fileURL: fixture)
    let offlineElapsed = ProcessInfo.processInfo.systemUptime - offlineStartedAt
    let audioDuration = Double(samples.count) / Double(LocalDiarizationService.sampleRate)
    let sortedLatencies = liveLatencies.sorted()
    let p95Index = max(0, Int(ceil(Double(sortedLatencies.count) * 0.95)) - 1)
    let liveP95 = sortedLatencies.isEmpty ? 0 : sortedLatencies[p95Index]

    #expect(Set(ranges.map(\.speakerID)).count >= 2)
    #expect(ranges.allSatisfy { $0.startOffset >= 0 && $0.endOffset > $0.startOffset })
    #expect(liveP95 < LocalDiarizationService.liveCadence)
    #expect(offlineElapsed < audioDuration)
    print(String(format: "DIARIZATION_METRICS live_p95=%.3fs offline_elapsed=%.3fs duration=%.3fs rtf=%.3f", liveP95, offlineElapsed, audioDuration, offlineElapsed / audioDuration))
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

import AVFoundation
import EarsCore
import Foundation
import Testing
@testable import Ears

private actor SmokeFinalizationProgress {
    var started = false
    var finished = false
    func markStarted() { started = true }
    func markFinished() { finished = true }
}

// Opt in with installed models and two synthetic 16 kHz mono float WAV fixtures.
// This exercises real inference overlap; microphone/system capture still needs a live UI test.
@Test func realModelsTranscribeNextMeetingWhilePreviousMeetingFinalizes() async throws {
    let environment = ProcessInfo.processInfo.environment
    guard environment["EARS_RUN_BACKGROUND_SMOKE"] == "1" else { return }
    let modelFolder = URL(fileURLWithPath: try #require(environment["EARS_TEST_MODEL_FOLDER"]))
    let fixtureRoot = URL(fileURLWithPath: try #require(environment["EARS_SMOKE_FIXTURE_ROOT"]))
    let firstURL = fixtureRoot.appendingPathComponent("first.wav")
    let secondURL = fixtureRoot.appendingPathComponent("second.wav")
    let first = LocalTranscriptionService(modelDirectory: modelFolder)
    let second = LocalTranscriptionService(modelDirectory: modelFolder)
    let startedAt = ProcessInfo.processInfo.systemUptime
    try await first.load(modelFolder: modelFolder)
    await first.reset(context: CallContext(vocabulary: ["orchard", "apples"]))
    try await second.load(modelFolder: modelFolder)
    await second.reset(context: CallContext(vocabulary: ["satellite", "orbit"]))
    let loadedAt = ProcessInfo.processInfo.systemUptime

    let audio = try AVAudioFile(forReading: secondURL)
    let buffer = try #require(AVAudioPCMBuffer(
        pcmFormat: audio.processingFormat, frameCapacity: AVAudioFrameCount(audio.length)
    ))
    try audio.read(into: buffer)
    #expect(audio.processingFormat.sampleRate == 16_000)
    let samples = Array(UnsafeBufferPointer(
        start: try #require(buffer.floatChannelData?[0]), count: Int(buffer.frameLength)
    ))
    let progress = SmokeFinalizationProgress()
    let finalizingFirst = Task {
        await progress.markStarted()
        let result = try await first.finalize(systemAudioURL: firstURL)
        await progress.markFinished()
        return result
    }
    while !(await progress.started) { await Task.yield() }
    let overlapped = !(await progress.finished)
    #expect(overlapped, "First meeting must still be finalizing when the second begins ingesting audio")
    var liveSecond: [TranscriptSegment] = []
    for offset in stride(from: 0, to: samples.count, by: 16_000) {
        if let segments = try await second.ingest(AudioChunk(
            source: .others,
            samples: Array(samples[offset..<min(offset + 16_000, samples.count)]),
            timestamp: Double(offset) / 16_000
        )) {
            liveSecond = segments
        }
    }
    #expect(!liveSecond.isEmpty, "The second meeting must produce live transcription")
    let secondResult = try await second.finalize(systemAudioURL: secondURL)
    let firstResult = try await finalizingFirst.value
    #expect(firstResult.usedAuthoritativePass)
    #expect(secondResult.usedAuthoritativePass)
    #expect(firstResult.warning == nil)
    #expect(secondResult.warning == nil)
    let firstText = firstResult.segments.map(\.text).joined(separator: " ").lowercased()
    let secondText = secondResult.segments.map(\.text).joined(separator: " ").lowercased()
    #expect(firstText.contains("orchard") && firstText.contains("apples"))
    #expect(!firstText.contains("satellite"))
    #expect(secondText.contains("satellite") && secondText.contains("orbit"))
    #expect(!secondText.contains("orchard"))

    let diarizer = LocalDiarizationService()
    let preparationWarning = await diarizer.prepareModelsWithFallback()
    #expect(preparationWarning == nil)
    let diarization = await diarizer.finalizeWithFallback(systemAudioURL: firstURL)
    #expect(diarization.isAuthoritative)
    #expect(!diarization.ranges.isEmpty)
    let report: [String: Any] = [
        "modelLoadSeconds": loadedAt - startedAt,
        "inferenceAndDiarizationSeconds": ProcessInfo.processInfo.systemUptime - loadedAt,
        "overlapObserved": overlapped,
        "secondLiveSegments": liveSecond.count,
        "firstTranscript": firstText,
        "secondTranscript": secondText,
        "firstAuthoritative": firstResult.usedAuthoritativePass,
        "secondAuthoritative": secondResult.usedAuthoritativePass,
        "diarizationAuthoritative": diarization.isAuthoritative,
        "speakerRanges": diarization.ranges.count,
    ]
    let reportData = try JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys])
    try reportData.write(to: fixtureRoot.appendingPathComponent("results.json"))
    print("BACKGROUND_SMOKE_REPORT \(String(decoding: reportData, as: UTF8.self))")
}

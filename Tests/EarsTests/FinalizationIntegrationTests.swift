import AVFoundation
import EarsCore
import Foundation
import Testing
@testable import Ears

private func danielFixtureURL() -> URL? {
    let directory = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
    let candidateNames = [
        "daniel chat.wav",
        "daniel-chat.wav",
        "daniel_chat.wav",
        "daniel chat.m4a",
        "daniel-chat.m4a",
        "daniel_chat.m4a",
    ]

    for candidate in candidateNames {
        let url = directory.appendingPathComponent("Fixtures").appendingPathComponent(candidate)
        if FileManager.default.fileExists(atPath: url.path) {
            return url
        }
    }
    return nil
}

@Test func finalizationGatedFixtureKeepsBoundarySpans() async throws {
    guard ProcessInfo.processInfo.environment["EARS_RUN_TRANSCRIPTION_FINALIZATION_FIXTURE"] == "1" else { return }
    guard let modelFolderPath = ProcessInfo.processInfo.environment["EARS_TEST_MODEL_FOLDER"] else { return }
    let modelFolder = URL(fileURLWithPath: modelFolderPath)
    guard FileManager.default.fileExists(atPath: modelFolder.path) else { return }
    let fixtureURL = danielFixtureURL()
    #expect(fixtureURL != nil, "Daniel fixture is not available at Tests/EarsTests/Fixtures")
    guard let fixtureURL else {
        return
    }

    let transcriber = LocalTranscriptionService(
        modelDirectory: modelFolder
    )
    try await transcriber.load(modelFolder: modelFolder)
    await transcriber.reset()

    let finalization = try await transcriber.finalize(systemAudioURL: fixtureURL)
    let spans = finalization.segments

    #expect(finalization.usedAuthoritativePass)

    let expectedWindows: [(start: TimeInterval, end: TimeInterval)] = [
        (98.06, 102.02),
        (367.06, 372.96),
        (412.88, 416.02),
    ]
    for window in expectedWindows {
        #expect(spans.contains {
            $0.startOffset <= window.start + 0.6 && $0.endOffset >= window.end - 0.6
        })
    }
}

@Test func finalizationRegressionLatencyAndRtf() async throws {
    guard ProcessInfo.processInfo.environment["EARS_RUN_TRANSCRIPTION_FINALIZATION_FIXTURE"] == "1" else { return }
    guard let modelFolderPath = ProcessInfo.processInfo.environment["EARS_TEST_MODEL_FOLDER"] else { return }
    let modelFolder = URL(fileURLWithPath: modelFolderPath)
    guard FileManager.default.fileExists(atPath: modelFolder.path) else { return }
    let fixtureURL = danielFixtureURL()
    #expect(fixtureURL != nil, "Daniel fixture is not available at Tests/EarsTests/Fixtures")
    guard let fixtureURL else { return }
    let transcriber = LocalTranscriptionService(modelDirectory: modelFolder)
    try await transcriber.load(modelFolder: modelFolder)
    await transcriber.reset()

    let sessionStart = ProcessInfo.processInfo.systemUptime
    let finalization = try await transcriber.finalize(systemAudioURL: fixtureURL)
    let total = ProcessInfo.processInfo.systemUptime - sessionStart

    let audio = try AVAudioFile(forReading: fixtureURL)
    let duration = Double(audio.length) / audio.fileFormat.sampleRate
    let rtf = duration > 0 ? total / duration : 0

    print(String(format: "TRANSCRIBE_FINALIZATION_METRICS total=%.3fs authoritative=%.3fs rtf=%.3f",
                 finalization.latencies["live-finalize"] ?? 0,
                 finalization.latencies["authoritative-pass"] ?? 0,
                 rtf))

    #expect(finalization.segments.count > 0)
    #expect(rtf < 3)
}

import EarsCore
import Foundation
import Testing
@testable import Ears

private actor FakeDiarizationBackend: SpeakerDiarizationBackend {
    var windowResults: [[DiarizationRange]] = []
    var fileResults: [DiarizationRange] = []
    var prepared = false
    var windowSizes: [Int] = []
    var processedFile: URL?

    func prepareModels() async throws {
        prepared = true
    }

    func diarize(samples: [Float]) async throws -> [DiarizationRange] {
        windowSizes.append(samples.count)
        return windowResults.isEmpty ? [] : windowResults.removeFirst()
    }

    func diarize(fileURL: URL) async throws -> [DiarizationRange] {
        processedFile = fileURL
        return fileResults
    }

    func setWindowResults(_ results: [[DiarizationRange]]) {
        windowResults = results
    }

    func setFileResults(_ results: [DiarizationRange]) {
        fileResults = results
    }
}

// TS-55-10: Live diarization starts at ten seconds, advances every two seconds, and bounds audio memory.
@Test func liveDiarizationUsesBoundedOverlappingWindows() async throws {
    let backend = FakeDiarizationBackend()
    await backend.setWindowResults([
        [DiarizationRange(speakerID: "model-a", startOffset: 8, endOffset: 9, qualityScore: 0.9)],
        [DiarizationRange(speakerID: "model-a", startOffset: 8, endOffset: 10, qualityScore: 0.8)],
    ])
    let service = LocalDiarizationService(backend: backend)
    let eightSeconds = Array(repeating: Float(0.1), count: 8 * LocalDiarizationService.sampleRate)
    let twoSeconds = Array(repeating: Float(0.1), count: 2 * LocalDiarizationService.sampleRate)
    let oneSecond = Array(repeating: Float(0.1), count: LocalDiarizationService.sampleRate)

    #expect(try await service.ingest(samples: eightSeconds, at: 0) == nil)
    let first = try await service.ingest(samples: twoSeconds, at: 8)
    #expect(first?.first?.speakerID == "remote-1")
    #expect(first?.first?.startOffset == 8)
    #expect(try await service.ingest(samples: oneSecond, at: 10) == nil)
    let second = try await service.ingest(samples: oneSecond, at: 11)

    #expect(second?.first?.speakerID == "remote-1")
    #expect(second?.first?.startOffset == 10)
    #expect(await service.bufferedSampleCount <= 10 * LocalDiarizationService.sampleRate)
    #expect(await backend.windowSizes == [10 * LocalDiarizationService.sampleRate, 10 * LocalDiarizationService.sampleRate])
}

// TS-55-11: The final pass uses the full file and creates a fresh first-appearance mapping.
@Test func finalDiarizationReplacesLiveIdentityMapping() async throws {
    let backend = FakeDiarizationBackend()
    await backend.setFileResults([
        DiarizationRange(speakerID: "later", startOffset: 5, endOffset: 6, qualityScore: 0.8),
        DiarizationRange(speakerID: "first", startOffset: 0, endOffset: 1, qualityScore: 0.9),
    ])
    let service = LocalDiarizationService(backend: backend)
    let url = URL(fileURLWithPath: "/tmp/system.caf")

    let ranges = try await service.finalize(systemAudioURL: url)

    #expect(ranges.map(\.speakerID) == ["remote-1", "remote-2"])
    #expect(ranges.map(\.startOffset) == [0, 5])
    #expect(await backend.processedFile == url)
}

// TS-55-12: Reset clears tentative ranges and buffered audio without unloading models.
@Test func diarizationResetClearsSessionState() async throws {
    let backend = FakeDiarizationBackend()
    await backend.setWindowResults([[DiarizationRange(speakerID: "speaker", startOffset: 0, endOffset: 1, qualityScore: 1)]])
    let service = LocalDiarizationService(backend: backend)
    let samples = Array(repeating: Float(0.1), count: 10 * LocalDiarizationService.sampleRate)
    _ = try await service.ingest(samples: samples, at: 0)

    await service.reset()

    #expect(await service.bufferedSampleCount == 0)
    #expect(await service.currentLiveRanges().isEmpty)
}

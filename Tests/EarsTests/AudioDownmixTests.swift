import AVFoundation
import Foundation
import Testing
@testable import Ears

@Test(arguments: [16_000.0, 44_100.0, 48_000.0], [false, true])
func monoAndStereoReachTranscriptionAndRecovery(rate: Double, interleaved: Bool) throws {
    let fixtures: [[Float]] = [[0.5], [0.5, 0], [0, 0.5], [0.5, 0.5], [1, 1], [-1, -1]]
    for levels in fixtures {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".caf")
        defer { try? FileManager.default.removeItem(at: root) }
        let service = AudioCaptureService()
        let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: rate, channels: UInt32(levels.count), interleaved: interleaved)!
        let input = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: UInt32(rate / 5))!
        input.frameLength = input.frameCapacity
        for frame in 0..<Int(input.frameLength) {
            for channel in levels.indices {
                if interleaved { input.floatChannelData![0][frame * levels.count + channel] = levels[channel] }
                else { input.floatChannelData![channel][frame] = levels[channel] }
            }
        }
        let recoveryFormat = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16_000, channels: 1, interleaved: false)!
        service.setRecoveryFile(try AVAudioFile(forWriting: root, settings: recoveryFormat.settings, commonFormat: .pcmFormatInt16, interleaved: false), for: .others)
        let output = try service.convert(input, source: .others)
        service.setRecoveryFile(nil, for: .others)
        #expect(output.count > 100)
        let expected = levels.reduce(0, +) / Float(levels.count)
        #expect(abs(output.dropFirst(64).reduce(0, +) / Float(output.count - 64) - expected) < 0.01)
        #expect(output.allSatisfy { $0.isFinite && abs($0) < 1.1 })
        let file = try AVAudioFile(forReading: root, commonFormat: .pcmFormatFloat32, interleaved: false)
        let recorded = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: UInt32(file.length))!
        try file.read(into: recorded)
        #expect(Int(recorded.frameLength) == output.count)
        for index in output.indices {
            #expect(abs(recorded.floatChannelData![0][index] - max(-1, min(1, output[index]))) < 0.0001)
        }
        // A new input format must replace the cached converter on this source.
        let monoFormat = AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1)!
        let mono = AVAudioPCMBuffer(pcmFormat: monoFormat, frameCapacity: 512)!
        mono.frameLength = 512
        for i in 0..<512 { mono.floatChannelData![0][i] = 0.3 }
        #expect(try service.convert(mono, source: .others).contains { $0 > 0.29 })
    }
}

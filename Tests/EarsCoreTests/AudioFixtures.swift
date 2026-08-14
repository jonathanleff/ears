import EarsCore
import Foundation

enum AudioFixtures {
    static let sampleRate = 16_000

    static func silence(seconds: Double = 1) -> [Float] {
        Array(repeating: 0, count: Int(seconds * Double(sampleRate)))
    }

    static func roomNoise(seconds: Double = 1, amplitude: Float = 0.001) -> [Float] {
        var state: UInt64 = 0xE4A5_51C0_FFEE
        return (0..<Int(seconds * Double(sampleRate))).map { _ in
            state = state &* 6_364_136_223_846_793_005 &+ 1
            let unit = Float((state >> 40) & 0xFFFF) / Float(UInt16.max)
            return (unit * 2 - 1) * amplitude
        }
    }

    static func quietSpeech(seconds: Double = 1, amplitude: Float = 0.0008) -> [Float] {
        let count = Int(seconds * Double(sampleRate))
        return (0..<count).map { index in
            let time = Double(index) / Double(sampleRate)
            let syllable = sin(2 * .pi * 3 * time) > 0 ? 1.0 : 0.0
            return Float(sin(2 * .pi * 180 * time) * syllable) * amplitude
        }
    }

    static func headphoneSpeech(seconds: Double = 1) -> [Float] {
        quietSpeech(seconds: seconds, amplitude: 0.00045)
    }

    static func sustainedSpeech(seconds: Double = 1, amplitude: Float = 0.0008) -> [Float] {
        (0..<Int(seconds * Double(sampleRate))).map { index in
            Float(sin(2 * .pi * 180 * Double(index) / Double(sampleRate))) * amplitude
        }
    }

    static func overlappingSpeech(seconds: Double = 1) -> (me: [Float], others: [Float]) {
        (
            quietSpeech(seconds: seconds, amplitude: 0.001),
            quietSpeech(seconds: seconds, amplitude: 0.0008)
        )
    }

    static func trailingSilence() -> [Float] {
        quietSpeech(seconds: 0.5) + silence(seconds: 0.5)
    }
}

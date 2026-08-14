import Foundation

public struct RollingAudioWindow: Sendable {
    public let sampleRate: Int
    public private(set) var samples: [Float] = []
    public private(set) var startTime: TimeInterval = 0

    public init(sampleRate: Int = 16_000) {
        self.sampleRate = sampleRate
    }

    public mutating func append(_ newSamples: [Float], at timestamp: TimeInterval) {
        if samples.isEmpty { startTime = timestamp }
        samples.append(contentsOf: newSamples)
    }

    public func suffix(maxDuration: TimeInterval) -> (samples: [Float], startTime: TimeInterval) {
        let count = min(samples.count, max(0, Int(maxDuration * Double(sampleRate))))
        let dropped = samples.count - count
        return (
            Array(samples.suffix(count)),
            startTime + Double(dropped) / Double(sampleRate)
        )
    }

    public mutating func trim(keeping duration: TimeInterval) {
        let count = max(0, Int(duration * Double(sampleRate)))
        guard samples.count > count else { return }
        let dropped = samples.count - count
        samples = Array(samples.suffix(count))
        startTime += Double(dropped) / Double(sampleRate)
    }

    public mutating func trim(before cutoff: TimeInterval) {
        guard cutoff > startTime else { return }
        let requestedDrop = Int((cutoff - startTime) * Double(sampleRate))
        let dropped = min(samples.count, max(0, requestedDrop))
        guard dropped > 0 else { return }
        samples.removeFirst(dropped)
        startTime += Double(dropped) / Double(sampleRate)
    }

    public mutating func removeAll() {
        samples.removeAll(keepingCapacity: false)
        startTime = 0
    }
}

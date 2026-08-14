import Foundation

public struct AudioSignalMetrics: Equatable, Sendable {
    public let rms: Float
    public let peak: Float
    public let meterLevel: Float

    public init(samples: [Float]) {
        guard !samples.isEmpty else {
            rms = 0
            peak = 0
            meterLevel = 0
            return
        }
        let sumOfSquares = samples.reduce(into: Double.zero) { total, sample in
            total += Double(sample) * Double(sample)
        }
        rms = Float(sqrt(sumOfSquares / Double(samples.count)))
        peak = samples.reduce(into: Float.zero) { current, sample in
            current = max(current, abs(sample))
        }
        guard rms > 0 else {
            meterLevel = 0
            return
        }
        let decibels = 20 * log10(rms)
        meterLevel = min(1, max(0, (decibels + 60) / 60))
    }
}

public struct AudioMeterSmoother: Equatable, Sendable {
    public private(set) var level: Float = 0

    public init() {}

    @discardableResult
    public mutating func update(target: Float) -> Float {
        let clampedTarget = min(1, max(0, target))
        if clampedTarget > level {
            level = level * 0.3 + clampedTarget * 0.7
        } else {
            level = max(clampedTarget, level * 0.82)
        }
        if level < 0.005 { level = 0 }
        return level
    }

    public mutating func reset() {
        level = 0
    }
}

public struct AudioGateAnalysis: Equatable, Sendable {
    public let hasActivity: Bool
    public let rms: Float
    public let peak: Float
    public let noiseFloor: Float
    public let activityThreshold: Float
    public let secondsSinceLastActivity: TimeInterval

    public func secondsOfSilence(before candidateOffset: TimeInterval, latestAudioTime: TimeInterval) -> TimeInterval {
        let lastActivityTime = latestAudioTime - secondsSinceLastActivity
        return max(0, candidateOffset - lastActivityTime)
    }
}

public struct AdaptiveAudioGate: Sendable {
    public static let minimumNoiseFloor: Float = 0.00001
    public static let minimumActivityThreshold: Float = 0.00015

    private let sampleRate: Int
    private var noiseFloor: Float = 0.00005
    private var silenceDuration: TimeInterval = 0
    private var consecutiveActiveFrameCount = 0
    private var activeFramePeak: Float = 0
    private var frameHistory: [Float] = []

    public init(sampleRate: Int = 16_000) {
        self.sampleRate = sampleRate
    }

    public mutating func analyze(_ samples: [Float]) -> AudioGateAnalysis {
        let metrics = AudioSignalMetrics(samples: samples)
        let frameSize = max(1, sampleRate / 50)
        var hasActivity = false
        for start in stride(from: 0, to: samples.count, by: frameSize) {
            let end = min(samples.count, start + frameSize)
            let frame = samples[start..<end]
            let frameMetrics = AudioSignalMetrics(samples: Array(frame))
            var threshold = max(Self.minimumActivityThreshold, noiseFloor * 2.5)
            let isBroadbandNoise = zeroCrossingRate(frame) > 0.35

            // Broad-band frames are useful calibration input even when a cold gate's
            // minimum threshold is initially below the ambient room-noise level.
            if frameMetrics.rms <= threshold || isBroadbandNoise {
                frameHistory.append(frameMetrics.rms)
                let maximumHistoryCount = sampleRate / frameSize * 10
                if frameHistory.count > maximumHistoryCount {
                    frameHistory.removeFirst(frameHistory.count - maximumHistoryCount)
                }
                let rollingFloor = percentile(frameHistory, fraction: 0.2)
                let observedFloor = isBroadbandNoise ? max(rollingFloor, frameMetrics.rms) : rollingFloor
                let clampedObservedFloor = min(0.02, max(Self.minimumNoiseFloor, observedFloor))
                noiseFloor = noiseFloor * 0.8 + clampedObservedFloor * 0.2
                threshold = max(Self.minimumActivityThreshold, noiseFloor * 2.5)
            }

            if !isBroadbandNoise, frameMetrics.rms > threshold {
                consecutiveActiveFrameCount += 1
                activeFramePeak = max(activeFramePeak, frameMetrics.peak)
                if consecutiveActiveFrameCount >= 3, activeFramePeak > threshold * 2 {
                    hasActivity = true
                    silenceDuration = 0
                }
            } else {
                consecutiveActiveFrameCount = 0
                activeFramePeak = 0
                silenceDuration += Double(end - start) / Double(sampleRate)
            }
        }

        let threshold = max(Self.minimumActivityThreshold, noiseFloor * 2.5)

        return AudioGateAnalysis(
            hasActivity: hasActivity,
            rms: metrics.rms,
            peak: metrics.peak,
            noiseFloor: noiseFloor,
            activityThreshold: threshold,
            secondsSinceLastActivity: silenceDuration
        )
    }

    private func percentile(_ values: [Float], fraction: Double) -> Float {
        guard !values.isEmpty else { return 0 }
        let sorted = values.sorted()
        let index = min(sorted.count - 1, max(0, Int(Double(sorted.count - 1) * fraction)))
        return sorted[index]
    }

    private func zeroCrossingRate(_ samples: ArraySlice<Float>) -> Double {
        guard samples.count > 1 else { return 0 }
        var crossings = 0
        var previous = samples[samples.startIndex]
        for sample in samples.dropFirst() {
            if (previous < 0 && sample >= 0) || (previous >= 0 && sample < 0) {
                crossings += 1
            }
            previous = sample
        }
        return Double(crossings) / Double(samples.count - 1)
    }
}

public struct AdaptiveAudioGateBank: Sendable {
    private let sampleRate: Int
    private var gates: [AudioSource: AdaptiveAudioGate] = [:]

    public init(sampleRate: Int = 16_000) {
        self.sampleRate = sampleRate
    }

    public mutating func analyze(_ samples: [Float], source: AudioSource) -> AudioGateAnalysis {
        var gate = gates[source] ?? AdaptiveAudioGate(sampleRate: sampleRate)
        let analysis = gate.analyze(samples)
        gates[source] = gate
        return analysis
    }

    public mutating func reset() {
        gates.removeAll()
    }
}

public enum TranscriptConfidence: String, Codable, Hashable, Sendable {
    case high
    case low
}

public enum SegmentDecision: String, Codable, Hashable, Sendable {
    case accepted
    case lowConfidence
    case rejected
}

public enum SegmentRejectionReason: String, Codable, Hashable, Sendable {
    case excessiveNoSpeechProbability
    case veryLowAverageLogProbability
    case isolatedAfterSilence
}

public struct SegmentClassification: Equatable, Sendable {
    public let decision: SegmentDecision
    public let rejectionReason: SegmentRejectionReason?

    public var confidence: TranscriptConfidence {
        decision == .accepted ? .high : .low
    }
}

public struct TranscriptionConfidencePolicy: Sendable {
    public init() {}

    public func classify(
        noSpeechProbability: Float,
        averageLogProbability: Float,
        secondsSinceLastActivity: TimeInterval
    ) -> SegmentClassification {
        if noSpeechProbability >= 0.6 {
            return SegmentClassification(decision: .rejected, rejectionReason: .excessiveNoSpeechProbability)
        }
        if averageLogProbability < -1.25 {
            return SegmentClassification(decision: .rejected, rejectionReason: .veryLowAverageLogProbability)
        }
        let isHighConfidence = noSpeechProbability < 0.35 && averageLogProbability >= -0.8
        if !isHighConfidence, secondsSinceLastActivity >= 4 {
            return SegmentClassification(decision: .rejected, rejectionReason: .isolatedAfterSilence)
        }
        return SegmentClassification(
            decision: isHighConfidence ? .accepted : .lowConfidence,
            rejectionReason: nil
        )
    }
}

public struct SegmentDiagnostics: Codable, Hashable, Sendable {
    public var source: AudioSource
    public var startOffset: TimeInterval
    public var endOffset: TimeInterval
    public var candidateText: String
    public var rms: Float
    public var noSpeechProbability: Float
    public var averageLogProbability: Float
    public var processingLatency: TimeInterval
    public var decision: SegmentDecision
    public var rejectionReason: SegmentRejectionReason?

    public init(
        source: AudioSource,
        startOffset: TimeInterval,
        endOffset: TimeInterval,
        candidateText: String,
        rms: Float,
        noSpeechProbability: Float,
        averageLogProbability: Float,
        processingLatency: TimeInterval,
        decision: SegmentDecision,
        rejectionReason: SegmentRejectionReason? = nil
    ) {
        self.source = source
        self.startOffset = startOffset
        self.endOffset = endOffset
        self.candidateText = TranscriptSanitizer.clean(candidateText)
        self.rms = rms
        self.noSpeechProbability = noSpeechProbability
        self.averageLogProbability = averageLogProbability
        self.processingLatency = processingLatency
        self.decision = decision
        self.rejectionReason = rejectionReason
    }
}

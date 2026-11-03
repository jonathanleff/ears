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

/// Time ranges in which the adaptive gate detected activity for one channel.
/// Ranges use the same clock as transcript segment offsets.
public struct AudioActivityTimeline: Equatable, Sendable {
    public static let chunkDuration: TimeInterval = 0.1

    public private(set) var activeRanges: [ClosedRange<TimeInterval>] = []
    private let mergeTolerance: TimeInterval

    public init(mergeTolerance: TimeInterval = 0.05) {
        self.mergeTolerance = mergeTolerance
    }

    /// Builds a timeline by running a fresh gate over contiguous samples.
    public static func analyze(
        _ samples: [Float],
        sampleRate: Int,
        startTime: TimeInterval = 0,
        chunkDuration: TimeInterval = chunkDuration
    ) -> AudioActivityTimeline {
        var gate = AdaptiveAudioGate(sampleRate: sampleRate)
        var timeline = AudioActivityTimeline()
        let chunkSize = max(1, Int(chunkDuration * Double(sampleRate)))
        for start in stride(from: 0, to: samples.count, by: chunkSize) {
            let end = min(samples.count, start + chunkSize)
            let analysis = gate.analyze(Array(samples[start..<end]))
            timeline.record(
                active: analysis.hasActivity,
                start: startTime + Double(start) / Double(sampleRate),
                end: startTime + Double(end) / Double(sampleRate)
            )
        }
        return timeline
    }

    public mutating func record(active: Bool, start: TimeInterval, end: TimeInterval) {
        guard active, end > start else { return }
        if let last = activeRanges.last, start <= last.upperBound + mergeTolerance {
            if end > last.upperBound {
                activeRanges[activeRanges.count - 1] = last.lowerBound...end
            }
            return
        }
        if let last = activeRanges.last, start < last.lowerBound {
            // Out-of-order capture timestamps: keep the list sorted and merged.
            activeRanges.append(start...end)
            activeRanges.sort { $0.lowerBound < $1.lowerBound }
            activeRanges = activeRanges.reduce(into: []) { merged, range in
                if let previous = merged.last, range.lowerBound <= previous.upperBound + mergeTolerance {
                    merged[merged.count - 1] = previous.lowerBound...max(previous.upperBound, range.upperBound)
                } else {
                    merged.append(range)
                }
            }
            return
        }
        activeRanges.append(start...end)
    }

    public func activeDuration(from start: TimeInterval, to end: TimeInterval) -> TimeInterval {
        guard end > start else { return 0 }
        return activeRanges.reduce(into: TimeInterval.zero) { total, range in
            let overlap = min(end, range.upperBound) - max(start, range.lowerBound)
            if overlap > 0 { total += overlap }
        }
    }

    /// Seconds between the end of the last activity that started before
    /// `time` and `time` itself. Without any earlier activity, this is the
    /// elapsed time since the timeline began.
    public func secondsOfSilence(before time: TimeInterval, timelineStart: TimeInterval = 0) -> TimeInterval {
        var lastActivityEnd: TimeInterval?
        for range in activeRanges where range.lowerBound <= time {
            lastActivityEnd = max(lastActivityEnd ?? range.upperBound, range.upperBound)
        }
        guard let lastActivityEnd else { return max(0, time - timelineStart) }
        return max(0, time - lastActivityEnd)
    }

    /// Drops ranges that ended before `cutoff` so live timelines stay bounded.
    public mutating func trim(before cutoff: TimeInterval) {
        activeRanges.removeAll { $0.upperBound < cutoff }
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
    case insufficientAudioActivity
    /// A whole-file segment that Whisper wrote into its decode window's zero
    /// padding: every word starts past the audio the window held, and the
    /// decoder's own last timestamp reaches the end of that audio or runs past
    /// it. See `DecodeWindowSeamFilter`.
    case outsideDecodeWindow
}

public struct SegmentClassification: Equatable, Sendable {
    public let decision: SegmentDecision
    public let rejectionReason: SegmentRejectionReason?

    public init(decision: SegmentDecision, rejectionReason: SegmentRejectionReason?) {
        self.decision = decision
        self.rejectionReason = rejectionReason
    }

    public var confidence: TranscriptConfidence {
        decision == .accepted ? .high : .low
    }
}

public struct TranscriptionConfidencePolicy: Sendable {
    /// Padding applied around a candidate's decoder timestamps before looking
    /// for gate activity. Whisper word timings can collapse to zero width.
    public static let activityPadding: TimeInterval = 0.25

    public init() {}

    /// Activity required per decoded word before a candidate is believed,
    /// capped so long phrases are not penalized for coarse activity timing.
    public static let minimumActivityPerWord: TimeInterval = 0.1
    public static let maximumRequiredActivity: TimeInterval = 0.3

    public static func requiredActiveAudioDuration(wordCount: Int) -> TimeInterval {
        min(maximumRequiredActivity, minimumActivityPerWord * Double(max(1, wordCount)))
    }

    /// - Parameters:
    ///   - activeAudioDuration: Seconds of gate-detected activity that overlap
    ///     the candidate's padded span, or `nil` when no activity timeline is
    ///     available. WhisperKit does not compute `noSpeechProbability`, so
    ///     measured activity is the only signal that reliably separates speech
    ///     from digital silence or a brief alert tone.
    ///   - wordCount: Decoded words in the candidate; each needs a minimum of
    ///     measured activity.
    public func classify(
        noSpeechProbability: Float,
        averageLogProbability: Float,
        secondsSinceLastActivity: TimeInterval,
        activeAudioDuration: TimeInterval? = nil,
        wordCount: Int = 1
    ) -> SegmentClassification {
        if let activeAudioDuration,
           activeAudioDuration < Self.requiredActiveAudioDuration(wordCount: wordCount) {
            return SegmentClassification(decision: .rejected, rejectionReason: .insufficientAudioActivity)
        }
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
    public var activeAudioDuration: TimeInterval?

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
        rejectionReason: SegmentRejectionReason? = nil,
        activeAudioDuration: TimeInterval? = nil
    ) {
        self.source = source
        self.startOffset = startOffset
        self.endOffset = endOffset
        self.candidateText = TranscriptSanitizer.clean(candidateText)
        // JSONEncoder refuses NaN and infinity, and one such value fails the whole
        // diagnostics file, so non-finite metrics are stored as 0. Decoder metrics are
        // passed through from WhisperKit unchecked, which is where such values come from.
        self.rms = Self.finite(rms)
        self.noSpeechProbability = Self.finite(noSpeechProbability)
        self.averageLogProbability = Self.finite(averageLogProbability)
        self.processingLatency = Self.finite(processingLatency)
        self.decision = decision
        self.rejectionReason = rejectionReason
        self.activeAudioDuration = activeAudioDuration.map(Self.finite)
    }

    private static func finite<Value: BinaryFloatingPoint>(_ value: Value) -> Value {
        value.isFinite ? value : 0
    }
}

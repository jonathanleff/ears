import Foundation
import Testing
@testable import EarsCore

// TS-51-1: Signal metrics expose stable RMS and meter normalization.
@Test func signalMetricsNormalizeDigitalSilenceAndFullScaleAudio() {
    let silence = AudioSignalMetrics(samples: AudioFixtures.silence())
    let fullScale = AudioSignalMetrics(samples: Array(repeating: 1, count: 320))

    #expect(silence.rms == 0)
    #expect(silence.meterLevel == 0)
    #expect(fullScale.rms == 1)
    #expect(fullScale.meterLevel == 1)
}

// TS-51-1b: Meter smoothing rises promptly, decays without input, and resets cleanly.
@Test func audioMeterSmootherDecaysStaleLevels() {
    var smoother = AudioMeterSmoother()
    let rising = smoother.update(target: 1)
    let decaying = smoother.update(target: 0)

    #expect(rising > 0.5)
    #expect(decaying < rising)
    smoother.reset()
    #expect(smoother.level == 0)
}

// TS-51-2: Digital silence and representative steady room noise never open the gate.
@Test func adaptiveGateRejectsSilenceAndSteadyRoomNoise() {
    var gate = AdaptiveAudioGate(sampleRate: AudioFixtures.sampleRate)

    #expect(!gate.analyze(AudioFixtures.silence()).hasActivity)
    for _ in 0..<12 {
        #expect(!gate.analyze(AudioFixtures.roomNoise()).hasActivity)
    }
}

// TS-51-3: Quiet and headphone-attenuated speech remain eligible for transcription.
@Test func adaptiveGatePreservesQuietSpeech() {
    var quietGate = AdaptiveAudioGate(sampleRate: AudioFixtures.sampleRate)
    var headphoneGate = AdaptiveAudioGate(sampleRate: AudioFixtures.sampleRate)

    #expect(quietGate.analyze(AudioFixtures.quietSpeech()).hasActivity)
    #expect(headphoneGate.analyze(AudioFixtures.headphoneSpeech()).hasActivity)
}

// TS-51-3a: Recovery retention uses the same quiet-speech floor as live gating.
@Test func recoveryActivityDetectorPreservesHeadphoneAttenuatedSpeech() {
    #expect(AudioActivityDetector.hasAudibleSignal(AudioFixtures.headphoneSpeech()))
}

// TS-51-3b: Capture callbacks shorter than 60 ms accumulate instead of dropping speech.
@Test func adaptiveGateAccumulatesActivityAcrossShortCaptureChunks() {
    var gate = AdaptiveAudioGate(sampleRate: AudioFixtures.sampleRate)
    let samples = AudioFixtures.quietSpeech(seconds: 0.02, amplitude: 0.002)

    #expect(!gate.analyze(samples).hasActivity)
    #expect(!gate.analyze(samples).hasActivity)
    #expect(gate.analyze(samples).hasActivity)
}

// TS-51-3c: Three active frames must be consecutive, not sparse spikes.
@Test func adaptiveGateRejectsNonConsecutiveActivityFrames() {
    var gate = AdaptiveAudioGate(sampleRate: AudioFixtures.sampleRate)
    let active = AudioFixtures.sustainedSpeech(seconds: 0.02, amplitude: 0.002)
    let silence = AudioFixtures.silence(seconds: 0.02)

    for _ in 0..<4 {
        #expect(!gate.analyze(active).hasActivity)
        #expect(!gate.analyze(silence).hasActivity)
    }
}

// TS-51-3d: A voiced opening without leading silence is not learned as its own noise floor.
@Test func adaptiveGatePreservesSustainedSpeechFromColdStart() {
    var gate = AdaptiveAudioGate(sampleRate: AudioFixtures.sampleRate)

    #expect(gate.analyze(AudioFixtures.sustainedSpeech()).hasActivity)
}

// TS-51-3e: Small steady-noise callbacks calibrate without briefly opening the gate.
@Test func adaptiveGateRejectsSmallRoomNoiseChunksFromColdStart() {
    var gate = AdaptiveAudioGate(sampleRate: AudioFixtures.sampleRate)
    let noise = AudioFixtures.roomNoise(seconds: 0.02, amplitude: 0.002)

    for _ in 0..<12 {
        #expect(!gate.analyze(noise).hasActivity)
    }
}

// TS-51-4: Noise calibration is independent for Me and Others.
@Test func adaptiveGateBankKeepsChannelNoiseFloorsIndependent() {
    var gates = AdaptiveAudioGateBank(sampleRate: AudioFixtures.sampleRate)
    for _ in 0..<8 {
        _ = gates.analyze(AudioFixtures.roomNoise(amplitude: 0.002), source: .me)
    }

    let me = gates.analyze(AudioFixtures.roomNoise(amplitude: 0.002), source: .me)
    let others = gates.analyze(AudioFixtures.quietSpeech(), source: .others)

    #expect(!me.hasActivity)
    #expect(others.hasActivity)
    #expect(me.noiseFloor > others.noiseFloor)
}

// TS-51-4b: Overlapping channel fixtures remain independently active.
@Test func adaptiveGateBankRecognizesOverlappingSpeech() {
    var gates = AdaptiveAudioGateBank(sampleRate: AudioFixtures.sampleRate)
    let overlap = AudioFixtures.overlappingSpeech()

    #expect(gates.analyze(overlap.me, source: .me).hasActivity)
    #expect(gates.analyze(overlap.others, source: .others).hasActivity)
}

// TS-51-5: Confidence boundaries and sustained-silence rejection are deterministic.
@Test func confidencePolicyClassifiesHighLowAndRejectedCandidates() {
    let policy = TranscriptionConfidencePolicy()

    #expect(policy.classify(noSpeechProbability: 0.2, averageLogProbability: -0.4, secondsSinceLastActivity: 0).decision == .accepted)
    #expect(policy.classify(noSpeechProbability: 0.4, averageLogProbability: -0.9, secondsSinceLastActivity: 0).decision == .lowConfidence)
    #expect(policy.classify(noSpeechProbability: 0.6, averageLogProbability: -0.4, secondsSinceLastActivity: 0).rejectionReason == .excessiveNoSpeechProbability)
    #expect(policy.classify(noSpeechProbability: 0.2, averageLogProbability: -1.26, secondsSinceLastActivity: 0).rejectionReason == .veryLowAverageLogProbability)
    #expect(policy.classify(noSpeechProbability: 0.4, averageLogProbability: -0.9, secondsSinceLastActivity: 4).rejectionReason == .isolatedAfterSilence)
}

// TS-51-5b: The trailing-silence fixture drives an isolated low-confidence rejection.
@Test func trailingSilenceRejectsAnIsolatedLowConfidencePhrase() {
    var gate = AdaptiveAudioGate(sampleRate: AudioFixtures.sampleRate)
    _ = gate.analyze(AudioFixtures.trailingSilence())
    let silence = gate.analyze(AudioFixtures.silence(seconds: 4))
    let classification = TranscriptionConfidencePolicy().classify(
        noSpeechProbability: 0.4,
        averageLogProbability: -0.9,
        secondsSinceLastActivity: silence.secondsSinceLastActivity
    )

    #expect(classification.rejectionReason == .isolatedAfterSilence)
}

// TS-51-5c: Trailing silence applies only to candidates produced after activity stopped.
@Test func silenceRejectionDoesNotApplyToEarlierSpeechInTheDecodeWindow() {
    var gate = AdaptiveAudioGate(sampleRate: AudioFixtures.sampleRate)
    _ = gate.analyze(AudioFixtures.quietSpeech(seconds: 1))
    let analysis = gate.analyze(AudioFixtures.silence(seconds: 5))
    let policy = TranscriptionConfidencePolicy()

    let earlierSpeech = policy.classify(
        noSpeechProbability: 0.4,
        averageLogProbability: -0.9,
        secondsSinceLastActivity: analysis.secondsOfSilence(before: 0.5, latestAudioTime: 6)
    )
    let trailingCandidate = policy.classify(
        noSpeechProbability: 0.4,
        averageLogProbability: -0.9,
        secondsSinceLastActivity: analysis.secondsOfSilence(before: 6, latestAudioTime: 6)
    )

    #expect(earlierSpeech.decision == .lowConfidence)
    #expect(trailingCandidate.rejectionReason == .isolatedAfterSilence)
}

// TS-51-6: An uncorroborated low-confidence phrase is visible live but omitted at finalization.
@Test func stabilizerDropsUncorroboratedLowConfidenceSegmentAtFinalization() {
    var stabilizer = SegmentStabilizer()
    let segment = TranscriptSegment(
        source: .me,
        startOffset: 8,
        endOffset: 10,
        text: "possible hallucination",
        isFinal: false,
        confidence: .low
    )

    let visible = stabilizer.update(source: .me, candidates: [segment], latestAudioTime: 10)
    #expect(visible.count == 1)
    #expect(visible[0].confidence == .low)

    _ = stabilizer.update(source: .me, candidates: [], latestAudioTime: 12, forceFinal: true)
    #expect(stabilizer.finalSegments.isEmpty)
}

// TS-51-6b: Non-final passes should not finalize uncorroborated low-confidence segments when silence advances.
@Test func stabilizerPreservesUncorroboratedLowConfidenceSegmentDuringBoundaryAging() {
    var stabilizer = SegmentStabilizer()
    let segment = TranscriptSegment(
        source: .me,
        startOffset: 8,
        endOffset: 10,
        text: "possible hallucination",
        isFinal: false,
        confidence: .low
    )

    _ = stabilizer.update(source: .me, candidates: [segment], latestAudioTime: 10)
    let visible = stabilizer.update(source: .me, candidates: [], latestAudioTime: 13, forceFinal: false)

    #expect(!visible.contains(where: { $0.text == "possible hallucination" }))
    #expect(stabilizer.finalSegments.isEmpty)
}

// TS-51-7: Matching low-confidence text on a later decode is accepted.
@Test func stabilizerCommitsCorroboratedLowConfidenceSegment() {
    var stabilizer = SegmentStabilizer()
    let segment = TranscriptSegment(
        source: .others,
        startOffset: 3,
        endOffset: 5,
        text: "quiet but real",
        isFinal: false,
        confidence: .low
    )

    _ = stabilizer.update(source: .others, candidates: [segment], latestAudioTime: 5)
    _ = stabilizer.update(source: .others, candidates: [segment], latestAudioTime: 6)

    #expect(stabilizer.finalSegments.count == 1)
    #expect(stabilizer.finalSegments[0].confidence == .low)
}

// TS-51-7c: Turning diagnostics off removes metadata already buffered in live segments.
@Test func stabilizerRemovesBufferedDiagnosticsOnOptOut() {
    var stabilizer = SegmentStabilizer()
    let diagnostics = SegmentDiagnostics(
        source: .me,
        startOffset: 1,
        endOffset: 2,
        candidateText: "private candidate",
        rms: 0.002,
        noSpeechProbability: 0.1,
        averageLogProbability: -0.3,
        processingLatency: 0.5,
        decision: .accepted
    )
    let segment = TranscriptSegment(
        source: .me,
        startOffset: 1,
        endOffset: 2,
        text: "private candidate",
        isFinal: false,
        diagnostics: diagnostics
    )

    _ = stabilizer.update(source: .me, candidates: [segment], latestAudioTime: 2)
    stabilizer.removeDiagnostics()

    #expect(stabilizer.visibleSegments.allSatisfy { $0.diagnostics == nil })
}

// TS-51-7b: Silence finalizes a strong pending phrase instead of losing trailing speech.
@Test func stabilizerCommitsHighConfidenceSegmentWhenSilenceAdvancesCutoff() {
    var stabilizer = SegmentStabilizer()
    let segment = TranscriptSegment(
        source: .me,
        startOffset: 1,
        endOffset: 2,
        text: "trailing quiet speech",
        isFinal: false,
        confidence: .high
    )

    _ = stabilizer.update(source: .me, candidates: [segment], latestAudioTime: 2)
    _ = stabilizer.update(source: .me, candidates: [], latestAudioTime: 5)

    #expect(stabilizer.finalSegments.map(\.text) == ["trailing quiet speech"])
}

// TS-51-8: Legacy session JSON defaults to high confidence with no diagnostics.
@Test func legacyTranscriptSegmentDecodesWithConfidenceDefaults() throws {
    let data = #"{"id":"00000000-0000-0000-0000-000000000001","source":"me","startOffset":0,"endOffset":1,"text":"Legacy","isFinal":true}"#.data(using: .utf8)!
    let segment = try JSONDecoder().decode(TranscriptSegment.self, from: data)

    #expect(segment.confidence == .high)
    #expect(segment.diagnostics == nil)
}

// TS-51-9: Diagnostic reports round-trip and are deleted with their session.
@Test func diagnosticReportPersistsAtomicallyAndDeletesWithSession() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let store = SessionStore(baseURL: root)
    let session = TranscriptSession(status: .ready, userEdits: "Transcript")
    let record = SegmentDiagnostics(
        source: .me,
        startOffset: 1,
        endOffset: 2,
        candidateText: "candidate",
        rms: 0.002,
        noSpeechProbability: 0.1,
        averageLogProbability: -0.3,
        processingLatency: 0.42,
        decision: .accepted
    )

    try await store.save(session)
    try await store.saveDiagnostics([record], for: session.id)
    #expect(try await store.diagnostics(for: session.id) == [record])

    try await store.deleteSessions(ids: [session.id])
    #expect(try await store.diagnostics(for: session.id) == nil)
}

// TS-51-10: Diagnostic JSON carries the requested source and confidence metrics.
@Test func segmentDiagnosticsCodableRoundTrip() throws {
    let record = SegmentDiagnostics(
        source: .others,
        startOffset: 5,
        endOffset: 6,
        candidateText: "low confidence",
        rms: 0.0004,
        noSpeechProbability: 0.4,
        averageLogProbability: -0.9,
        processingLatency: 1.25,
        decision: .lowConfidence
    )

    let decoded = try JSONDecoder().decode(SegmentDiagnostics.self, from: JSONEncoder().encode(record))
    #expect(decoded == record)
}

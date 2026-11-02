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

// A window that decodes no tokens reports a NaN log probability; one such record must
// not make the whole diagnostics file unwritable.
@Test func segmentDiagnosticsWithNonFiniteMetricsStillPersist() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let store = SessionStore(baseURL: root)
    let session = TranscriptSession(status: .ready, userEdits: "Transcript")
    let record = SegmentDiagnostics(
        source: .me,
        startOffset: 1,
        endOffset: 2,
        candidateText: "",
        rms: .nan,
        noSpeechProbability: .infinity,
        averageLogProbability: .nan,
        processingLatency: -.infinity,
        decision: .rejected,
        activeAudioDuration: .nan
    )

    try await store.save(session)
    try await store.saveDiagnostics([record], for: session.id)
    let saved = try #require(try await store.diagnostics(for: session.id)?.first)
    #expect(saved.averageLogProbability == 0)
    #expect(saved.noSpeechProbability == 0)
    #expect(saved.rms == 0)
    #expect(saved.processingLatency == 0)
    #expect(saved.activeAudioDuration == 0)
}

// TS-52-1: A candidate whose padded span lacks enough gate activity for its words is rejected regardless of decoder confidence.
@Test func confidencePolicyRejectsCandidatesWithoutAudioActivity() {
    let policy = TranscriptionConfidencePolicy()

    let silent = policy.classify(noSpeechProbability: 0, averageLogProbability: -0.13, secondsSinceLastActivity: 0, activeAudioDuration: 0)
    let active = policy.classify(noSpeechProbability: 0, averageLogProbability: -0.13, secondsSinceLastActivity: 0, activeAudioDuration: 0.4)
    let unknown = policy.classify(noSpeechProbability: 0, averageLogProbability: -0.13, secondsSinceLastActivity: 0, activeAudioDuration: nil)

    let beep = policy.classify(noSpeechProbability: 0, averageLogProbability: -0.13, secondsSinceLastActivity: 0, activeAudioDuration: 0.1, wordCount: 2)
    let shortWord = policy.classify(noSpeechProbability: 0, averageLogProbability: -0.13, secondsSinceLastActivity: 0, activeAudioDuration: 0.1, wordCount: 1)
    let longPhrase = policy.classify(noSpeechProbability: 0, averageLogProbability: -0.13, secondsSinceLastActivity: 0, activeAudioDuration: 0.3, wordCount: 12)

    #expect(silent.decision == .rejected)
    #expect(silent.rejectionReason == .insufficientAudioActivity)
    #expect(active.decision == .accepted)
    #expect(unknown.decision == .accepted)
    #expect(beep.rejectionReason == .insufficientAudioActivity)
    #expect(shortWord.decision == .accepted)
    #expect(longPhrase.decision == .accepted)
    #expect(TranscriptionConfidencePolicy.requiredActiveAudioDuration(wordCount: 0) == 0.1)
    #expect(TranscriptionConfidencePolicy.requiredActiveAudioDuration(wordCount: 30) == 0.3)
}

// TS-52-2: The activity timeline marks speech, not digital silence, and reports silence gaps.
@Test func activityTimelineTracksSpeechAndSilence() {
    let samples = AudioFixtures.silence(seconds: 2)
        + AudioFixtures.sustainedSpeech(seconds: 1, amplitude: 0.02)
        + AudioFixtures.silence(seconds: 5)
    let timeline = AudioActivityTimeline.analyze(samples, sampleRate: AudioFixtures.sampleRate)

    #expect(timeline.activeDuration(from: 0, to: 1.9) == 0)
    #expect(timeline.activeDuration(from: 2, to: 3) > 0.7)
    #expect(timeline.activeDuration(from: 4, to: 8) == 0)
    #expect(timeline.secondsOfSilence(before: 1.5) == 1.5)
    #expect(timeline.secondsOfSilence(before: 2.5) == 0)
    #expect(abs(timeline.secondsOfSilence(before: 7) - 4) < 0.2)
}

// TS-52-3: Live chunk recording merges adjacent activity and trims bounded history.
@Test func activityTimelineMergesAdjacentChunksAndTrims() {
    var timeline = AudioActivityTimeline()
    timeline.record(active: false, start: 0, end: 0.1)
    timeline.record(active: true, start: 0.1, end: 0.2)
    timeline.record(active: true, start: 0.2, end: 0.3)
    timeline.record(active: false, start: 0.3, end: 1)
    timeline.record(active: true, start: 5, end: 5.1)

    #expect(timeline.activeRanges.count == 2)
    #expect(abs(timeline.activeDuration(from: 0, to: 1) - 0.2) < 0.001)
    timeline.trim(before: 2)
    #expect(timeline.activeRanges.count == 1)
}

// TS-52-4: A zero-width word timestamp still finds activity through padding.
@Test func activityPaddingCoversCollapsedWordTimestamps() {
    let samples = AudioFixtures.silence(seconds: 1) + AudioFixtures.sustainedSpeech(seconds: 0.5, amplitude: 0.02)
    let timeline = AudioActivityTimeline.analyze(samples, sampleRate: AudioFixtures.sampleRate)
    let padding = TranscriptionConfidencePolicy.activityPadding

    #expect(timeline.activeDuration(from: 0.95 - padding, to: 0.95 + padding) > 0)
}

// TS-52-5: Punctuation variants and tail re-hypotheses of a committed phrase are not duplicated.
@Test func stabilizerDropsPunctuationVariantsAndContainedRehypotheses() {
    var stabilizer = SegmentStabilizer()
    let long = TranscriptSegment(source: .me, startOffset: 336.2, endOffset: 341.3, text: "sample001 sample002 sample003 sample004 sample003 sample005 sample006, sample004 sample007 sample008 sample001 sample009 sample010 sample011 sample012 sample004 sample012 sample006.", isFinal: false, confidence: .high)
    let tail = TranscriptSegment(source: .me, startOffset: 340.0, endOffset: 341.3, text: "sample013 sample014 sample010 sample011 sample012 sample004 sample012 sample006.", isFinal: false, confidence: .high)
    let story = TranscriptSegment(source: .me, startOffset: 276.4, endOffset: 277.9, text: "sample015 sample016 sample017 sample018 sample015 sample019 sample020 sample021 sample022", isFinal: false, confidence: .high)
    let storyPunctuated = TranscriptSegment(source: .me, startOffset: 276.6, endOffset: 277.9, text: "sample015 sample016 sample017 sample018 sample015 sample019 sample020 sample021 sample022.", isFinal: false, confidence: .high)
    let later = TranscriptSegment(source: .me, startOffset: 345.5, endOffset: 348.0, text: "sample004 sample023 sample024 sample008 sample001 sample025 sample026 sample027 sample028 sample029 sample030 sample031.", isFinal: false, confidence: .high)

    _ = stabilizer.update(source: .me, candidates: [story, storyPunctuated], latestAudioTime: 280)
    _ = stabilizer.update(source: .me, candidates: [long, tail], latestAudioTime: 342)
    _ = stabilizer.update(source: .me, candidates: [later], latestAudioTime: 360, forceFinal: true)

    #expect(stabilizer.finalSegments.map(\.text) == [
        "sample015 sample016 sample017 sample018 sample015 sample019 sample020 sample021 sample022",
        "sample001 sample002 sample003 sample004 sample003 sample005 sample006, sample004 sample007 sample008 sample001 sample009 sample010 sample011 sample012 sample004 sample012 sample006.",
        "sample004 sample023 sample024 sample008 sample001 sample025 sample026 sample027 sample028 sample029 sample030 sample031.",
    ])
}

// TS-52-6: A genuinely repeated phrase at a different time is kept.
@Test func stabilizerKeepsRepeatedPhrasesAtDistinctTimes() {
    var stabilizer = SegmentStabilizer()
    let first = TranscriptSegment(source: .others, startOffset: 1, endOffset: 2, text: "Yes, exactly.", isFinal: false, confidence: .high)
    let second = TranscriptSegment(source: .others, startOffset: 6, endOffset: 7, text: "Yes exactly", isFinal: false, confidence: .high)

    _ = stabilizer.update(source: .others, candidates: [first], latestAudioTime: 5)
    _ = stabilizer.update(source: .others, candidates: [second], latestAudioTime: 10, forceFinal: true)

    #expect(stabilizer.finalSegments.count == 2)
}

// TS-52-7: A longer wording over the same span replaces a shorter committed fragment.
@Test func stabilizerReplacesShorterCommittedFragmentWithLongerWording() {
    var stabilizer = SegmentStabilizer()
    let short = TranscriptSegment(source: .me, startOffset: 1, endOffset: 2, text: "sample010 sample011 sample012", isFinal: false, confidence: .high)
    let long = TranscriptSegment(source: .me, startOffset: 0.5, endOffset: 2.2, text: "sample009 sample010 sample011 sample012 sample006", isFinal: false, confidence: .high)

    _ = stabilizer.update(source: .me, candidates: [short], latestAudioTime: 5)
    _ = stabilizer.update(source: .me, candidates: [long], latestAudioTime: 10, forceFinal: true)

    #expect(stabilizer.finalSegments.map(\.text) == ["sample009 sample010 sample011 sample012 sample006"])
}

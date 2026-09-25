import EarsCore
import Foundation
import WhisperKit

public struct TranscriptionFinalization: Sendable {
    public let segments: [TranscriptSegment]
    public let usedAuthoritativePass: Bool
    public let warning: String?
    public let latencies: [String: TimeInterval]

    public init(
        segments: [TranscriptSegment],
        usedAuthoritativePass: Bool,
        warning: String?,
        latencies: [String: TimeInterval]
    ) {
        self.segments = segments
        self.usedAuthoritativePass = usedAuthoritativePass
        self.warning = warning
        self.latencies = latencies
    }
}

actor LocalTranscriptionService {
    static let modelName = "large-v3-v20240930_626MB"
    static let sampleRate = 16_000

    private var engines: [AudioSource: WhisperKit] = [:]
    private var windows: [AudioSource: RollingAudioWindow] = [
        .me: RollingAudioWindow(sampleRate: sampleRate),
        .others: RollingAudioWindow(sampleRate: sampleRate),
    ]
    private var latestTimes: [AudioSource: TimeInterval] = [.me: 0, .others: 0]
    private var lastDecodeTimes: [AudioSource: TimeInterval] = [.me: 0, .others: 0]
    private var gateBank = AdaptiveAudioGateBank(sampleRate: sampleRate)
    private var latestGateAnalysis: [AudioSource: AudioGateAnalysis] = [:]
    private var activityTimelines: [AudioSource: AudioActivityTimeline] = [:]
    private var pendingActivity: [AudioSource: Bool] = [.me: false, .others: false]
    private var decodingSources: Set<AudioSource> = []
    private var decodeWaiters: [AudioSource: [CheckedContinuation<Void, Never>]] = [:]
    private var isFinalizing = false
    private var stabilizer = SegmentStabilizer(overlap: 2)
    private let transcriptReconciler = TranscriptReconciler()
    private let confidencePolicy = TranscriptionConfidencePolicy()
    private var diagnosticsEnabled = false
    private var diagnosticRecords: [SegmentDiagnostics] = []
    private let modelDirectory: URL
    private var loadedFolder: URL?

    init(modelDirectory: URL) {
        self.modelDirectory = modelDirectory
    }

    nonisolated static func transcriptWords(from words: [WordTiming], offset: TimeInterval) -> [TranscriptWord] {
        words.map { word in
            TranscriptWord(
                text: word.word,
                startOffset: offset + Double(word.start),
                endOffset: offset + Double(word.end),
                probability: word.probability
            )
        }
    }

    static func downloadModel(to directory: URL, progress: @escaping @Sendable (Double) -> Void) async throws -> URL {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return try await WhisperKit.download(variant: modelName, downloadBase: directory) { value in
            progress(value.fractionCompleted)
        }
    }

    func load(modelFolder: URL) async throws {
        if loadedFolder == modelFolder, engines.count == AudioSource.allCases.count { return }
        var loaded: [AudioSource: WhisperKit] = [:]
        for source in AudioSource.allCases {
            let config = WhisperKitConfig(
                model: Self.modelName,
                downloadBase: modelDirectory,
                modelFolder: modelFolder.path,
                verbose: false,
                prewarm: source == .me,
                load: true,
                download: false
            )
            loaded[source] = try await WhisperKit(config)
        }
        engines = loaded
        loadedFolder = modelFolder
    }

    func reset() async {
        isFinalizing = true
        for source in AudioSource.allCases {
            await waitForActiveDecode(source: source)
        }
        windows = [
            .me: RollingAudioWindow(sampleRate: Self.sampleRate),
            .others: RollingAudioWindow(sampleRate: Self.sampleRate),
        ]
        latestTimes = [.me: 0, .others: 0]
        lastDecodeTimes = [.me: 0, .others: 0]
        gateBank.reset()
        latestGateAnalysis.removeAll()
        activityTimelines.removeAll()
        pendingActivity = [.me: false, .others: false]
        decodingSources.removeAll()
        decodeWaiters.removeAll()
        stabilizer = SegmentStabilizer(overlap: 2)
        diagnosticRecords.removeAll()
        isFinalizing = false
    }

    /// Options for the live decodes, and the base that `recoveryDecodingOptions()` adjusts
    /// for the whole-file pass.
    ///
    /// `promptTokens` stays unset, so call context never reaches Whisper: WhisperKit 1.1.0
    /// mis-decodes any prompt. `TimestampRulesFilter.sampleBegin(for:)` looks for the
    /// transcribe token only in the first three decoder tokens, which a prompt pushes out
    /// of range, so the timestamp rules switch off and segments become window-long loops.
    /// Word-alignment rows are read at the wrong offset, and more windows fail the
    /// first-token log-probability check and come back empty. Revisit once WhisperKit
    /// fixes these upstream.
    nonisolated static func decodingOptions() -> DecodingOptions {
        DecodingOptions(
            language: "en",
            temperatureFallbackCount: 2,
            skipSpecialTokens: true,
            wordTimestamps: true,
            suppressBlank: true,
            logProbThreshold: -1,
            noSpeechThreshold: nil,
            concurrentWorkerCount: 1,
            chunkingStrategy: .vad
        )
    }

    /// Options for the whole-file pass: the live options with WhisperKit's first-token
    /// check switched off.
    ///
    /// WhisperKit abandons a window whose first sampled token (its opening timestamp)
    /// scores below `firstTokenLogProbThreshold`, -1.5 by default, and resamples it at a
    /// higher temperature. Voice-activity chunks of a long recording often start
    /// mid-sentence and fail that check. The resampled text is garbled, and its window
    /// average log probability, which WhisperKit copies onto every segment, falls below
    /// the confidence policy's rejection floor, so every segment in the window was
    /// dropped, and which windows were lost changed from run to run. Decoded greedily,
    /// the same windows transcribe cleanly. Removing the first-token trigger stops the
    /// random window losses it caused, but the pass is not fully repeatable:
    /// `temperatureFallbackCount` stays at 2, and a window that still fails
    /// WhisperKit's compression-ratio (above 2.4) or average-log-probability (below
    /// -1.0) check is resampled at a higher temperature with unseeded randomness, so
    /// its text can differ between runs. The first-token check is not what keeps text
    /// off silence: `recover` rejects any segment without measured audio activity
    /// under it.
    nonisolated static func recoveryDecodingOptions() -> DecodingOptions {
        var options = decodingOptions()
        options.firstTokenLogProbThreshold = nil
        return options
    }

    func setDiagnosticsEnabled(_ enabled: Bool) {
        diagnosticsEnabled = enabled
        if !enabled {
            diagnosticRecords.removeAll()
            stabilizer.removeDiagnostics()
        }
    }

    func diagnosticsReport() -> [SegmentDiagnostics] {
        diagnosticRecords
    }

    /// The live audio held for one source since the last decode trimmed it, so tests
    /// can check what reached the live decoder and when it starts.
    func liveWindow(for source: AudioSource) -> RollingAudioWindow? {
        windows[source]
    }

    func ingest(_ chunk: AudioChunk) async throws -> [TranscriptSegment]? {
        guard !isFinalizing else { return nil }
        let gateAnalysis = gateBank.analyze(chunk.samples, source: chunk.source)
        latestGateAnalysis[chunk.source] = gateAnalysis
        if gateAnalysis.hasActivity { pendingActivity[chunk.source] = true }
        windows[chunk.source, default: RollingAudioWindow(sampleRate: Self.sampleRate)]
            .append(chunk.samples, at: chunk.timestamp)
        let duration = Double(chunk.samples.count) / Double(Self.sampleRate)
        activityTimelines[chunk.source, default: AudioActivityTimeline()].record(
            active: gateAnalysis.hasActivity,
            start: chunk.timestamp,
            end: chunk.timestamp + duration
        )
        latestTimes[chunk.source] = max(latestTimes[chunk.source] ?? 0, chunk.timestamp + duration)
        let latest = latestTimes[chunk.source] ?? 0
        guard latest - (lastDecodeTimes[chunk.source] ?? 0) >= 8 else { return nil }
        guard !decodingSources.contains(chunk.source) else { return nil }
        decodingSources.insert(chunk.source)
        do {
            let result = try await decode(source: chunk.source, forceFinal: false)
            lastDecodeTimes[chunk.source] = latest
            finishDecode(source: chunk.source)
            return result
        } catch {
            finishDecode(source: chunk.source)
            throw error
        }
    }

    func finalize(
        microphoneAudioURL: URL? = nil,
        systemAudioURL: URL? = nil
    ) async throws -> TranscriptionFinalization {
        let startedAt = ProcessInfo.processInfo.systemUptime
        isFinalizing = true
        for source in AudioSource.allCases {
            await waitForActiveDecode(source: source)
            _ = try await decode(source: source, forceFinal: true)
        }
        let live = stabilizer.finalSegments
        let liveFinalizeLatency = ProcessInfo.processInfo.systemUptime - startedAt
        var latencies: [String: TimeInterval] = [
            "live-finalize": liveFinalizeLatency
        ]

        guard shouldAttemptAuthoritativePass(
            microphoneAudioURL: microphoneAudioURL,
            systemAudioURL: systemAudioURL
        ) else {
            return TranscriptionFinalization(
                segments: live,
                usedAuthoritativePass: false,
                warning: nil,
                latencies: latencies
            )
        }

        let authoritativeStart = ProcessInfo.processInfo.systemUptime
        do {
            let authoritative = try await wholeFilePass(
                microphoneURL: microphoneAudioURL,
                systemURL: systemAudioURL
            )
            latencies["authoritative-pass"] = ProcessInfo.processInfo.systemUptime - authoritativeStart
            return TranscriptionFinalization(
                segments: Self.stitch(
                    live: live,
                    authoritative: authoritative.segments,
                    timelines: authoritative.activityTimelines,
                    reconciler: transcriptReconciler
                ),
                usedAuthoritativePass: true,
                warning: nil,
                latencies: latencies
            )
        } catch {
            latencies["authoritative-pass"] = ProcessInfo.processInfo.systemUptime - authoritativeStart
            return TranscriptionFinalization(
                segments: live,
                usedAuthoritativePass: false,
                warning: "Authoritative transcript pass failed: \(error.localizedDescription)",
                latencies: latencies
            )
        }
    }

    private func shouldAttemptAuthoritativePass(
        microphoneAudioURL: URL?,
        systemAudioURL: URL?
    ) -> Bool {
        recoveryAudioReadable(microphoneAudioURL) || recoveryAudioReadable(systemAudioURL)
    }

    private func recoveryAudioReadable(_ url: URL?) -> Bool {
        guard let url else { return false }
        return FileManager.default.fileExists(atPath: url.path)
    }

    func recover(microphoneURL: URL?, systemURL: URL?) async throws -> [TranscriptSegment] {
        try await wholeFilePass(microphoneURL: microphoneURL, systemURL: systemURL).segments
    }

    /// The accepted whole-file segments, and the activity timeline measured on each
    /// track the pass decoded. A track whose recovery audio could not be analyzed has
    /// no timeline.
    private func wholeFilePass(
        microphoneURL: URL?,
        systemURL: URL?
    ) async throws -> (segments: [TranscriptSegment], activityTimelines: [AudioSource: AudioActivityTimeline]) {
        var recovered: [TranscriptSegment] = []
        var timelines: [AudioSource: AudioActivityTimeline] = [:]
        var readableSourceCount = 0
        for (source, url) in [(AudioSource.me, microphoneURL), (.others, systemURL)] {
            guard let url else { continue }
            guard FileManager.default.fileExists(atPath: url.path), let engine = engines[source] else { continue }
            readableSourceCount += 1
            let startedAt = ProcessInfo.processInfo.systemUptime
            // The whole-file pass sees every second of silence in the call, which
            // is where Whisper invents text. Measure activity independently so the
            // same evidence gates both passes.
            let timeline = RecoveryAudioInspector.activityTimeline(at: url)
            timelines[source] = timeline
            let results = try await engine.transcribe(
                audioPath: url.path,
                decodeOptions: Self.recoveryDecodingOptions()
            )
            let processingLatency = ProcessInfo.processInfo.systemUptime - startedAt
            let timeTokenBegin = engine.tokenizer?.specialTokens.timeTokenBegin
            let decodedSegments = results.flatMap { result in
                result.segments.map { (segment: $0, chunkEnd: Self.chunkEnd(of: result)) }
            }
            for (decodedSegment, chunkEnd) in decodedSegments {
                // Whisper fills a decode window's zero padding with stock phrases, and
                // word alignment carries them into the next chunk's speech, where the
                // activity gate below would accept them.
                let filteredSegment = Self.seamFilteredSegment(
                    decodedSegment,
                    chunkEnd: chunkEnd,
                    timeTokenBegin: timeTokenBegin
                )
                let segment = filteredSegment ?? decodedSegment
                let text = TranscriptSanitizer.clean(segment.text)
                guard !text.isEmpty else { continue }
                let activeAudioDuration = Self.activeAudioDuration(
                    in: timeline,
                    startOffset: Double(segment.start),
                    endOffset: Double(segment.end)
                )
                let classification = filteredSegment == nil
                    ? SegmentClassification(decision: .rejected, rejectionReason: .outsideDecodeWindow)
                    : confidencePolicy.classify(
                        noSpeechProbability: segment.noSpeechProb,
                        averageLogProbability: segment.avgLogprob,
                        secondsSinceLastActivity: timeline?.secondsOfSilence(before: Double(segment.start)) ?? 0,
                        activeAudioDuration: activeAudioDuration,
                        wordCount: Self.wordCount(text)
                    )
                let diagnostics = SegmentDiagnostics(
                    source: source,
                    startOffset: Double(segment.start),
                    endOffset: Double(segment.end),
                    candidateText: text,
                    rms: diagnosticsEnabled
                        ? RecoveryAudioInspector.rms(
                            at: url,
                            startOffset: Double(segment.start),
                            endOffset: Double(segment.end)
                        )
                        : 0,
                    noSpeechProbability: segment.noSpeechProb,
                    averageLogProbability: segment.avgLogprob,
                    processingLatency: processingLatency,
                    decision: classification.decision,
                    rejectionReason: classification.rejectionReason,
                    activeAudioDuration: activeAudioDuration
                )
                if diagnosticsEnabled { diagnosticRecords.append(diagnostics) }
                guard classification.decision == .accepted else { continue }
                recovered.append(TranscriptSegment(
                    source: source,
                    startOffset: Double(segment.start),
                    endOffset: Double(segment.end),
                    text: text,
                    isFinal: true,
                    confidence: classification.confidence,
                    diagnostics: diagnosticsEnabled ? diagnostics : nil,
                    words: Self.transcriptWords(from: segment.words ?? [], offset: 0)
                ))
            }
        }
        guard readableSourceCount > 0 else { throw LocalTranscriptionError.noRecoveryAudio }
        return (recovered.sorted { $0.startOffset < $1.startOffset }, timelines)
    }

    /// The finalized transcript when the whole-file pass succeeded: live hypotheses
    /// reconciled against the whole-file text, then any live text the reconciler kept
    /// on audio without measured activity removed. The order matters: the activity
    /// check must see the fragments the reconciler kept, not whole live segments.
    nonisolated static func stitch(
        live: [TranscriptSegment],
        authoritative: [TranscriptSegment],
        timelines: [AudioSource: AudioActivityTimeline],
        reconciler: TranscriptReconciler = TranscriptReconciler()
    ) -> [TranscriptSegment] {
        removingGapFillWithoutActivity(
            from: reconciler.reconcile(stabilized: live, authoritative: authoritative),
            authoritative: authoritative,
            timelines: timelines
        )
    }

    /// Removes live text that the reconciler kept in the whole-file pass's gaps when
    /// the whole-file pass's activity timeline for its track shows too little activity
    /// under it: the check `recover` applies to whole-file text, with the same padding
    /// and per-word requirement, on the same recovery audio. The live gate runs on
    /// capture chunks and can open where the gate over the retained audio stays closed.
    ///
    /// The check runs on what the reconciler kept, not on whole live segments, because
    /// a live segment that straddles whole-file coverage keeps only its uncovered
    /// words, and those can lie on silence while the rest of the segment does not.
    /// Whole-file segments, and live text on a track without a timeline, are kept.
    nonisolated static func removingGapFillWithoutActivity(
        from reconciled: [TranscriptSegment],
        authoritative: [TranscriptSegment],
        timelines: [AudioSource: AudioActivityTimeline]
    ) -> [TranscriptSegment] {
        let authoritativeIDs = Set(authoritative.map(\.id))
        return reconciled.filter { segment in
            guard !authoritativeIDs.contains(segment.id),
                  let activeAudioDuration = activeAudioDuration(
                      in: timelines[segment.source],
                      startOffset: segment.startOffset,
                      endOffset: segment.endOffset
                  )
            else { return true }
            return activeAudioDuration >= TranscriptionConfidencePolicy.requiredActiveAudioDuration(
                wordCount: wordCount(segment.text)
            )
        }
    }

    /// Applies `DecodeWindowSeamFilter` to one whole-file segment. Returns nil when
    /// Whisper wrote the segment into its decode window's zero padding; otherwise the
    /// segment with out-of-window words clamped or removed and its text, start, and end
    /// rebuilt from the words it keeps.
    ///
    /// Word starts decide which words lie past the window's audio, because they are the
    /// only per-word timing WhisperKit returns. They are not enough to drop a segment:
    /// alignment can slide a real short reply past the end of a chunk too. The decoder's
    /// own timestamp tokens confirm the padding case, since WhisperKit overwrites the
    /// segment's `start` and `end` with the aligned word times.
    nonisolated static func seamFilteredSegment(
        _ segment: TranscriptionSegment,
        chunkEnd: TimeInterval,
        timeTokenBegin: Int?,
        filter: DecodeWindowSeamFilter = DecodeWindowSeamFilter()
    ) -> TranscriptionSegment? {
        guard let timings = segment.words, !timings.isEmpty else { return segment }
        let windowStart = Double(segment.seek) / Double(sampleRate)
        let outcome = filter.filter(
            words: transcriptWords(from: timings, offset: 0),
            decodedAudioEnd: DecodeWindowSeamFilter.decodedAudioEnd(windowStart: windowStart, chunkEnd: chunkEnd),
            decoderEnd: timeTokenBegin.flatMap { decoderEnd(of: segment, timeTokenBegin: $0) }
        )
        switch outcome {
        case .unchanged:
            return segment
        case .dropped:
            return nil
        case let .adjusted(words):
            var adjusted = segment
            adjusted.words = zip(timings, words).map { timing, word in
                WordTiming(
                    word: timing.word,
                    tokens: timing.tokens,
                    start: Float(word.startOffset),
                    end: Float(word.endOffset),
                    probability: timing.probability
                )
            }
            if words.count < timings.count {
                adjusted.text = timings.prefix(words.count).map(\.word).joined()
            }
            adjusted.start = Float(words[0].startOffset)
            adjusted.end = Float(words[words.count - 1].endOffset)
            return adjusted
        }
    }

    /// The end of the voice-activity chunk a whole-file result was decoded from.
    /// WhisperKit decodes each chunk as its own run of windows, and no window reaches
    /// past its chunk.
    nonisolated static func chunkEnd(of result: TranscriptionResult) -> TimeInterval {
        Double(result.seekTime ?? 0) + result.timings.inputAudioSeconds
    }

    /// Where the decoder placed the end of a segment: its last timestamp token, which is
    /// relative to the segment's decode window.
    nonisolated static func decoderEnd(of segment: TranscriptionSegment, timeTokenBegin: Int) -> TimeInterval? {
        guard let lastTimestamp = segment.tokens.filter({ $0 >= timeTokenBegin }).max() else { return nil }
        return Double(segment.seek) / Double(sampleRate)
            + Double(lastTimestamp - timeTokenBegin) * Double(WhisperKit.secondsPerTimeToken)
    }

    private func decode(source: AudioSource, forceFinal: Bool) async throws -> [TranscriptSegment] {
        guard let engine = engines[source] else { throw NSError(domain: "Ears", code: 1, userInfo: [NSLocalizedDescriptionKey: "The local model is not loaded."]) }
        guard let rollingWindow = windows[source], !rollingWindow.samples.isEmpty else { return stabilizer.visibleSegments }
        guard pendingActivity[source] == true else {
            let visible = stabilizer.update(
                source: source,
                candidates: [],
                latestAudioTime: latestTimes[source] ?? 0,
                forceFinal: forceFinal
            )
            if !forceFinal { windows[source]?.trim(keeping: 2) }
            return visible
        }
        pendingActivity[source] = false
        let snapshot = rollingWindow.suffix(maxDuration: 10)
        let windowStart = snapshot.startTime
        let window = snapshot.samples
        let decodedThrough = windowStart + Double(window.count) / Double(Self.sampleRate)
        let latestAudioTime = latestTimes[source] ?? decodedThrough
        let gateAnalysis = latestGateAnalysis[source]
        let options = Self.decodingOptions()
        let startedAt = ProcessInfo.processInfo.systemUptime
        let results: [TranscriptionResult]
        do {
            results = try await engine.transcribe(audioArray: window, decodeOptions: options)
        } catch {
            pendingActivity[source] = true
            throw error
        }
        let processingLatency = ProcessInfo.processInfo.systemUptime - startedAt
        windows[source]?.trim(before: decodedThrough - 2)
        let timeline = activityTimelines[source]
        activityTimelines[source]?.trim(before: decodedThrough - 30)
        var candidates: [TranscriptSegment] = []
        for segment in results.flatMap(\.segments) {
            let text = TranscriptSanitizer.clean(segment.text)
            guard !text.isEmpty else { continue }
            let activeAudioDuration = Self.activeAudioDuration(
                in: timeline,
                startOffset: windowStart + Double(segment.start),
                endOffset: windowStart + Double(segment.end)
            )
            let classification = confidencePolicy.classify(
                noSpeechProbability: segment.noSpeechProb,
                averageLogProbability: segment.avgLogprob,
                secondsSinceLastActivity: gateAnalysis?.secondsOfSilence(
                    before: windowStart + Double(segment.start),
                    latestAudioTime: latestAudioTime
                ) ?? 0,
                activeAudioDuration: activeAudioDuration,
                wordCount: Self.wordCount(text)
            )
            let diagnostics = SegmentDiagnostics(
                source: source,
                startOffset: windowStart + Double(segment.start),
                endOffset: windowStart + Double(segment.end),
                candidateText: text,
                rms: diagnosticsEnabled
                    ? rms(
                        samples: window,
                        startOffset: Double(segment.start),
                        endOffset: Double(segment.end)
                    )
                    : 0,
                noSpeechProbability: segment.noSpeechProb,
                averageLogProbability: segment.avgLogprob,
                processingLatency: processingLatency,
                decision: classification.decision,
                rejectionReason: classification.rejectionReason,
                activeAudioDuration: activeAudioDuration
            )
            if diagnosticsEnabled { diagnosticRecords.append(diagnostics) }
            guard classification.decision != .rejected else { continue }
            candidates.append(TranscriptSegment(
                source: source,
                startOffset: diagnostics.startOffset,
                endOffset: diagnostics.endOffset,
                text: text,
                isFinal: forceFinal,
                confidence: classification.confidence,
                diagnostics: diagnosticsEnabled ? diagnostics : nil,
                words: Self.transcriptWords(from: segment.words ?? [], offset: windowStart)
            ))
        }
        return stabilizer.update(
            source: source,
            candidates: candidates,
            latestAudioTime: latestAudioTime,
            forceFinal: forceFinal
        )
    }

    private func waitForActiveDecode(source: AudioSource) async {
        guard decodingSources.contains(source) else { return }
        await withCheckedContinuation { continuation in
            decodeWaiters[source, default: []].append(continuation)
        }
    }

    private func finishDecode(source: AudioSource) {
        decodingSources.remove(source)
        let waiters = decodeWaiters.removeValue(forKey: source) ?? []
        for waiter in waiters { waiter.resume() }
    }

    nonisolated static func wordCount(_ text: String) -> Int {
        text.split(whereSeparator: \.isWhitespace).count
    }

    nonisolated static func activeAudioDuration(
        in timeline: AudioActivityTimeline?,
        startOffset: TimeInterval,
        endOffset: TimeInterval
    ) -> TimeInterval? {
        guard let timeline else { return nil }
        let padding = TranscriptionConfidencePolicy.activityPadding
        return timeline.activeDuration(
            from: min(startOffset, endOffset) - padding,
            to: max(startOffset, endOffset) + padding
        )
    }

    private func rms(samples: [Float], startOffset: TimeInterval, endOffset: TimeInterval) -> Float {
        let lowerBound = min(samples.count, max(0, Int(startOffset * Double(Self.sampleRate))))
        let upperBound = min(samples.count, max(lowerBound, Int(endOffset * Double(Self.sampleRate))))
        guard upperBound > lowerBound else { return 0 }
        return AudioSignalMetrics(samples: Array(samples[lowerBound..<upperBound])).rms
    }
}

private enum LocalTranscriptionError: LocalizedError {
    case noRecoveryAudio

    var errorDescription: String? {
        "The temporary recovery audio is missing or unreadable."
    }
}

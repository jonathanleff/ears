import Combine
import EarsCore
import Foundation

enum CoachingMode: Equatable {
    case disabled
    case active
    case paused
}

@MainActor
final class CoachingCoordinator: ObservableObject {
    static let maximumTranscriptChunkUnicodeScalars = 24_000

    @Published private(set) var mode: CoachingMode = .disabled
    @Published private(set) var record: CoachingRecord?
    @Published private(set) var isWorking = false
    @Published private(set) var errorMessage: String?
    @Published private(set) var statusMessage = "Coaching is off"

    var onRecordChange: ((CoachingRecord?) -> Void)?

    private let provider: any CoachingProviding
    private let minimumLiveInterval: Duration
    private var context: CallContext?
    private var configuredModel: String?
    private var pending: [CoachingTranscriptMoment] = []
    private var acknowledgedFingerprints: Set<String> = []
    private var queuedFingerprints: Set<String> = []
    private var rollingState = ""
    private var liveTask: Task<Void, Never>?
    private var postTask: Task<Void, Never>?
    private var liveGeneration: UInt64 = 0
    private var postGeneration: UInt64 = 0
    private var liveGenerationsToRequeue: Set<UInt64> = []
    private var lastLiveRequestAt: ContinuousClock.Instant?

    init(provider: any CoachingProviding, minimumLiveInterval: Duration = .seconds(20)) {
        self.provider = provider
        self.minimumLiveInterval = minimumLiveInterval
    }

    func enable(session: TranscriptSession, configuredModel: String?) {
        context = session.appliedCallContext?.context
        self.configuredModel = configuredModel
        let provider = CoachingProviderIdentity(
            name: "Claude Code",
            configuredModel: configuredModel,
            actualModel: nil
        )
        var enabledRecord = if let saved = session.coaching,
            saved.provider.name == provider.name,
            saved.provider.configuredModel == provider.configuredModel
        {
            saved
        } else {
            CoachingRecord(consentedAt: Date(), provider: provider)
        }
        enabledRecord.consentedAt = Date()
        record = enabledRecord
        lastLiveRequestAt = nil
        mode = .active
        errorMessage = nil
        statusMessage = "Sending finalized transcript text through Claude Code"
        publishRecord()
        scheduleDrain()
    }

    func pause() {
        guard mode == .active else { return }
        mode = .paused
        if liveTask != nil { liveGenerationsToRequeue.insert(liveGeneration) }
        liveTask?.cancel()
        postGeneration &+= 1
        postTask?.cancel()
        isWorking = false
        statusMessage = pending.isEmpty ? "Coaching paused" : "Coaching paused; transcript is queued"
    }

    func resume() {
        guard mode == .paused else { return }
        mode = .active
        errorMessage = nil
        statusMessage = pending.isEmpty ? "Coaching active" : "Coaching catching up"
        scheduleDrain()
    }

    func disable() {
        mode = .disabled
        liveGeneration &+= 1
        postGeneration &+= 1
        liveGenerationsToRequeue.removeAll()
        liveTask?.cancel()
        postTask?.cancel()
        liveTask = nil
        postTask = nil
        isWorking = false
        pending.removeAll()
        queuedFingerprints.removeAll()
        statusMessage = "Coaching disabled; saved results retained"
    }

    func clear() {
        disable()
        record = nil
        rollingState = ""
        acknowledgedFingerprints.removeAll()
        errorMessage = nil
        statusMessage = "Coaching data cleared"
        publishRecord()
    }

    func prepareForFinalization() {
        guard mode == .active else { return }
        liveGeneration &+= 1
        liveGenerationsToRequeue.removeAll()
        liveTask?.cancel()
        pending.removeAll()
        queuedFingerprints.removeAll()
        isWorking = false
        statusMessage = "Waiting for the finalized transcript"
    }

    func ingest(_ segments: [TranscriptSegment], speakerNames: [String: String]) {
        guard mode != .disabled else { return }
        let moments = boundedMoments(CoachingTranscriptMoment.make(from: segments, speakerNames: speakerNames))
        for moment in moments where !acknowledgedFingerprints.contains(moment.fingerprint)
            && !queuedFingerprints.contains(moment.fingerprint) {
            pending.append(moment)
            queuedFingerprints.insert(moment.fingerprint)
        }
        if mode == .active { scheduleDrain() }
        if mode == .paused, !pending.isEmpty { statusMessage = "Coaching paused; transcript is queued" }
    }

    func generatePostCall(for session: TranscriptSession) {
        guard mode == .active else { return }
        let priorLiveTask = liveTask
        let priorPostTask = postTask
        liveGeneration &+= 1
        liveGenerationsToRequeue.removeAll()
        liveTask?.cancel()
        liveTask = nil
        pending.removeAll()
        queuedFingerprints.removeAll()
        postGeneration &+= 1
        postTask?.cancel()
        let moments = boundedMoments(CoachingTranscriptMoment.make(
            from: session.segments,
            speakerNames: session.speakerNames
        ))
        guard !moments.isEmpty else {
            errorMessage = "There is no finalized transcript to analyze."
            return
        }
        isWorking = true
        errorMessage = nil
        statusMessage = "Generating post-call analysis…"
        let generation = postGeneration
        postTask = Task { [weak self] in
            await priorLiveTask?.value
            await priorPostTask?.value
            guard !Task.isCancelled else { return }
            await self?.runPostCall(
                moments: moments,
                context: session.appliedCallContext?.context,
                generation: generation
            )
        }
    }

    var postCallGeneration: UInt64 { postGeneration }

    func waitForPostCall() async {
        await postTask?.value
    }

    private func scheduleDrain() {
        guard liveTask == nil, mode == .active, !pending.isEmpty else { return }
        liveGeneration &+= 1
        let generation = liveGeneration
        liveTask = Task { [weak self] in
            await self?.drain(generation: generation)
        }
    }

    private func drain(generation: UInt64) async {
        defer {
            finishLiveTask(generation: generation)
        }
        while generation == liveGeneration, mode == .active, !pending.isEmpty, !Task.isCancelled {
            let moments = nextChunk()
            let requestMoments = moments.enumerated().map { index, moment in
                CoachingTranscriptMoment(
                    token: String(format: "T%04d", index + 1),
                    evidence: moment.evidence,
                    splitPart: moment.splitPart
                )
            }
            isWorking = true
            statusMessage = pending.isEmpty ? "Generating live coaching…" : "Coaching catching up"
            do {
                try await enforceLiveInterval()
                try Task.checkCancellation()
                guard generation == liveGeneration, mode == .active else { return }
                let response = try await provider.live(LiveCoachingRequest(
                    context: context,
                    moments: requestMoments,
                    stateSummary: rollingState,
                    configuredModel: configuredModel
                ))
                lastLiveRequestAt = ContinuousClock().now
                guard !Task.isCancelled, generation == liveGeneration, mode == .active else {
                    requeueIfRequested(moments, generation: generation)
                    return
                }
                rollingState = response.stateSummary
                for moment in moments {
                    queuedFingerprints.remove(moment.fingerprint)
                    acknowledgedFingerprints.insert(moment.fingerprint)
                }
                if var current = record {
                    current.append(response.suggestions)
                    current.provider.actualModel = mergingReportedModels(
                        current.provider.actualModel,
                        response.actualModel
                    )
                    current.lastTransmissionAt = Date()
                    record = current
                    publishRecord()
                }
                errorMessage = nil
                statusMessage = pending.isEmpty ? "Coaching active" : "Coaching catching up"
            } catch is CancellationError {
                requeueIfRequested(moments, generation: generation)
                return
            } catch {
                guard !Task.isCancelled, generation == liveGeneration, mode == .active else {
                    requeueIfRequested(moments, generation: generation)
                    return
                }
                pending.insert(contentsOf: moments, at: 0)
                mode = .paused
                errorMessage = error.localizedDescription
                statusMessage = "Coaching paused after an error; Resume to retry"
                return
            }
        }
    }

    private func finishLiveTask(generation: UInt64) {
        guard generation == liveGeneration else { return }
        liveTask = nil
        isWorking = false
        if mode == .active, !pending.isEmpty { scheduleDrain() }
    }

    private func requeueIfRequested(_ moments: [CoachingTranscriptMoment], generation: UInt64) {
        guard liveGenerationsToRequeue.remove(generation) != nil else { return }
        pending.insert(contentsOf: moments, at: 0)
        if mode == .active { scheduleDrain() }
    }

    private func enforceLiveInterval() async throws {
        guard minimumLiveInterval > .zero, let lastLiveRequestAt else { return }
        let clock = ContinuousClock()
        let deadline = lastLiveRequestAt.advanced(by: minimumLiveInterval)
        if clock.now < deadline { try await clock.sleep(until: deadline) }
    }

    private func nextChunk() -> [CoachingTranscriptMoment] {
        var count = 0
        var end = 0
        for moment in pending {
            let next = moment.text.unicodeScalars.count
            if end > 0, count + next > Self.maximumTranscriptChunkUnicodeScalars { break }
            count += next
            end += 1
        }
        let chunk = Array(pending.prefix(max(1, end)))
        pending.removeFirst(chunk.count)
        return chunk
    }

    private func runPostCall(
        moments: [CoachingTranscriptMoment],
        context: CallContext?,
        generation: UInt64
    ) async {
        defer {
            if generation == postGeneration {
                postTask = nil
                isWorking = false
            }
        }
        do {
            var combined = PostCallAnalysis()
            var actualModel: String?
            var chunkAnalyses: [PostCallAnalysis] = []
            let transcriptChunks = chunks(from: moments)
            for chunk in transcriptChunks {
                try Task.checkCancellation()
                let response = try await provider.postCall(PostCallCoachingRequest(
                    context: context,
                    moments: chunk,
                    configuredModel: configuredModel
                ))
                chunkAnalyses.append(response.analysis)
                combined.summary += response.analysis.summary
                combined.decisions += response.analysis.decisions
                combined.actionItems += response.analysis.actionItems
                combined.unresolvedQuestions += response.analysis.unresolvedQuestions
                combined.risks += response.analysis.risks
                combined.feedback += response.analysis.feedback
                actualModel = mergingReportedModels(actualModel, response.actualModel)
            }
            if transcriptChunks.count > 1 {
                let response = try await synthesizeAnalyses(chunkAnalyses, context: context)
                combined = response.analysis
                actualModel = mergingReportedModels(actualModel, response.actualModel)
            }
            guard !Task.isCancelled, generation == postGeneration, mode == .active else { return }
            if var current = record {
                current.postCallAnalysis = combined
                current.provider.actualModel = mergingReportedModels(
                    current.provider.actualModel,
                    actualModel
                )
                current.lastTransmissionAt = Date()
                record = current
                publishRecord()
            }
            statusMessage = "Post-call analysis ready"
            errorMessage = nil
        } catch is CancellationError {
            return
        } catch {
            errorMessage = error.localizedDescription
            statusMessage = "Post-call coaching unavailable; transcript is ready"
        }
    }

    private func chunks(from moments: [CoachingTranscriptMoment]) -> [[CoachingTranscriptMoment]] {
        var result: [[CoachingTranscriptMoment]] = []
        var chunk: [CoachingTranscriptMoment] = []
        var count = 0
        for moment in moments {
            let next = moment.text.unicodeScalars.count
            if !chunk.isEmpty, count + next > Self.maximumTranscriptChunkUnicodeScalars {
                result.append(chunk)
                chunk = []
                count = 0
            }
            chunk.append(moment)
            count += next
        }
        if !chunk.isEmpty { result.append(chunk) }
        return result
    }

    private func boundedMoments(_ moments: [CoachingTranscriptMoment]) -> [CoachingTranscriptMoment] {
        moments.flatMap { moment in
            let scalars = moment.text.unicodeScalars
            guard scalars.count > Self.maximumTranscriptChunkUnicodeScalars else { return [moment] }
            var result: [CoachingTranscriptMoment] = []
            var start = scalars.startIndex
            var part = 1
            while start < scalars.endIndex {
                let end = scalars.index(
                    start,
                    offsetBy: Self.maximumTranscriptChunkUnicodeScalars,
                    limitedBy: scalars.endIndex
                ) ?? scalars.endIndex
                var evidence = moment.evidence
                evidence.id = UUID()
                evidence.quote = String(String.UnicodeScalarView(scalars[start..<end]))
                result.append(CoachingTranscriptMoment(
                    token: "\(moment.token).\(part)",
                    evidence: evidence,
                    splitPart: part
                ))
                start = end
                part += 1
            }
            return result
        }
    }

    private func synthesisEvidenceMoments(from analysis: PostCallAnalysis) -> [CoachingTranscriptMoment] {
        let findings = analysis.summary
            + analysis.decisions
            + analysis.actionItems
            + analysis.unresolvedQuestions
            + analysis.risks
            + analysis.feedback
        var seen: Set<String> = []
        var evidence: [CoachingEvidence] = []
        for item in findings {
            for citation in item.evidence {
                let key = "\(citation.source.rawValue)|\(citation.startOffset)|\(citation.endOffset)|\(citation.quote)"
                if seen.insert(key).inserted { evidence.append(citation) }
            }
        }
        return evidence.enumerated().map { index, citation in
            CoachingTranscriptMoment(token: String(format: "S%04d", index + 1), evidence: citation)
        }
    }

    private func synthesizeAnalyses(
        _ analyses: [PostCallAnalysis],
        context: CallContext?
    ) async throws -> PostCallCoachingResponse {
        var level = analyses.map { boundedAnalysisForSynthesis($0, maximumItemsPerSection: 3) }
        var actualModel: String?
        while level.count > 1 {
            var nextLevel: [PostCallAnalysis] = []
            for batch in synthesisBatches(level) {
                try Task.checkCancellation()
                let draft = mergedAnalysis(batch)
                let evidenceMoments = synthesisEvidenceMoments(from: draft)
                guard !evidenceMoments.isEmpty else {
                    nextLevel.append(draft)
                    continue
                }
                let response = try await provider.synthesizePostCall(PostCallSynthesisRequest(
                    context: context,
                    draftAnalysis: draft,
                    evidenceMoments: evidenceMoments,
                    configuredModel: configuredModel
                ))
                nextLevel.append(boundedAnalysisForSynthesis(
                    response.analysis,
                    maximumItemsPerSection: 1
                ))
                actualModel = mergingReportedModels(actualModel, response.actualModel)
            }
            level = nextLevel
        }
        return PostCallCoachingResponse(
            analysis: level.first ?? PostCallAnalysis(),
            actualModel: actualModel
        )
    }

    private func synthesisBatches(_ analyses: [PostCallAnalysis]) -> [[PostCallAnalysis]] {
        var result: [[PostCallAnalysis]] = []
        var batch: [PostCallAnalysis] = []
        for analysis in analyses {
            let candidate = batch + [analysis]
            if !batch.isEmpty,
               synthesisCost(mergedAnalysis(candidate)) > Self.maximumTranscriptChunkUnicodeScalars {
                result.append(batch)
                batch = [analysis]
            } else {
                batch = candidate
            }
        }
        if !batch.isEmpty { result.append(batch) }
        return result
    }

    private func synthesisCost(_ analysis: PostCallAnalysis) -> Int {
        let findings = analysis.summary
            + analysis.decisions
            + analysis.actionItems
            + analysis.unresolvedQuestions
            + analysis.risks
            + analysis.feedback
        return findings.reduce(4_000) { total, finding in
            total + finding.text.unicodeScalars.count
                + finding.evidence.reduce(120) { $0 + $1.quote.unicodeScalars.count }
        }
    }

    private func mergedAnalysis(_ analyses: [PostCallAnalysis]) -> PostCallAnalysis {
        analyses.reduce(into: PostCallAnalysis()) { result, analysis in
            result.summary += analysis.summary
            result.decisions += analysis.decisions
            result.actionItems += analysis.actionItems
            result.unresolvedQuestions += analysis.unresolvedQuestions
            result.risks += analysis.risks
            result.feedback += analysis.feedback
        }
    }

    private func boundedAnalysisForSynthesis(
        _ analysis: PostCallAnalysis,
        maximumItemsPerSection: Int
    ) -> PostCallAnalysis {
        func findings(_ values: [CoachingFinding]) -> [CoachingFinding] {
            values.prefix(maximumItemsPerSection).compactMap { value in
                var result = value
                result.text = bounded(value.text, maximumUnicodeScalars: 300)
                result.evidence = value.evidence.prefix(2).map { evidence in
                    var citation = evidence
                    citation.quote = bounded(evidence.quote, maximumUnicodeScalars: 250)
                    return citation
                }
                guard !result.evidence.isEmpty else { return nil }
                return result
            }
        }
        return PostCallAnalysis(
            summary: findings(analysis.summary),
            decisions: findings(analysis.decisions),
            actionItems: findings(analysis.actionItems),
            unresolvedQuestions: findings(analysis.unresolvedQuestions),
            risks: findings(analysis.risks),
            feedback: findings(analysis.feedback)
        )
    }

    private func bounded(_ value: String, maximumUnicodeScalars: Int) -> String {
        guard value.unicodeScalars.count > maximumUnicodeScalars else { return value }
        return String(String.UnicodeScalarView(value.unicodeScalars.prefix(maximumUnicodeScalars)))
    }

    private func mergingReportedModels(_ lhs: String?, _ rhs: String?) -> String? {
        let models = [lhs, rhs]
            .compactMap { $0 }
            .flatMap { $0.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) } }
            .filter { !$0.isEmpty }
        guard !models.isEmpty else { return nil }
        return Array(Set(models)).sorted().joined(separator: ", ")
    }

    private func publishRecord() {
        onRecordChange?(record)
    }
}

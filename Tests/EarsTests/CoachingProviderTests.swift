import EarsCore
import Foundation
import Testing
@testable import Ears

// TS-4: Claude Code is launched without tools, customization, or prompt text in argv.
@Test func claudeCommandUsesSafePrintModeAndKeepsPromptOutOfArguments() {
    let secret = "PRIVATE_TRANSCRIPT_TEXT"
    let command = ClaudeCodeCommand(model: "sonnet", jsonSchema: "{\"type\":\"object\"}")
    let arguments = command.arguments

    #expect(arguments.contains("--print"))
    #expect(arguments.contains("--safe-mode"))
    #expect(arguments.contains("--restricted"))
    #expect(arguments.contains("--strict-mcp-config"))
    #expect(arguments.contains("--no-session-persistence"))
    #expect(arguments.contains("--disable-slash-commands"))
    #expect(arguments.contains("--tools"))
    #expect(arguments.contains(""))
    #expect(arguments.contains("--json-schema"))
    #expect(arguments.contains("--model"))
    #expect(arguments.contains("sonnet"))
    #expect(!arguments.contains { $0.contains(secret) })
}

// TS-5: Only finalized transcript moments enter coaching requests.
@Test func coachingMomentsIncludeOnlyFinalizedSegmentsAndHaveStableTokens() {
    let draft = TranscriptSegment(source: .me, startOffset: 0, endOffset: 1, text: "Draft", isFinal: false)
    let final = TranscriptSegment(source: .others, startOffset: 2, endOffset: 3, text: "Final", isFinal: true)
    let moments = CoachingTranscriptMoment.make(from: [draft, final], speakerNames: [:])

    #expect(moments.count == 1)
    #expect(moments[0].token == "T0001")
    #expect(moments[0].text == "Final")
    #expect(moments[0].evidence.quote == "Final")
}

@Test func coachingMomentsBoundOutboundSpeakerNames() {
    let speakerID = "remote-1"
    let segment = TranscriptSegment(
        source: .others,
        startOffset: 0,
        endOffset: 1,
        text: "Final",
        isFinal: true,
        speakerAssignment: SpeakerAssignment(speakerID: speakerID, confidence: .high)
    )
    let moments = CoachingTranscriptMoment.make(
        from: [segment],
        speakerNames: [speakerID: String(repeating: "a", count: 1_000)]
    )

    #expect(moments[0].evidence.speakerName.unicodeScalars.count == 128)
}

// Automatic sessions label microphone speakers too; coaching uses those names.
@Test func coachingMomentsUseMicrophoneSpeakerNamesWhenAssigned() {
    let colleague = TranscriptSegment(
        source: .me, startOffset: 0, endOffset: 1, text: "Room", isFinal: true,
        speakerAssignment: SpeakerAssignment(speakerID: "room-2", confidence: .high)
    )
    let unassigned = TranscriptSegment(source: .me, startOffset: 2, endOffset: 3, text: "Mine", isFinal: true)
    let moments = CoachingTranscriptMoment.make(from: [colleague, unassigned], speakerNames: ["room-2": "Priya"])

    // Someone else was on the microphone, so an unassigned line is not the user.
    #expect(moments.map(\.evidence.speakerName) == ["Priya", "Speaker"])
    // A headphones call's unassigned microphone lines are still the user.
    #expect(CoachingTranscriptMoment.make(from: [unassigned], speakerNames: [:]).map(\.evidence.speakerName) == ["Me"])
}

// TS-6: Structured output may cite only transcript tokens present in the request.
@Test func liveResponseParserDropsUnknownEvidenceAndReportsActualModel() throws {
    let moment = CoachingTranscriptMoment(
        token: "T0001",
        evidence: CoachingEvidence(
            startOffset: 2,
            endOffset: 3,
            source: .others,
            speakerName: "Others",
            quote: "Could we decide today?"
        )
    )
    let json = """
    {
      "modelUsage": {
        "claude-haiku-4-5": {"inputTokens": 20},
        "claude-sonnet-4-6": {"inputTokens": 20}
      },
      "structured_output": {
        "stateSummary": "A decision is pending.",
        "suggestions": [
          {"category":"followUp","message":"Ask for the decision.","evidenceTokens":["T0001","T0001"]},
          {"category":"pacing","message":"Slow down.","evidenceTokens":["MISSING"]}
        ]
      }
    }
    """
    let response = try ClaudeCodeResponseParser.live(data: Data(json.utf8), moments: [moment])

    #expect(response.actualModel == "claude-haiku-4-5, claude-sonnet-4-6")
    #expect(response.stateSummary == "A decision is pending.")
    #expect(response.suggestions.count == 1)
    #expect(response.suggestions[0].evidence == [moment.evidence])
}

// TS-8: The provider sends private content through stdin and maps structured CLI output.
@Test func claudeProviderUsesStdinAndConfiguredModel() async throws {
    let runner = RecordingProcessRunner(output: Data("""
    {
      "modelUsage": {"claude-sonnet-4-6": {}},
      "structured_output": {
        "stateSummary": "bounded state",
        "suggestions": [
          {"category":"followUp","message":"Ask who owns it.","evidenceTokens":["T0001"]}
        ]
      }
    }
    """.utf8))
    let provider = ClaudeCodeCoachingProvider(
        executableURL: URL(fileURLWithPath: "/fake/claude"),
        processRunner: runner
    )
    let privateText = "PRIVATE_TRANSCRIPT_TEXT"
    let moment = CoachingTranscriptMoment(
        token: "T0001",
        evidence: CoachingEvidence(
            startOffset: 1,
            endOffset: 2,
            source: .others,
            speakerName: "Others",
            quote: privateText
        )
    )

    let response = try await provider.live(LiveCoachingRequest(
        context: CallContext(meetingPurpose: "Planning"),
        moments: [moment],
        stateSummary: "",
        configuredModel: "sonnet"
    ))
    let invocation = try #require(await runner.invocations.first)
    #expect(invocation.executableURL.path == "/fake/claude")
    #expect(invocation.arguments.contains("sonnet"))
    #expect(!invocation.arguments.contains { $0.contains(privateText) })
    #expect(String(decoding: invocation.standardInput, as: UTF8.self).contains(privateText))
    #expect(response.suggestions.count == 1)
    #expect(response.actualModel == "claude-sonnet-4-6")
}

// TS-8b: The real process runner streams stdin and captures stdout without a shell.
@Test func foundationProcessRunnerRoundTripsStandardInput() async throws {
    let runner = FoundationCoachingProcessRunner()
    let input = Data("private input via stdin".utf8)
    let result = try await runner.run(CoachingProcessInvocation(
        executableURL: URL(fileURLWithPath: "/bin/cat"),
        arguments: [],
        standardInput: input,
        timeout: .seconds(2),
        maximumOutputBytes: 1_000
    ))
    #expect(result.exitCode == 0)
    #expect(result.standardOutput == input)
    #expect(result.standardError.isEmpty)
}

// TS-8c: Process failures are bounded and surfaced as stable, user-facing errors.
@Test func foundationProcessRunnerRejectsMissingExecutable() async {
    let runner = FoundationCoachingProcessRunner()
    await #expect(throws: CoachingProcessError.executableUnavailable("/missing/claude")) {
        try await runner.run(CoachingProcessInvocation(
            executableURL: URL(fileURLWithPath: "/missing/claude"),
            arguments: [],
            standardInput: Data(),
            timeout: .seconds(1),
            maximumOutputBytes: 1_000
        ))
    }
}

@Test func foundationProcessRunnerEnforcesTimeout() async {
    let runner = FoundationCoachingProcessRunner()
    let clock = ContinuousClock()
    let started = clock.now
    await #expect(throws: CoachingProcessError.timedOut) {
        try await runner.run(CoachingProcessInvocation(
            executableURL: URL(fileURLWithPath: "/bin/sh"),
            arguments: ["-c", "trap '' TERM; while :; do :; done"],
            standardInput: Data(),
            timeout: .milliseconds(20),
            maximumOutputBytes: 1_000
        ))
    }
    #expect(started.duration(to: clock.now) < .seconds(1))
}

@Test func foundationProcessRunnerTimeoutTerminatesDescendants() async throws {
    let runner = FoundationCoachingProcessRunner()
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let marker = root.appendingPathComponent("descendant-survived")
    await #expect(throws: CoachingProcessError.timedOut) {
        try await runner.run(CoachingProcessInvocation(
            executableURL: URL(fileURLWithPath: "/bin/sh"),
            arguments: ["-c", "(trap \"\" TERM; sleep 0.6; touch \"$1\") & wait", "sh", marker.path],
            standardInput: Data(),
            timeout: .milliseconds(20),
            maximumOutputBytes: 1_000
        ))
    }
    try await Task.sleep(for: .milliseconds(800))
    #expect(!FileManager.default.fileExists(atPath: marker.path))
}

@Test func foundationProcessRunnerBoundsCapturedOutput() async {
    let runner = FoundationCoachingProcessRunner()
    let clock = ContinuousClock()
    let started = clock.now
    await #expect(throws: CoachingProcessError.outputTooLarge) {
        try await runner.run(CoachingProcessInvocation(
            executableURL: URL(fileURLWithPath: "/bin/sh"),
            arguments: ["-c", "printf 12345678901234567890; sleep 2"],
            standardInput: Data(),
            timeout: .seconds(2),
            maximumOutputBytes: 10
        ))
    }
    #expect(started.duration(to: clock.now) < .seconds(1))
}

@Test func responseParserRejectsMalformedOutput() {
    #expect(throws: ClaudeCodeResponseError.malformedOutput) {
        try ClaudeCodeResponseParser.live(data: Data("not json".utf8), moments: [])
    }
}

@Test func postResponseParserRejectsUngroundedFindings() throws {
    let json = """
    {
      "structured_output": {
        "summary": [{"kind":"fact","text":"Unsupported","evidenceTokens":[]}],
        "decisions": [], "actionItems": [], "unresolvedQuestions": [], "risks": [], "feedback": []
      }
    }
    """
    let response = try ClaudeCodeResponseParser.postCall(data: Data(json.utf8), moments: [])
    #expect(response.analysis.summary.isEmpty)
}

@Test func claudeProviderSurfacesNonzeroExit() async {
    let runner = FixedProcessRunner(result: CoachingProcessResult(
        standardOutput: Data(),
        standardError: Data("authentication required".utf8),
        exitCode: 1
    ))
    let provider = ClaudeCodeCoachingProvider(
        executableURL: URL(fileURLWithPath: "/fake/claude"),
        processRunner: runner
    )

    await #expect(throws: CoachingProcessError.failed(exitCode: 1, message: "authentication required")) {
        try await provider.live(LiveCoachingRequest(
            context: nil,
            moments: [],
            stateSummary: "",
            configuredModel: nil
        ))
    }
}

// TS-7: Paused coaching queues finalized moments and catches up after resume.
@MainActor
@Test func coordinatorPausesAndCatchesUpWithoutSendingDrafts() async throws {
    let provider = RecordingCoachingProvider()
    let coordinator = CoachingCoordinator(provider: provider, minimumLiveInterval: .zero)
    let session = TranscriptSession(status: .recording)
    coordinator.enable(session: session, configuredModel: "sonnet")
    coordinator.pause()

    coordinator.ingest([
        TranscriptSegment(source: .me, startOffset: 0, endOffset: 1, text: "Draft", isFinal: false),
        TranscriptSegment(source: .others, startOffset: 1, endOffset: 2, text: "Final", isFinal: true),
    ], speakerNames: [:])
    try await Task.sleep(for: .milliseconds(20))
    #expect(await provider.liveRequestCount == 0)

    coordinator.resume()
    try await waitUntil { await provider.liveRequestCount == 1 }
    let requests = await provider.liveRequests
    #expect(requests[0].moments.map(\.text) == ["Final"])
}

@MainActor
@Test func changingConfiguredModelStartsAFreshCoachingRecord() {
    let provider = RecordingCoachingProvider()
    let coordinator = CoachingCoordinator(provider: provider, minimumLiveInterval: .zero)
    let evidence = CoachingEvidence(
        startOffset: 0,
        endOffset: 1,
        source: .others,
        speakerName: "Them",
        quote: "Old result"
    )
    let saved = CoachingRecord(
        consentedAt: Date(timeIntervalSince1970: 1),
        provider: CoachingProviderIdentity(
            name: "Claude Code",
            configuredModel: "old-model",
            actualModel: "old-actual-model"
        ),
        liveSuggestions: [
            LiveCoachingSuggestion(category: .followUp, message: "Old suggestion", evidence: [evidence]),
        ],
        postCallAnalysis: PostCallAnalysis(
            summary: [CoachingFinding(kind: .fact, text: "Old analysis", evidence: [evidence])]
        )
    )

    coordinator.enable(
        session: TranscriptSession(status: .recording, coaching: saved),
        configuredModel: "new-model"
    )

    #expect(coordinator.record?.provider.configuredModel == "new-model")
    #expect(coordinator.record?.provider.actualModel == nil)
    #expect(coordinator.record?.liveSuggestions.isEmpty == true)
    #expect(coordinator.record?.postCallAnalysis == nil)
}

// TS-7b: Pausing an in-flight request does not lose the transcript chunk.
@MainActor
@Test func coordinatorRetriesAnInFlightChunkAfterPauseAndResume() async throws {
    let provider = CancellableRecordingProvider()
    let coordinator = CoachingCoordinator(provider: provider, minimumLiveInterval: .zero)
    coordinator.enable(session: TranscriptSession(status: .recording), configuredModel: nil)
    coordinator.ingest([
        TranscriptSegment(source: .others, startOffset: 1, endOffset: 2, text: "Do not lose me", isFinal: true),
    ], speakerNames: [:])
    try await waitUntil { await provider.requestCount == 1 }

    coordinator.pause()
    try await Task.sleep(for: .milliseconds(20))
    coordinator.resume()
    try await waitUntil { await provider.requestCount == 2 }
}

@MainActor
@Test func coordinatorPausesAfterProviderFailureInsteadOfRetryingForever() async throws {
    let provider = FailingCoachingProvider()
    let coordinator = CoachingCoordinator(provider: provider, minimumLiveInterval: .zero)
    coordinator.enable(session: TranscriptSession(status: .recording), configuredModel: nil)
    coordinator.ingest([
        TranscriptSegment(source: .others, startOffset: 1, endOffset: 2, text: "Retry me", isFinal: true),
    ], speakerNames: [:])
    try await waitUntil { await provider.requestCount == 1 }
    try await Task.sleep(for: .milliseconds(50))
    #expect(await provider.requestCount == 1)
    #expect(coordinator.mode == .paused)

    coordinator.resume()
    try await waitUntil { await provider.requestCount == 2 }
}

@MainActor
@Test func finalizationIgnoresNonCancellationErrorFromCancelledLiveRequest() async throws {
    let provider = CancellationTranslatingCoachingProvider()
    let coordinator = CoachingCoordinator(provider: provider, minimumLiveInterval: .zero)
    coordinator.enable(session: TranscriptSession(status: .recording), configuredModel: nil)
    coordinator.ingest([
        TranscriptSegment(source: .others, startOffset: 1, endOffset: 2, text: "Finalize me", isFinal: true),
    ], speakerNames: [:])
    try await waitUntil { await provider.liveRequestCount == 1 }

    coordinator.prepareForFinalization()
    try await waitUntil { await provider.cancelledLiveRequestCount == 1 }

    #expect(coordinator.mode == .active)
    var session = TranscriptSession(status: .ready)
    session.segments = [
        TranscriptSegment(source: .others, startOffset: 1, endOffset: 2, text: "Finalize me", isFinal: true),
    ]
    coordinator.generatePostCall(for: session)
    try await waitUntil { await provider.postRequestCount == 1 }
}

@MainActor
@Test func staleLiveTasksCannotPublishAfterClear() async throws {
    let provider = SuspendedCoachingProvider()
    let coordinator = CoachingCoordinator(provider: provider, minimumLiveInterval: .zero)
    coordinator.enable(session: TranscriptSession(status: .recording), configuredModel: nil)
    coordinator.ingest([
        TranscriptSegment(source: .others, startOffset: 1, endOffset: 2, text: "First", isFinal: true),
    ], speakerNames: [:])
    try await waitUntil { await provider.requestCount == 1 }
    coordinator.pause()
    coordinator.resume()
    coordinator.ingest([
        TranscriptSegment(source: .others, startOffset: 3, endOffset: 4, text: "Second", isFinal: true),
    ], speakerNames: [:])
    try await Task.sleep(for: .milliseconds(30))
    #expect(await provider.requestCount == 1)
    await provider.completeNext()
    try await waitUntil { await provider.requestCount == 2 }

    coordinator.clear()
    await provider.completeAll()
    try await Task.sleep(for: .milliseconds(30))
    #expect(coordinator.mode == .disabled)
    #expect(coordinator.record == nil)
    #expect(await provider.requestCount == 2)
}

@MainActor
@Test func liveRequestIntervalAppliesAcrossSeparateDrains() async throws {
    let provider = TimedCoachingProvider()
    let coordinator = CoachingCoordinator(provider: provider, minimumLiveInterval: .milliseconds(100))
    coordinator.enable(session: TranscriptSession(status: .recording), configuredModel: nil)
    coordinator.ingest([
        TranscriptSegment(source: .others, startOffset: 1, endOffset: 2, text: "First", isFinal: true),
    ], speakerNames: [:])
    try await waitUntil { await provider.requestCount == 1 }
    try await Task.sleep(for: .milliseconds(10))
    coordinator.ingest([
        TranscriptSegment(source: .others, startOffset: 3, endOffset: 4, text: "Second", isFinal: true),
    ], speakerNames: [:])
    try await waitUntil { await provider.requestCount == 2 }
    let requestTimes = await provider.requestTimes
    #expect(requestTimes[0].duration(to: requestTimes[1]) >= .milliseconds(80))
}

@MainActor
@Test func outOfOrderFinalizationDoesNotRetransmitAcknowledgedMoments() async throws {
    let provider = RecordingCoachingProvider()
    let coordinator = CoachingCoordinator(provider: provider, minimumLiveInterval: .zero)
    coordinator.enable(session: TranscriptSession(status: .recording), configuredModel: nil)
    let later = TranscriptSegment(
        source: .others,
        startOffset: 2,
        endOffset: 3,
        text: "Later",
        isFinal: true
    )
    coordinator.ingest([later], speakerNames: [:])
    try await waitUntil { await provider.liveRequestCount == 1 }
    coordinator.ingest([
        TranscriptSegment(source: .me, startOffset: 0, endOffset: 1, text: "Earlier", isFinal: true),
        later,
    ], speakerNames: [:])
    try await waitUntil { await provider.liveRequestCount == 2 }

    let transmitted = await provider.liveRequests.flatMap(\.moments).map(\.text)
    #expect(transmitted == ["Later", "Earlier"])
}

@MainActor
@Test func pausedOutOfOrderMomentsReceiveUniqueRequestTokens() async throws {
    let provider = RecordingCoachingProvider()
    let coordinator = CoachingCoordinator(provider: provider, minimumLiveInterval: .zero)
    coordinator.enable(session: TranscriptSession(status: .recording), configuredModel: nil)
    coordinator.pause()
    let later = TranscriptSegment(
        source: .others,
        startOffset: 2,
        endOffset: 3,
        text: "Later",
        isFinal: true
    )
    coordinator.ingest([later], speakerNames: [:])
    coordinator.ingest([
        TranscriptSegment(source: .me, startOffset: 0, endOffset: 1, text: "Earlier", isFinal: true),
        later,
    ], speakerNames: [:])

    coordinator.resume()
    try await waitUntil { await provider.liveRequestCount == 1 }

    let request = try #require(await provider.liveRequests.first)
    #expect(request.moments.map(\.text) == ["Later", "Earlier"])
    #expect(request.moments.map(\.token) == ["T0001", "T0002"])
}

@MainActor
@Test func liveCoachingAggregatesActualModelProvenance() async throws {
    let provider = AlternatingModelCoachingProvider()
    let coordinator = CoachingCoordinator(provider: provider, minimumLiveInterval: .zero)
    coordinator.enable(session: TranscriptSession(status: .recording), configuredModel: "alias")
    coordinator.ingest([
        TranscriptSegment(source: .others, startOffset: 0, endOffset: 1, text: "First", isFinal: true),
    ], speakerNames: [:])
    try await waitUntil { await provider.liveRequestCount == 1 }
    coordinator.ingest([
        TranscriptSegment(source: .others, startOffset: 1, endOffset: 2, text: "Second", isFinal: true),
    ], speakerNames: [:])
    try await waitUntil { await provider.liveRequestCount == 2 }
    try await waitUntil {
        await MainActor.run { coordinator.record?.provider.actualModel == "model-a, model-b" }
    }

    #expect(coordinator.record?.provider.actualModel == "model-a, model-b")
}

@MainActor
@Test func oversizedTranscriptMomentsAreSplitBeforeTransmission() async throws {
    let provider = RecordingCoachingProvider()
    let coordinator = CoachingCoordinator(provider: provider, minimumLiveInterval: .zero)
    coordinator.enable(session: TranscriptSession(status: .recording), configuredModel: nil)
    let text = String(repeating: "a", count: CoachingCoordinator.maximumTranscriptChunkUnicodeScalars * 2)
    coordinator.ingest([
        TranscriptSegment(source: .others, startOffset: 1, endOffset: 2, text: text, isFinal: true),
    ], speakerNames: [:])
    try await waitUntil { await provider.liveRequestCount == 2 }
    let moments = await provider.liveRequests.flatMap(\.moments)
    #expect(moments.allSatisfy {
        $0.text.unicodeScalars.count <= CoachingCoordinator.maximumTranscriptChunkUnicodeScalars
    })
    #expect(moments.map(\.text).joined() == text)
}

// TS-9: Active coaching analyzes the authoritative final transcript after the call.
@MainActor
@Test func coordinatorGeneratesPostCallAnalysisWithoutBlockingTranscriptState() async throws {
    let provider = RecordingCoachingProvider()
    let coordinator = CoachingCoordinator(provider: provider, minimumLiveInterval: .zero)
    let savedCoaching = CoachingRecord(
        consentedAt: Date(),
        provider: CoachingProviderIdentity(
            name: "Claude Code",
            configuredModel: "sonnet",
            actualModel: "prior-model"
        )
    )
    var session = TranscriptSession(status: .recording, coaching: savedCoaching)
    coordinator.enable(session: session, configuredModel: "sonnet")
    session.status = .ready
    session.segments = [
        TranscriptSegment(source: .me, startOffset: 0, endOffset: 1, text: "We decided to ship.", isFinal: true),
    ]

    coordinator.generatePostCall(for: session)
    try await waitUntil { await provider.postRequestCount == 1 }
    try await waitUntil { await MainActor.run { coordinator.record?.postCallAnalysis != nil } }
    #expect(coordinator.record?.provider.actualModel == "prior-model, test-model")
}

@MainActor
@Test func longPostCallAnalysisRunsAFinalSynthesisPass() async throws {
    let provider = SynthesizingCoachingProvider()
    let coordinator = CoachingCoordinator(provider: provider, minimumLiveInterval: .zero)
    let longText = String(
        repeating: "a",
        count: CoachingCoordinator.maximumTranscriptChunkUnicodeScalars + 1
    )
    let session = TranscriptSession(
        status: .ready,
        segments: [
            TranscriptSegment(source: .others, startOffset: 0, endOffset: 2, text: longText, isFinal: true),
        ]
    )
    coordinator.enable(session: session, configuredModel: nil)
    coordinator.generatePostCall(for: session)

    try await waitUntil { await provider.synthesisRequestCount == 1 }
    try await waitUntil {
        await MainActor.run { coordinator.record?.postCallAnalysis?.summary.first?.text == "Synthesized" }
    }
    #expect(await provider.postRequestCount == 2)
}

@MainActor
@Test func pausingPostCallAnalysisStopsAdditionalTranscriptRequests() async throws {
    let provider = SuspendedPostCoachingProvider()
    let coordinator = CoachingCoordinator(provider: provider, minimumLiveInterval: .zero)
    let longText = String(
        repeating: "a",
        count: CoachingCoordinator.maximumTranscriptChunkUnicodeScalars + 1
    )
    let session = TranscriptSession(
        status: .ready,
        segments: [
            TranscriptSegment(source: .others, startOffset: 0, endOffset: 2, text: longText, isFinal: true),
        ]
    )
    coordinator.enable(session: session, configuredModel: nil)
    coordinator.generatePostCall(for: session)
    try await waitUntil { await provider.postRequestCount == 1 }

    coordinator.pause()
    await provider.completeNext()
    try await Task.sleep(for: .milliseconds(40))

    #expect(coordinator.mode == .paused)
    #expect(await provider.postRequestCount == 1)
    #expect(coordinator.record?.postCallAnalysis == nil)
}

private actor RecordingCoachingProvider: CoachingProviding {
    private(set) var liveRequests: [LiveCoachingRequest] = []
    private(set) var postRequests: [PostCallCoachingRequest] = []
    var liveRequestCount: Int { liveRequests.count }
    var postRequestCount: Int { postRequests.count }

    func live(_ request: LiveCoachingRequest) async throws -> LiveCoachingResponse {
        liveRequests.append(request)
        return LiveCoachingResponse(suggestions: [], stateSummary: "state", actualModel: "test-model")
    }

    func postCall(_ request: PostCallCoachingRequest) async throws -> PostCallCoachingResponse {
        postRequests.append(request)
        return PostCallCoachingResponse(
            analysis: PostCallAnalysis(summary: [
                CoachingFinding(kind: .fact, text: "A ship decision was made.", evidence: [request.moments[0].evidence]),
            ]),
            actualModel: "test-model"
        )
    }
}

private actor AlternatingModelCoachingProvider: CoachingProviding {
    private(set) var liveRequestCount = 0

    func live(_ request: LiveCoachingRequest) async throws -> LiveCoachingResponse {
        liveRequestCount += 1
        return LiveCoachingResponse(
            suggestions: [],
            stateSummary: "",
            actualModel: liveRequestCount == 1 ? "model-b" : "model-a"
        )
    }

    func postCall(_ request: PostCallCoachingRequest) async throws -> PostCallCoachingResponse {
        PostCallCoachingResponse(analysis: PostCallAnalysis(), actualModel: "model-a")
    }
}

private actor RecordingProcessRunner: CoachingProcessRunning {
    let output: Data
    private(set) var invocations: [CoachingProcessInvocation] = []

    init(output: Data) {
        self.output = output
    }

    func run(_ invocation: CoachingProcessInvocation) async throws -> CoachingProcessResult {
        invocations.append(invocation)
        return CoachingProcessResult(standardOutput: output, standardError: Data(), exitCode: 0)
    }
}

private actor FixedProcessRunner: CoachingProcessRunning {
    let result: CoachingProcessResult

    init(result: CoachingProcessResult) {
        self.result = result
    }

    func run(_ invocation: CoachingProcessInvocation) async throws -> CoachingProcessResult {
        result
    }
}

private actor CancellableRecordingProvider: CoachingProviding {
    private(set) var requestCount = 0

    func live(_ request: LiveCoachingRequest) async throws -> LiveCoachingResponse {
        requestCount += 1
        if requestCount == 1 { try await Task.sleep(for: .seconds(10)) }
        return LiveCoachingResponse(suggestions: [], stateSummary: "", actualModel: "test")
    }

    func postCall(_ request: PostCallCoachingRequest) async throws -> PostCallCoachingResponse {
        PostCallCoachingResponse(analysis: PostCallAnalysis(), actualModel: "test")
    }
}

private actor FailingCoachingProvider: CoachingProviding {
    private(set) var requestCount = 0

    func live(_ request: LiveCoachingRequest) async throws -> LiveCoachingResponse {
        requestCount += 1
        throw CoachingProcessError.failed(exitCode: 1, message: "Sign in required")
    }

    func postCall(_ request: PostCallCoachingRequest) async throws -> PostCallCoachingResponse {
        throw CoachingProcessError.failed(exitCode: 1, message: "Sign in required")
    }
}

private actor CancellationTranslatingCoachingProvider: CoachingProviding {
    private(set) var liveRequestCount = 0
    private(set) var cancelledLiveRequestCount = 0
    private(set) var postRequestCount = 0

    func live(_ request: LiveCoachingRequest) async throws -> LiveCoachingResponse {
        liveRequestCount += 1
        do {
            try await Task.sleep(for: .seconds(10))
        } catch {
            cancelledLiveRequestCount += 1
            throw CoachingProcessError.failed(exitCode: 143, message: "Terminated")
        }
        return LiveCoachingResponse(suggestions: [], stateSummary: "", actualModel: "test")
    }

    func postCall(_ request: PostCallCoachingRequest) async throws -> PostCallCoachingResponse {
        postRequestCount += 1
        return PostCallCoachingResponse(analysis: PostCallAnalysis(), actualModel: "test")
    }
}

private actor SuspendedCoachingProvider: CoachingProviding {
    private(set) var requestCount = 0
    private var continuations: [CheckedContinuation<LiveCoachingResponse, Never>] = []

    func live(_ request: LiveCoachingRequest) async throws -> LiveCoachingResponse {
        requestCount += 1
        return await withCheckedContinuation { continuation in
            continuations.append(continuation)
        }
    }

    func postCall(_ request: PostCallCoachingRequest) async throws -> PostCallCoachingResponse {
        PostCallCoachingResponse(analysis: PostCallAnalysis(), actualModel: "test")
    }

    func completeAll() {
        let pending = continuations
        continuations.removeAll()
        for continuation in pending {
            continuation.resume(returning: LiveCoachingResponse(
                suggestions: [],
                stateSummary: "",
                actualModel: "test"
            ))
        }
    }

    func completeNext() {
        guard !continuations.isEmpty else { return }
        let continuation = continuations.removeFirst()
        continuation.resume(returning: LiveCoachingResponse(
            suggestions: [],
            stateSummary: "",
            actualModel: "test"
        ))
    }
}

private actor TimedCoachingProvider: CoachingProviding {
    private(set) var requestTimes: [ContinuousClock.Instant] = []
    var requestCount: Int { requestTimes.count }

    func live(_ request: LiveCoachingRequest) async throws -> LiveCoachingResponse {
        requestTimes.append(ContinuousClock().now)
        return LiveCoachingResponse(suggestions: [], stateSummary: "", actualModel: "test")
    }

    func postCall(_ request: PostCallCoachingRequest) async throws -> PostCallCoachingResponse {
        PostCallCoachingResponse(analysis: PostCallAnalysis(), actualModel: "test")
    }
}

private actor SynthesizingCoachingProvider: CoachingProviding {
    private(set) var postRequestCount = 0
    private(set) var synthesisRequestCount = 0

    func live(_ request: LiveCoachingRequest) async throws -> LiveCoachingResponse {
        LiveCoachingResponse(suggestions: [], stateSummary: "", actualModel: "test")
    }

    func postCall(_ request: PostCallCoachingRequest) async throws -> PostCallCoachingResponse {
        postRequestCount += 1
        return PostCallCoachingResponse(
            analysis: PostCallAnalysis(summary: [
                CoachingFinding(kind: .fact, text: "Chunk", evidence: [request.moments[0].evidence]),
            ]),
            actualModel: "chunk-model"
        )
    }

    func synthesizePostCall(_ request: PostCallSynthesisRequest) async throws -> PostCallCoachingResponse {
        synthesisRequestCount += 1
        return PostCallCoachingResponse(
            analysis: PostCallAnalysis(summary: [
                CoachingFinding(
                    kind: .fact,
                    text: "Synthesized",
                    evidence: [request.evidenceMoments[0].evidence]
                ),
            ]),
            actualModel: "synthesis-model"
        )
    }
}

private actor SuspendedPostCoachingProvider: CoachingProviding {
    private(set) var postRequestCount = 0
    private var continuations: [CheckedContinuation<PostCallCoachingResponse, Never>] = []

    func live(_ request: LiveCoachingRequest) async throws -> LiveCoachingResponse {
        LiveCoachingResponse(suggestions: [], stateSummary: "", actualModel: "test")
    }

    func postCall(_ request: PostCallCoachingRequest) async throws -> PostCallCoachingResponse {
        postRequestCount += 1
        return await withCheckedContinuation { continuation in
            continuations.append(continuation)
        }
    }

    func completeNext() {
        guard !continuations.isEmpty else { return }
        continuations.removeFirst().resume(returning: PostCallCoachingResponse(
            analysis: PostCallAnalysis(),
            actualModel: "test"
        ))
    }
}

private func waitUntil(
    timeout: Duration = .seconds(1),
    condition: @escaping @Sendable () async -> Bool
) async throws {
    let clock = ContinuousClock()
    let deadline = clock.now.advanced(by: timeout)
    while clock.now < deadline {
        if await condition() { return }
        try await Task.sleep(for: .milliseconds(10))
    }
    Issue.record("Condition was not satisfied before timeout")
}

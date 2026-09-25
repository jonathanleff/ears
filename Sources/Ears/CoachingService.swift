import EarsCore
import Darwin
import Foundation

struct CoachingTranscriptMoment: Codable, Hashable, Sendable {
    static let maximumSpeakerNameUnicodeScalars = 128

    let token: String
    let evidence: CoachingEvidence
    let splitPart: Int?

    init(token: String, evidence: CoachingEvidence, splitPart: Int? = nil) {
        self.token = token
        self.evidence = evidence
        self.splitPart = splitPart
    }

    var text: String { evidence.quote }

    static func make(
        from segments: [TranscriptSegment],
        speakerNames: [String: String]
    ) -> [CoachingTranscriptMoment] {
        // A microphone shared by several people leaves its unassigned lines
        // anonymous rather than attributing them to the user.
        let microphoneLabel = TranscriptFormatter.microphoneFallbackLabel(for: segments, diarizedSources: [.me, .others])
        return segments
            .filter(\.isFinal)
            .sorted { lhs, rhs in
                lhs.startOffset == rhs.startOffset ? lhs.source.rawValue < rhs.source.rawValue : lhs.startOffset < rhs.startOffset
            }
            .enumerated()
            .map { index, segment in
                // Automatic sessions also diarize the microphone, so an assigned
                // speaker wins over the track's fixed label on either source.
                let speakerName: String
                if let speakerID = segment.speakerAssignment?.speakerID {
                    speakerName = speakerNames[speakerID] ?? TranscriptFormatter.defaultSpeakerName(for: speakerID)
                } else if segment.source == .me {
                    speakerName = microphoneLabel
                } else {
                    speakerName = "Others"
                }
                return CoachingTranscriptMoment(
                    token: String(format: "T%04d", index + 1),
                    evidence: CoachingEvidence(
                        startOffset: segment.startOffset,
                        endOffset: segment.endOffset,
                        source: segment.source,
                        speakerName: boundedSpeakerName(speakerName),
                        quote: segment.text
                    )
                )
            }
    }

    private static func boundedSpeakerName(_ value: String) -> String {
        guard value.unicodeScalars.count > maximumSpeakerNameUnicodeScalars else { return value }
        return String(String.UnicodeScalarView(value.unicodeScalars.prefix(maximumSpeakerNameUnicodeScalars)))
    }

    var fingerprint: String {
        "\(evidence.source.rawValue)|\(evidence.startOffset)|\(evidence.endOffset)|\(splitPart ?? 0)|\(evidence.quote)"
    }
}

struct LiveCoachingRequest: Sendable {
    let context: CallContext?
    let moments: [CoachingTranscriptMoment]
    let stateSummary: String
    let configuredModel: String?
}

struct LiveCoachingResponse: Sendable {
    let suggestions: [LiveCoachingSuggestion]
    let stateSummary: String
    let actualModel: String?
}

struct PostCallCoachingRequest: Sendable {
    let context: CallContext?
    let moments: [CoachingTranscriptMoment]
    let configuredModel: String?
}

struct PostCallCoachingResponse: Sendable {
    let analysis: PostCallAnalysis
    let actualModel: String?
}

struct PostCallSynthesisRequest: Sendable {
    let context: CallContext?
    let draftAnalysis: PostCallAnalysis
    let evidenceMoments: [CoachingTranscriptMoment]
    let configuredModel: String?
}

protocol CoachingProviding: Sendable {
    func live(_ request: LiveCoachingRequest) async throws -> LiveCoachingResponse
    func postCall(_ request: PostCallCoachingRequest) async throws -> PostCallCoachingResponse
    func synthesizePostCall(_ request: PostCallSynthesisRequest) async throws -> PostCallCoachingResponse
}

extension CoachingProviding {
    func synthesizePostCall(_ request: PostCallSynthesisRequest) async throws -> PostCallCoachingResponse {
        try await postCall(PostCallCoachingRequest(
            context: request.context,
            moments: request.evidenceMoments,
            configuredModel: request.configuredModel
        ))
    }
}

struct CoachingProcessInvocation: Sendable {
    let executableURL: URL
    let arguments: [String]
    let standardInput: Data
    let timeout: Duration
    let maximumOutputBytes: Int
}

struct CoachingProcessResult: Sendable {
    let standardOutput: Data
    let standardError: Data
    let exitCode: Int32
}

protocol CoachingProcessRunning: Sendable {
    func run(_ invocation: CoachingProcessInvocation) async throws -> CoachingProcessResult
}

enum CoachingProcessError: LocalizedError, Equatable {
    case executableUnavailable(String)
    case timedOut
    case outputTooLarge
    case inputClosed
    case failed(exitCode: Int32, message: String)

    var errorDescription: String? {
        switch self {
        case let .executableUnavailable(path):
            "Claude Code was not found at \(path). Choose its executable in Settings."
        case .timedOut:
            "Claude Code took too long to respond. Try again or choose a faster model."
        case .inputClosed:
            "Claude Code closed its input before receiving the request. Check the selected executable and CLI installation, then retry coaching."
        case .outputTooLarge:
            "Claude Code returned more data than Ears can safely process."
        case let .failed(_, message):
            message.isEmpty ? "Claude Code exited without producing coaching output." : "Claude Code failed: \(message)"
        }
    }
}

actor FoundationCoachingProcessRunner: CoachingProcessRunning {
    private enum ProcessEvent: Sendable {
        case exited(Int32)
        case standardInputWritten
        case standardOutput(Data)
        case standardError(Data)
    }

    private final class ProcessBox: @unchecked Sendable {
        private let lock = NSLock()
        private var processGroupID: pid_t = 0
        private var parentPID: pid_t = 0
        private var parentHandles: [FileHandle] = []

        func install(pid: pid_t, parentHandles: [FileHandle]) {
            lock.lock()
            processGroupID = pid
            parentPID = pid
            self.parentHandles = parentHandles
            lock.unlock()
        }

        func waitUntilExit() -> Int32 {
            lock.lock()
            let pid = parentPID
            lock.unlock()
            guard pid > 0 else { return 1 }
            var status: Int32 = 0
            while Darwin.waitpid(pid, &status, 0) == -1, errno == EINTR {}
            lock.lock()
            parentPID = 0
            lock.unlock()
            let signal = status & 0x7f
            return signal == 0 ? (status >> 8) & 0xff : 128 + signal
        }

        func stop() {
            lock.lock()
            let groupID = processGroupID
            processGroupID = 0
            let handles = parentHandles
            parentHandles = []
            lock.unlock()
            guard groupID > 0 else { return }
            // Stop the group once, while we still own its identity. A delayed
            // kill could target a reused process group after this run finishes.
            Darwin.kill(-groupID, SIGKILL)
            for handle in handles { try? handle.close() }
        }
    }

    func run(_ invocation: CoachingProcessInvocation) async throws -> CoachingProcessResult {
        try Task.checkCancellation()
        guard FileManager.default.isExecutableFile(atPath: invocation.executableURL.path) else {
            throw CoachingProcessError.executableUnavailable(invocation.executableURL.path)
        }

        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("Ears-Coaching-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)

        let box = ProcessBox()
        let inputPipe = Pipe()
        let outputPipe = Pipe()
        let errorPipe = Pipe()
        defer {
            try? inputPipe.fileHandleForReading.close()
            try? inputPipe.fileHandleForWriting.close()
            try? outputPipe.fileHandleForReading.close()
            try? outputPipe.fileHandleForWriting.close()
            try? errorPipe.fileHandleForReading.close()
            try? errorPipe.fileHandleForWriting.close()
        }
        guard fcntl(inputPipe.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1) != -1 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        do {
            let pid = try Self.spawn(
                executableURL: invocation.executableURL,
                arguments: invocation.arguments,
                currentDirectoryURL: directory,
                standardInput: inputPipe.fileHandleForReading.fileDescriptor,
                standardOutput: outputPipe.fileHandleForWriting.fileDescriptor,
                standardError: errorPipe.fileHandleForWriting.fileDescriptor
            )
            box.install(pid: pid, parentHandles: [
                inputPipe.fileHandleForWriting,
                outputPipe.fileHandleForReading,
                errorPipe.fileHandleForReading,
            ])
        } catch {
            throw CoachingProcessError.executableUnavailable(invocation.executableURL.path)
        }
        try? inputPipe.fileHandleForReading.close()
        try? outputPipe.fileHandleForWriting.close()
        try? errorPipe.fileHandleForWriting.close()

        let result: CoachingProcessResult = try await withTaskCancellationHandler {
            try await withThrowingTaskGroup(of: ProcessEvent.self) { group in
                group.addTask {
                    .exited(box.waitUntilExit())
                }
                group.addTask {
                    try await Task.sleep(for: invocation.timeout)
                    throw CoachingProcessError.timedOut
                }
                group.addTask {
                    defer { try? inputPipe.fileHandleForWriting.close() }
                    do {
                        try inputPipe.fileHandleForWriting.write(contentsOf: invocation.standardInput)
                    } catch {
                        if Task.isCancelled { throw CancellationError() }
                        throw CoachingProcessError.inputClosed
                    }
                    return .standardInputWritten
                }
                group.addTask {
                    .standardOutput(try Self.readBounded(
                        outputPipe.fileHandleForReading,
                        maximumBytes: invocation.maximumOutputBytes
                    ))
                }
                group.addTask {
                    .standardError(try Self.readBounded(
                        errorPipe.fileHandleForReading,
                        maximumBytes: invocation.maximumOutputBytes
                    ))
                }
                defer {
                    group.cancelAll()
                    box.stop()
                }
                var exitCode: Int32?
                var standardInputWritten = false
                var standardOutput: Data?
                var standardError: Data?
                while let event = try await group.next() {
                    switch event {
                    case let .exited(code): exitCode = code
                    case .standardInputWritten: standardInputWritten = true
                    case let .standardOutput(data): standardOutput = data
                    case let .standardError(data): standardError = data
                    }
                    if standardInputWritten, let exitCode, let standardOutput, let standardError {
                        return CoachingProcessResult(
                            standardOutput: standardOutput,
                            standardError: standardError,
                            exitCode: exitCode
                        )
                    }
                }
                throw CoachingProcessError.timedOut
            }
        } onCancel: {
            box.stop()
        }
        return result
    }

    private nonisolated static func spawn(
        executableURL: URL,
        arguments: [String],
        currentDirectoryURL: URL,
        standardInput: Int32,
        standardOutput: Int32,
        standardError: Int32
    ) throws -> pid_t {
        var fileActions: posix_spawn_file_actions_t?
        try check(posix_spawn_file_actions_init(&fileActions))
        defer { posix_spawn_file_actions_destroy(&fileActions) }
        try check(posix_spawn_file_actions_adddup2(&fileActions, standardInput, STDIN_FILENO))
        try check(posix_spawn_file_actions_adddup2(&fileActions, standardOutput, STDOUT_FILENO))
        try check(posix_spawn_file_actions_adddup2(&fileActions, standardError, STDERR_FILENO))
        try check(currentDirectoryURL.path.withCString {
            posix_spawn_file_actions_addchdir_np(&fileActions, $0)
        })

        var attributes: posix_spawnattr_t?
        try check(posix_spawnattr_init(&attributes))
        defer { posix_spawnattr_destroy(&attributes) }
        let flags = Int16(POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_CLOEXEC_DEFAULT)
        try check(posix_spawnattr_setflags(&attributes, flags))
        try check(posix_spawnattr_setpgroup(&attributes, 0))

        let values = [executableURL.path] + arguments
        let strings = values.map { strdup($0) }
        defer { strings.forEach { free($0) } }
        var argv: [UnsafeMutablePointer<CChar>?] = strings
        argv.append(nil)
        var pid: pid_t = 0
        let result = executableURL.path.withCString { executablePath in
            argv.withUnsafeMutableBufferPointer { arguments in
                posix_spawn(
                    &pid,
                    executablePath,
                    &fileActions,
                    &attributes,
                    arguments.baseAddress,
                    environ
                )
            }
        }
        try check(result)
        return pid
    }

    private nonisolated static func check(_ result: Int32) throws {
        guard result == 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(result))
        }
    }

    private nonisolated static func readBounded(
        _ handle: FileHandle,
        maximumBytes: Int
    ) throws -> Data {
        var result = Data()
        while true {
            let remaining = maximumBytes - result.count
            let data = try handle.read(upToCount: min(8_192, max(1, remaining + 1))) ?? Data()
            guard !data.isEmpty else { return result }
            result.append(data)
            guard result.count <= maximumBytes else { throw CoachingProcessError.outputTooLarge }
        }
    }
}

struct ClaudeCodeCoachingProvider: CoachingProviding {
    private struct PromptMoment: Encodable {
        let token: String
        let startSeconds: TimeInterval
        let endSeconds: TimeInterval
        let speaker: String
        let source: String
        let text: String
    }

    private struct LivePrompt: Encodable {
        let task: String
        let rules: [String]
        let context: CallContext?
        let stateSummary: String
        let transcript: [PromptMoment]
    }

    private struct PostPrompt: Encodable {
        let task: String
        let rules: [String]
        let context: CallContext?
        let transcript: [PromptMoment]
    }

    private struct SynthesisPrompt: Encodable {
        let task: String
        let rules: [String]
        let context: CallContext?
        let draftAnalysis: PromptAnalysis
        let citedTranscriptMoments: [PromptMoment]
    }

    private struct PromptFinding: Encodable {
        let kind: CoachingFindingKind
        let text: String
        let evidenceTokens: [String]
    }

    private struct PromptAnalysis: Encodable {
        let summary: [PromptFinding]
        let decisions: [PromptFinding]
        let actionItems: [PromptFinding]
        let unresolvedQuestions: [PromptFinding]
        let risks: [PromptFinding]
        let feedback: [PromptFinding]
    }

    let executableURL: URL
    let processRunner: any CoachingProcessRunning

    init(
        executableURL: URL,
        processRunner: any CoachingProcessRunning = FoundationCoachingProcessRunner()
    ) {
        self.executableURL = executableURL
        self.processRunner = processRunner
    }

    func live(_ request: LiveCoachingRequest) async throws -> LiveCoachingResponse {
        let prompt = LivePrompt(
            task: "Provide concise, non-disruptive live call coaching.",
            rules: [
                "Use only the supplied context and finalized transcript moments.",
                "Every suggestion must cite one or more supplied transcript tokens.",
                "Do not rewrite or modify the transcript.",
                "Return only useful, timely suggestions and an updated bounded state summary.",
            ],
            context: request.context,
            stateSummary: request.stateSummary,
            transcript: promptMoments(request.moments)
        )
        let result = try await execute(
            prompt: prompt,
            model: request.configuredModel,
            schema: Self.liveSchema,
            timeout: .seconds(45)
        )
        return try ClaudeCodeResponseParser.live(data: result, moments: request.moments)
    }

    func postCall(_ request: PostCallCoachingRequest) async throws -> PostCallCoachingResponse {
        let prompt = PostPrompt(
            task: "Analyze this completed call for the participant who used Ears.",
            rules: [
                "Use only the supplied context and finalized transcript moments.",
                "Classify each statement as fact, inference, or recommendation.",
                "Cite supplied transcript tokens for transcript-grounded statements.",
                "Separate summary, decisions, action items, unresolved questions, risks, and coaching feedback.",
            ],
            context: request.context,
            transcript: promptMoments(request.moments)
        )
        let result = try await execute(
            prompt: prompt,
            model: request.configuredModel,
            schema: Self.postSchema,
            timeout: .seconds(180)
        )
        return try ClaudeCodeResponseParser.postCall(data: result, moments: request.moments)
    }

    func synthesizePostCall(_ request: PostCallSynthesisRequest) async throws -> PostCallCoachingResponse {
        let prompt = SynthesisPrompt(
            task: "Synthesize the chunk-level call analyses into one concise, non-duplicative analysis.",
            rules: [
                "Use only the supplied draft analysis, context, and cited transcript moments.",
                "Preserve cross-chunk decisions, action items, unresolved questions, risks, and coaching themes.",
                "Classify each statement as fact, inference, or recommendation.",
                "Every statement must cite one or more supplied transcript tokens.",
            ],
            context: request.context,
            draftAnalysis: promptAnalysis(
                request.draftAnalysis,
                evidenceMoments: request.evidenceMoments
            ),
            citedTranscriptMoments: promptMoments(request.evidenceMoments)
        )
        let result = try await execute(
            prompt: prompt,
            model: request.configuredModel,
            schema: Self.synthesisSchema,
            timeout: .seconds(180)
        )
        return try ClaudeCodeResponseParser.postCall(data: result, moments: request.evidenceMoments)
    }

    private func execute<Prompt: Encodable>(
        prompt: Prompt,
        model: String?,
        schema: String,
        timeout: Duration
    ) async throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let input = try encoder.encode(prompt)
        let command = ClaudeCodeCommand(model: model, jsonSchema: schema)
        let result = try await processRunner.run(CoachingProcessInvocation(
            executableURL: executableURL,
            arguments: command.arguments,
            standardInput: input,
            timeout: timeout,
            maximumOutputBytes: 2_000_000
        ))
        guard result.exitCode == 0 else {
            let message = String(decoding: result.standardError.prefix(2_000), as: UTF8.self)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            throw CoachingProcessError.failed(exitCode: result.exitCode, message: message)
        }
        return result.standardOutput
    }

    private func promptMoments(_ moments: [CoachingTranscriptMoment]) -> [PromptMoment] {
        moments.map {
            PromptMoment(
                token: $0.token,
                startSeconds: $0.evidence.startOffset,
                endSeconds: $0.evidence.endOffset,
                speaker: $0.evidence.speakerName,
                source: $0.evidence.source.rawValue,
                text: $0.evidence.quote
            )
        }
    }

    private func promptAnalysis(
        _ analysis: PostCallAnalysis,
        evidenceMoments: [CoachingTranscriptMoment]
    ) -> PromptAnalysis {
        let tokenByEvidence = Dictionary(
            uniqueKeysWithValues: evidenceMoments.map { (evidenceKey($0.evidence), $0.token) }
        )
        func findings(_ values: [CoachingFinding]) -> [PromptFinding] {
            values.compactMap { finding in
                let tokens = finding.evidence.compactMap { tokenByEvidence[evidenceKey($0)] }
                guard !tokens.isEmpty else { return nil }
                return PromptFinding(kind: finding.kind, text: finding.text, evidenceTokens: tokens)
            }
        }
        return PromptAnalysis(
            summary: findings(analysis.summary),
            decisions: findings(analysis.decisions),
            actionItems: findings(analysis.actionItems),
            unresolvedQuestions: findings(analysis.unresolvedQuestions),
            risks: findings(analysis.risks),
            feedback: findings(analysis.feedback)
        )
    }

    private func evidenceKey(_ evidence: CoachingEvidence) -> String {
        "\(evidence.source.rawValue)|\(evidence.startOffset)|\(evidence.endOffset)|\(evidence.quote)"
    }

    private static let liveSchema = """
    {"type":"object","additionalProperties":false,"properties":{"stateSummary":{"type":"string","maxLength":8000},"suggestions":{"type":"array","maxItems":5,"items":{"type":"object","additionalProperties":false,"properties":{"category":{"type":"string","enum":["missedQuestion","unclearCommitment","followUp","pacing","goalAlignment"]},"message":{"type":"string","maxLength":500},"evidenceTokens":{"type":"array","minItems":1,"maxItems":3,"uniqueItems":true,"items":{"type":"string"}}},"required":["category","message","evidenceTokens"]}}},"required":["stateSummary","suggestions"]}
    """

    private static let postSchema = """
    {"type":"object","additionalProperties":false,"properties":{"summary":{"$ref":"#/$defs/findings"},"decisions":{"$ref":"#/$defs/findings"},"actionItems":{"$ref":"#/$defs/findings"},"unresolvedQuestions":{"$ref":"#/$defs/findings"},"risks":{"$ref":"#/$defs/findings"},"feedback":{"$ref":"#/$defs/findings"}},"required":["summary","decisions","actionItems","unresolvedQuestions","risks","feedback"],"$defs":{"findings":{"type":"array","maxItems":3,"items":{"type":"object","additionalProperties":false,"properties":{"kind":{"type":"string","enum":["fact","inference","recommendation"]},"text":{"type":"string","maxLength":300},"evidenceTokens":{"type":"array","minItems":1,"maxItems":2,"uniqueItems":true,"items":{"type":"string"}}},"required":["kind","text","evidenceTokens"]}}}}
    """

    private static let synthesisSchema = """
    {"type":"object","additionalProperties":false,"properties":{"summary":{"$ref":"#/$defs/findings"},"decisions":{"$ref":"#/$defs/findings"},"actionItems":{"$ref":"#/$defs/findings"},"unresolvedQuestions":{"$ref":"#/$defs/findings"},"risks":{"$ref":"#/$defs/findings"},"feedback":{"$ref":"#/$defs/findings"}},"required":["summary","decisions","actionItems","unresolvedQuestions","risks","feedback"],"$defs":{"findings":{"type":"array","maxItems":1,"items":{"type":"object","additionalProperties":false,"properties":{"kind":{"type":"string","enum":["fact","inference","recommendation"]},"text":{"type":"string","maxLength":250},"evidenceTokens":{"type":"array","minItems":1,"maxItems":2,"uniqueItems":true,"items":{"type":"string"}}},"required":["kind","text","evidenceTokens"]}}}}
    """
}

struct ClaudeCodeCommand: Sendable {
    let model: String?
    let jsonSchema: String

    var arguments: [String] {
        var result = [
            "--print",
            "--safe-mode",
            "--restricted",
            "--tools", "",
            "--strict-mcp-config",
            "--disable-slash-commands",
            "--no-session-persistence",
            "--input-format", "text",
            "--output-format", "json",
            "--json-schema", jsonSchema,
        ]
        if let model = model?.trimmingCharacters(in: .whitespacesAndNewlines), !model.isEmpty {
            result += ["--model", model]
        }
        return result
    }
}

enum ClaudeCodeResponseError: LocalizedError, Equatable {
    case malformedOutput
    case missingStructuredOutput

    var errorDescription: String? {
        switch self {
        case .malformedOutput: "Claude Code returned malformed JSON. Try again or verify the CLI installation."
        case .missingStructuredOutput: "Claude Code did not return the requested structured coaching output."
        }
    }
}

enum ClaudeCodeResponseParser {
    private struct Envelope<Output: Decodable>: Decodable {
        let structuredOutput: Output?
        let modelUsage: [String: ModelUsage]?

        enum CodingKeys: String, CodingKey {
            case structuredOutput = "structured_output"
            case modelUsage
        }
    }

    private struct ModelUsage: Decodable {}

    private struct LiveOutput: Decodable {
        struct Suggestion: Decodable {
            let category: LiveCoachingCategory
            let message: String
            let evidenceTokens: [String]
        }

        let stateSummary: String
        let suggestions: [Suggestion]
    }

    private struct PostOutput: Decodable {
        struct Finding: Decodable {
            let kind: CoachingFindingKind
            let text: String
            let evidenceTokens: [String]
        }

        let summary: [Finding]
        let decisions: [Finding]
        let actionItems: [Finding]
        let unresolvedQuestions: [Finding]
        let risks: [Finding]
        let feedback: [Finding]
    }

    static func live(data: Data, moments: [CoachingTranscriptMoment]) throws -> LiveCoachingResponse {
        let envelope: Envelope<LiveOutput>
        do {
            envelope = try JSONDecoder().decode(Envelope<LiveOutput>.self, from: data)
        } catch {
            throw ClaudeCodeResponseError.malformedOutput
        }
        guard let output = envelope.structuredOutput else { throw ClaudeCodeResponseError.missingStructuredOutput }
        let evidenceByToken = Dictionary(uniqueKeysWithValues: moments.map { ($0.token, $0.evidence) })
        let suggestions = output.suggestions.compactMap { item -> LiveCoachingSuggestion? in
            let tokens = uniqueTokens(item.evidenceTokens)
            let evidence = tokens.compactMap { evidenceByToken[$0] }.map(boundedEvidence)
            guard !evidence.isEmpty, evidence.count == tokens.count else { return nil }
            return LiveCoachingSuggestion(
                category: item.category,
                message: bounded(item.message, maximumUnicodeScalars: 500),
                evidence: evidence
            )
        }
        return LiveCoachingResponse(
            suggestions: suggestions,
            stateSummary: bounded(output.stateSummary, maximumUnicodeScalars: 8_000),
            actualModel: reportedModels(envelope.modelUsage)
        )
    }

    static func postCall(data: Data, moments: [CoachingTranscriptMoment]) throws -> PostCallCoachingResponse {
        let envelope: Envelope<PostOutput>
        do {
            envelope = try JSONDecoder().decode(Envelope<PostOutput>.self, from: data)
        } catch {
            throw ClaudeCodeResponseError.malformedOutput
        }
        guard let output = envelope.structuredOutput else { throw ClaudeCodeResponseError.missingStructuredOutput }
        let evidenceByToken = Dictionary(uniqueKeysWithValues: moments.map { ($0.token, $0.evidence) })
        func findings(_ items: [PostOutput.Finding]) -> [CoachingFinding] {
            items.compactMap { item in
                let tokens = uniqueTokens(item.evidenceTokens)
                let evidence = tokens.compactMap { evidenceByToken[$0] }.map(boundedEvidence)
                guard !evidence.isEmpty, evidence.count == tokens.count else { return nil }
                return CoachingFinding(
                    kind: item.kind,
                    text: bounded(item.text, maximumUnicodeScalars: 300),
                    evidence: evidence
                )
            }
        }
        return PostCallCoachingResponse(
            analysis: PostCallAnalysis(
                summary: findings(output.summary),
                decisions: findings(output.decisions),
                actionItems: findings(output.actionItems),
                unresolvedQuestions: findings(output.unresolvedQuestions),
                risks: findings(output.risks),
                feedback: findings(output.feedback)
            ),
            actualModel: reportedModels(envelope.modelUsage)
        )
    }

    private static func reportedModels(_ usage: [String: ModelUsage]?) -> String? {
        guard let models = usage?.keys.sorted(), !models.isEmpty else { return nil }
        return models.joined(separator: ", ")
    }

    private static func uniqueTokens(_ tokens: [String]) -> [String] {
        var seen: Set<String> = []
        return tokens.filter { seen.insert($0).inserted }
    }

    private static func bounded(_ value: String, maximumUnicodeScalars: Int) -> String {
        guard value.unicodeScalars.count > maximumUnicodeScalars else { return value }
        return String(String.UnicodeScalarView(value.unicodeScalars.prefix(maximumUnicodeScalars)))
    }

    private static func boundedEvidence(_ evidence: CoachingEvidence) -> CoachingEvidence {
        var result = evidence
        result.quote = bounded(evidence.quote, maximumUnicodeScalars: 250)
        return result
    }
}

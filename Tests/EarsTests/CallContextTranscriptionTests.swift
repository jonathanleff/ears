import EarsCore
import Testing
import WhisperKit
@testable import Ears

@Test func promptTokensRejectControlTokensAndRespectWhisperBudget() {
    let tokens = Array(0...300) + [50_257, 50_258, -1]
    let filtered = LocalTranscriptionService.filteredPromptTokens(
        tokens,
        specialTokenBegin: 50_257,
        maximumCount: 12
    )

    #expect(filtered == Array(289...300))
    #expect(filtered.allSatisfy { $0 >= 0 && $0 < 50_257 })
}

@Test func liveAndRecoveryUseTheSharedDecodingOptionsBuilder() {
    let prompted = LocalTranscriptionService.decodingOptions(promptTokens: [10, 20])
    let empty = LocalTranscriptionService.decodingOptions(promptTokens: [])

    #expect(prompted.promptTokens == [10, 20])
    #expect(prompted.language == "en")
    #expect(prompted.wordTimestamps)
    #expect(prompted.skipSpecialTokens)
    #expect(prompted.chunkingStrategy == .vad)
    #expect(empty.promptTokens == nil)
}

@Test func promptStateFeedsBothChannelsAndClearsBetweenCalls() {
    var state = TranscriptionPromptState()
    let context = CallContext(
        participantNames: ["Ada"],
        vocabulary: ["WhisperKit"],
        meetingPurpose: "Must stay structured"
    )

    state.reset(context: context) { source, prompt in
        #expect(prompt == "Ada, WhisperKit")
        return source == .me
            ? (tokens: [10, 50_257, 20], specialTokenBegin: 50_257)
            : (tokens: [30, -1, 40], specialTokenBegin: 50_257)
    }

    #expect(state.decodingOptions(for: .me).promptTokens == [10, 20])
    #expect(state.decodingOptions(for: .others).promptTokens == [30, 40])

    state.reset(context: nil) { _, _ in
        Issue.record("A context-free reset must not tokenize a stale prompt")
        return nil
    }

    #expect(state.decodingOptions(for: .me).promptTokens == nil)
    #expect(state.decodingOptions(for: .others).promptTokens == nil)
}

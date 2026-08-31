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

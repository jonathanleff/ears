import Testing
import WhisperKit
@testable import Ears

// Live decodes and the whole-file pass both build their options through
// `decodingOptions()`. WhisperKit 1.1.0 mis-decodes any prompt, so call context
// must not reach either of them.
@Test func liveAndWholeFileDecodingCarryNoPromptTokens() {
    let options = LocalTranscriptionService.decodingOptions()

    #expect(options.promptTokens == nil)
    #expect(options.language == "en")
    #expect(options.wordTimestamps)
    #expect(options.skipSpecialTokens)
    #expect(options.chunkingStrategy == .vad)
}

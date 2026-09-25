import Testing
import WhisperKit
@testable import Ears

// Live decodes build their options through `decodingOptions()`, and the whole-file
// pass through `recoveryDecodingOptions()`, which starts from it. WhisperKit 1.1.0
// mis-decodes any prompt, so call context must not reach either of them.
@Test func liveAndWholeFileDecodingCarryNoPromptTokens() {
    for options in [
        LocalTranscriptionService.decodingOptions(),
        LocalTranscriptionService.recoveryDecodingOptions(),
    ] {
        #expect(options.promptTokens == nil)
        #expect(options.language == "en")
        #expect(options.wordTimestamps)
        #expect(options.skipSpecialTokens)
        #expect(options.chunkingStrategy == .vad)
    }
}

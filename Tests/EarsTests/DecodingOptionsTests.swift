import Foundation
import Testing
import WhisperKit
@testable import Ears

// A voice-activity chunk that starts mid-sentence fails WhisperKit's first-token
// check, and the resampled retry is garbled enough that the confidence policy drops
// the whole window. The whole-file pass therefore decodes without that check, and
// keeps two temperature fallbacks for windows that fail WhisperKit's other checks.
@Test func wholeFileDecodingSkipsFirstTokenCheckAndKeepsFallback() {
    let options = LocalTranscriptionService.recoveryDecodingOptions()

    #expect(options.firstTokenLogProbThreshold == nil)
    #expect(options.temperatureFallbackCount == 2)
}

@Test func liveDecodingKeepsWhisperKitFirstTokenCheck() {
    let options = LocalTranscriptionService.decodingOptions()

    #expect(options.firstTokenLogProbThreshold != nil)
    #expect(options.firstTokenLogProbThreshold == DecodingOptions().firstTokenLogProbThreshold)
    #expect(options.temperatureFallbackCount == 2)
}

@Test func wholeFileDecodingDiffersFromLiveOnlyInFirstTokenCheck() throws {
    let live = LocalTranscriptionService.decodingOptions()
    var wholeFile = LocalTranscriptionService.recoveryDecodingOptions()
    wholeFile.firstTokenLogProbThreshold = live.firstTokenLogProbThreshold
    let encoder = JSONEncoder()
    encoder.outputFormatting = .sortedKeys

    #expect(try encoder.encode(wholeFile) == encoder.encode(live))
}

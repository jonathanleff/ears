import AVFoundation
import EarsCore
import Foundation
import Testing
@testable import Ears

/// Replays retained session audio through the real finalization pipeline and
/// checks that no finalized text lands on audio without gate activity.
///
/// Run with:
///   EARS_RUN_SESSION_AUDIO_EVAL=1 \
///   EARS_TEST_MODEL_FOLDER=/path/to/openai_whisper-large-v3-v20240930_626MB \
///   EARS_EVAL_MICROPHONE_AUDIO=/path/to/<session>.microphone.caf \
///   EARS_EVAL_SYSTEM_AUDIO=/path/to/<session>.diarization.caf \
///   swift test --filter sessionAudioEvaluation
@Test func sessionAudioEvaluationProducesNoTextOnSilence() async throws {
    let environment = ProcessInfo.processInfo.environment
    guard environment["EARS_RUN_SESSION_AUDIO_EVAL"] == "1" else { return }
    let modelFolder = URL(fileURLWithPath: try #require(environment["EARS_TEST_MODEL_FOLDER"]))
    let microphoneURL = environment["EARS_EVAL_MICROPHONE_AUDIO"].map { URL(fileURLWithPath: $0) }
    let systemURL = environment["EARS_EVAL_SYSTEM_AUDIO"].map { URL(fileURLWithPath: $0) }
    #expect(microphoneURL != nil || systemURL != nil)

    let transcriber = LocalTranscriptionService(modelDirectory: modelFolder)
    try await transcriber.load(modelFolder: modelFolder)
    await transcriber.reset()
    await transcriber.setDiagnosticsEnabled(true)

    let finalization = try await transcriber.finalize(
        microphoneAudioURL: microphoneURL,
        systemAudioURL: systemURL
    )
    #expect(finalization.usedAuthoritativePass)
    #expect(finalization.warning == nil)

    let timelines: [AudioSource: AudioActivityTimeline] = [
        .me: microphoneURL.flatMap(RecoveryAudioInspector.activityTimeline(at:)),
        .others: systemURL.flatMap(RecoveryAudioInspector.activityTimeline(at:)),
    ].compactMapValues { $0 }

    var onSilence: [TranscriptSegment] = []
    for segment in finalization.segments {
        let active = LocalTranscriptionService.activeAudioDuration(
            in: timelines[segment.source],
            startOffset: segment.startOffset,
            endOffset: segment.endOffset
        )
        let required = TranscriptionConfidencePolicy.requiredActiveAudioDuration(
            wordCount: LocalTranscriptionService.wordCount(segment.text)
        )
        let isSilent = active.map { $0 < required } ?? false
        print("\(isSilent ? "✘" : " ") [\(TranscriptFormatter.timestamp(segment.startOffset))] \(segment.source.rawValue): \(segment.text)  (active \(String(format: "%.2f", active ?? -1))s)")
        if isSilent { onSilence.append(segment) }
    }
    let diagnostics = await transcriber.diagnosticsReport()
    let rejected = diagnostics.filter { $0.decision == .rejected }
    print("finalized segments: \(finalization.segments.count); rejected candidates: \(rejected.count)")
    for record in rejected {
        print("  rejected [\(TranscriptFormatter.timestamp(record.startOffset))] \(record.source.rawValue): \(record.candidateText) reason=\(record.rejectionReason.map { "\($0)" } ?? "-")")
    }
    print("latencies: \(finalization.latencies)")

    #expect(onSilence.isEmpty, "Finalized text without gate activity: \(onSilence.map(\.text))")
}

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
///
/// Add EARS_EVAL_STREAM_LIVE=1 to first stream the retained audio through the
/// live decoder in one-second chunks, so finalization has to stitch real
/// overlapping live and whole-file candidates (TSK-209).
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

    var liveSegments: [TranscriptSegment] = []
    if environment["EARS_EVAL_STREAM_LIVE"] == "1" {
        for (source, url) in [(AudioSource.me, microphoneURL), (.others, systemURL)] {
            guard let url else { continue }
            let samples = try monoSamples(at: url)
            for offset in stride(from: 0, to: samples.count, by: 16_000) {
                let chunk = AudioChunk(
                    source: source,
                    samples: Array(samples[offset..<min(offset + 16_000, samples.count)]),
                    timestamp: Double(offset) / 16_000
                )
                if let visible = try await transcriber.ingest(chunk) { liveSegments = visible }
            }
        }
        print("live segments before finalization: \(liveSegments.count)")
    }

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

    // The reconciler never joins text across segments, so a word pair repeated
    // across a segment boundary is a stitching artifact; one repeated inside a
    // single segment came from the decoder itself.
    let stitchedRepeats = repeatedBigrams(finalization.segments.map(\.text))
    let decoderRepeats = finalization.segments.flatMap { repeatedBigrams([$0.text]) }
    print("repeated word pairs: stitched \(stitchedRepeats) decoder \(decoderRepeats)")
    #expect(Set(stitchedRepeats).isSubset(of: Set(decoderRepeats)), "Stitching introduced repeats: \(stitchedRepeats)")
}

private func monoSamples(at url: URL) throws -> [Float] {
    let audio = try AVAudioFile(forReading: url)
    let format = try #require(AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false))
    let converter = try #require(AVAudioConverter(from: audio.processingFormat, to: format))
    let capacity = AVAudioFrameCount(Double(audio.length) * 16_000 / audio.processingFormat.sampleRate) + 1
    let output = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: capacity))
    var readError: NSError?
    nonisolated(unsafe) var exhausted = false
    converter.convert(to: output, error: &readError) { count, status in
        guard !exhausted, let input = AVAudioPCMBuffer(pcmFormat: audio.processingFormat, frameCapacity: count) else {
            status.pointee = .endOfStream
            return nil
        }
        do { try audio.read(into: input, frameCount: count) } catch { status.pointee = .endOfStream; return nil }
        if input.frameLength == 0 { exhausted = true; status.pointee = .endOfStream; return nil }
        status.pointee = .haveData
        return input
    }
    if let readError { throw readError }
    return Array(UnsafeBufferPointer(start: try #require(output.floatChannelData?[0]), count: Int(output.frameLength)))
}

private func repeatedBigrams(_ texts: [String]) -> [String] {
    let words = texts.flatMap { text in
        text.lowercased().split(whereSeparator: \.isWhitespace).map { token in
            String(token.unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) || $0 == "'" })
        }
    }.filter { !$0.isEmpty }
    guard words.count >= 4 else { return [] }
    var result: [String] = []
    for index in 0..<(words.count - 3) {
        let repeated = words[index] == words[index + 2] && words[index + 1] == words[index + 3]
        if repeated { result.append("\(words[index]) \(words[index + 1])") }
    }
    return result
}

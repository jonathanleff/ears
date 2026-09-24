import AVFoundation
import EarsCore
import Foundation
import Testing
@testable import Ears
@testable import EarsDiarization

/// Returns ranges per track, keyed by the recovery file name, and records every
/// file it was asked to analyse.
private actor PerTrackDiarizationBackend: SpeakerDiarizationBackend {
    private(set) var processed: [(file: String, options: DiarizationOptions)] = []
    var results: [String: [DiarizationRange]] = [:]

    func prepareModels(allowDownload: Bool) async throws {}

    func diarize(fileURL: URL, options: DiarizationOptions) async throws -> [DiarizationRange] {
        processed.append((fileURL.lastPathComponent, options))
        return results[fileURL.lastPathComponent] ?? []
    }

    func resetSession() async {}

    func setResults(_ results: [String: [DiarizationRange]]) { self.results = results }
    func processedFiles() -> [String] { processed.map(\.file) }
    func processedOptions() -> [DiarizationOptions] { processed.map(\.options) }
}

private struct AutomaticNoOpCoachingProvider: CoachingProviding {
    func live(_ request: LiveCoachingRequest) async throws -> LiveCoachingResponse {
        LiveCoachingResponse(suggestions: [], stateSummary: "", actualModel: "test")
    }

    func postCall(_ request: PostCallCoachingRequest) async throws -> PostCallCoachingResponse {
        PostCallCoachingResponse(analysis: PostCallAnalysis(), actualModel: "test")
    }
}

private func writeAudio(samples: [Float], to url: URL) throws {
    let format = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16_000, channels: 1, interleaved: false)!
    let file = try AVAudioFile(forWriting: url, settings: format.settings, commonFormat: .pcmFormatInt16, interleaved: false)
    let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(samples.count))!
    buffer.frameLength = AVAudioFrameCount(samples.count)
    for index in samples.indices {
        buffer.int16ChannelData![0][index] = Int16(clamping: Int(samples[index] * Float(Int16.max)))
    }
    try file.write(from: buffer)
}

private func writeRecovery(
    _ session: TranscriptSession,
    to store: SessionStore,
    systemAudible: Bool
) async throws -> RecoveryRecord {
    let urls = try await store.audioURLs(for: session.id)
    let seconds = 40 * 16_000
    try writeAudio(samples: Array(repeating: 0.25, count: seconds), to: urls.microphone)
    try writeAudio(samples: Array(repeating: systemAudible ? 0.25 : 0, count: seconds), to: urls.system)
    let record = RecoveryRecord(
        session: session,
        microphoneAudioPath: urls.microphone.path,
        systemAudioPath: urls.system.path,
        audioActivityState: .meaningful
    )
    try await store.writeRecovery(record)
    return record
}

private func spoken(_ source: AudioSource, _ text: String, at start: TimeInterval) -> TranscriptSegment {
    let words = text.split(separator: " ").enumerated().map { index, word in
        TranscriptWord(
            text: (index == 0 ? "" : " ") + word,
            startOffset: start + Double(index) * 0.4,
            endOffset: start + Double(index) * 0.4 + 0.32,
            probability: 0.9
        )
    }
    return TranscriptSegment(
        source: source,
        startOffset: words.first!.startOffset,
        endOffset: words.last!.endOffset,
        text: text,
        isFinal: true,
        words: words
    )
}

@MainActor
private func makeModel(
    store: SessionStore,
    backend: PerTrackDiarizationBackend,
    segments: [TranscriptSegment]
) -> AppModel {
    AppModel(
        sessionStore: store,
        automaticallyBootstrap: false,
        coachingProviderFactory: { _ in AutomaticNoOpCoachingProvider() },
        finalizeTranscript: { _, _, _ in
            TranscriptionFinalization(segments: segments, usedAuthoritativePass: true, warning: nil, latencies: [:])
        },
        diarizationBackend: { backend },
        sortformerDiarizationBackend: { backend }
    )
}

@MainActor
private func finalize(_ model: AppModel, _ session: TranscriptSession, recovery: RecoveryRecord) async throws {
    model.currentSession = session
    model.state = .finalizing
    await model.finalizeStoppedRecording(session, recovery: recovery).value
    let deadline = ContinuousClock.now.advanced(by: .seconds(5))
    while !model.finalizingSessions.isEmpty, ContinuousClock.now < deadline {
        try await Task.sleep(for: .milliseconds(10))
    }
}

// A headphones call recorded automatically: remote speakers are separated on system
// audio and the one microphone voice is Me, with no mode chosen up front.
@MainActor
@Test func automaticFinalizationDiarizesBothTracksAndLabelsTheSoleMicrophoneVoiceMe() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let store = SessionStore(baseURL: root)
    let backend = PerTrackDiarizationBackend()
    await backend.setResults([
        "microphone.caf": [DiarizationRange(speakerID: "a", startOffset: 0, endOffset: 2, qualityScore: 0.9)],
        "system.caf": [
            DiarizationRange(speakerID: "x", startOffset: 3, endOffset: 4.2, qualityScore: 0.9),
            DiarizationRange(speakerID: "y", startOffset: 6, endOffset: 7.2, qualityScore: 0.9),
        ],
    ])
    let segments = [
        spoken(.me, "Morning all", at: 0),
        spoken(.others, "Hi there", at: 3),
        spoken(.others, "Hello everyone", at: 6),
    ]
    let model = makeModel(store: store, backend: backend, segments: segments)
    let session = TranscriptSession(status: .recording, captureTopology: .automatic)
    let recovery = try await writeRecovery(session, to: store, systemAudible: true)

    try await finalize(model, session, recovery: recovery)

    #expect(await backend.processedFiles() == ["system.caf", "microphone.caf"])
    #expect(await backend.processedOptions() == [DiarizationOptions(), DiarizationOptions()])
    let saved = try #require(try await store.session(id: session.id))
    #expect(saved.captureTopology == .automatic)
    #expect(saved.speakerNames == ["me": "Me", "remote-1": "Speaker 1", "remote-2": "Speaker 2"])
    #expect(saved.userEdits == "[00:00] Me: Morning all\n[00:03] Speaker 1: Hi there\n[00:06] Speaker 2: Hello everyone")
    #expect(model.finalizationWarnings[session.id] == nil)
    let retainedMicrophone = await store.retainedMicrophoneAudioURL(for: session.id)
    let retainedSystem = await store.retainedSystemAudioURL(for: session.id)
    #expect(!FileManager.default.fileExists(atPath: retainedMicrophone.path))
    #expect(!FileManager.default.fileExists(atPath: retainedSystem.path))
    #expect(model.canToggleDiarization)
}

// A room meeting recorded automatically: the silent system track is not analysed and
// does not warn, and the microphone separates everyone in the room.
@MainActor
@Test func automaticFinalizationSkipsASilentSystemTrack() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let store = SessionStore(baseURL: root)
    let backend = PerTrackDiarizationBackend()
    await backend.setResults([
        "microphone.caf": [
            DiarizationRange(speakerID: "a", startOffset: 0, endOffset: 1.2, qualityScore: 0.9),
            DiarizationRange(speakerID: "b", startOffset: 3, endOffset: 4.2, qualityScore: 0.9),
        ],
    ])
    let segments = [spoken(.me, "Shall we", at: 0), spoken(.me, "Yes please", at: 3)]
    let model = makeModel(store: store, backend: backend, segments: segments)
    let session = TranscriptSession(status: .recording, captureTopology: .automatic)
    let recovery = try await writeRecovery(session, to: store, systemAudible: false)

    try await finalize(model, session, recovery: recovery)

    #expect(await backend.processedFiles() == ["microphone.caf"])
    let saved = try #require(try await store.session(id: session.id))
    #expect(saved.userEdits == "[00:00] Speaker 1: Shall we\n[00:03] Speaker 2: Yes please")
    #expect(model.finalizationWarnings[session.id] == nil)
}

// Laptop speakers: the remote sentence echoes on the microphone. The echo is removed
// from the transcript, its microphone cluster is dropped, and the person at the laptop
// stays Me.
@MainActor
@Test func automaticFinalizationRemovesSpeakerEchoFromTheMicrophone() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let store = SessionStore(baseURL: root)
    let backend = PerTrackDiarizationBackend()
    let sentence = "we should really finalize the release schedule before thursday because marketing needs lead time"
    await backend.setResults([
        "system.caf": [DiarizationRange(speakerID: "x", startOffset: 10, endOffset: 16, qualityScore: 0.9)],
        "microphone.caf": [
            DiarizationRange(speakerID: "echo", startOffset: 10.3, endOffset: 16.3, qualityScore: 0.9),
            DiarizationRange(speakerID: "local", startOffset: 20, endOffset: 23, qualityScore: 0.9),
        ],
    ])
    let segments = [
        spoken(.others, sentence, at: 10),
        spoken(.me, sentence, at: 10.3),
        spoken(.me, "sounds good I will draft it", at: 20),
    ]
    let model = makeModel(store: store, backend: backend, segments: segments)
    let session = TranscriptSession(status: .recording, captureTopology: .automatic)
    let recovery = try await writeRecovery(session, to: store, systemAudible: true)

    try await finalize(model, session, recovery: recovery)

    let saved = try #require(try await store.session(id: session.id))
    #expect(saved.userEdits == "[00:10] Speaker 1: \(sentence)\n[00:20] Me: sounds good I will draft it")
    #expect(saved.speakerNames == ["me": "Me", "remote-1": "Speaker 1"])
    #expect(model.finalizationWarnings[session.id] == nil)
}

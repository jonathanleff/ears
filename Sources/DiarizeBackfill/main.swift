import AVFoundation
import EarsCore
import EarsDiarization
import FluidAudio
import Foundation

// Developer backfill: re-runs whole-call speaker diarization against a saved
// session's retained audio.
//
// By default it diarizes the retained MICROPHONE track and marks the session as
// in-person. Use it for recordings that were captured in call mode before the
// In person capture mode existed, to re-cluster an in-person session with a
// different --num-speakers, or to compare the two engines with --engine
// sortformer|vbx. Requires `<uuid>.microphone.caf` beside the session JSON.
//
// With --automatic it runs the pipeline new recordings use: speaker echo is
// removed from the microphone transcript, both retained tracks are diarized
// (`<uuid>.microphone.caf` and `<uuid>.diarization.caf`, the system track), and
// the session is marked automatic. --num-speakers is ignored in this mode.

struct BackfillError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

let sessionsURL = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
    .appendingPathComponent("Ears/Sessions", isDirectory: true)
let modelDirectory = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
    .appendingPathComponent("Ears/Models/FluidAudio", isDirectory: true)

var arguments = Array(CommandLine.arguments.dropFirst())
var apply = false
var outputRoot = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
var identifiers: [String] = []
var minSpeakers: Int?
var maxSpeakers: Int?
var numSpeakers: Int?
var clusteringThreshold: Double?
var engine = DiarizationEngine.fluidAudioVBx
var automatic = false
var index = 0
while index < arguments.count {
    switch arguments[index] {
    case "--apply":
        apply = true
    case "--automatic":
        automatic = true
    case "--min-speakers":
        index += 1
        minSpeakers = Int(arguments[index])
    case "--max-speakers":
        index += 1
        maxSpeakers = Int(arguments[index])
    case "--num-speakers":
        index += 1
        numSpeakers = Int(arguments[index])
    case "--threshold":
        index += 1
        clusteringThreshold = Double(arguments[index])
    case "--engine":
        index += 1
        switch arguments[index].lowercased() {
        case "vbx": engine = .fluidAudioVBx
        case "sortformer": engine = .sortformerHybrid
        default: throw BackfillError(message: "--engine must be vbx or sortformer.")
        }
    case "--output":
        index += 1
        outputRoot = URL(fileURLWithPath: arguments[index])
    default:
        identifiers.append(arguments[index])
    }
    index += 1
}

guard !identifiers.isEmpty else {
    throw BackfillError(
        message: "Usage: DiarizeBackfill [--engine vbx|sortformer] [--automatic | --num-speakers N] [--apply] [--output DIR] <session-uuid>..."
    )
}

try FileManager.default.createDirectory(at: outputRoot, withIntermediateDirectories: true)

@Sendable func log(_ message: String) {
    FileHandle.standardError.write(Data("\(message)\n".utf8))
}

/// Progress callbacks arrive off the calling task, so the last reported
/// percentage needs a lock rather than a captured `var`.
final class ProgressTracker: @unchecked Sendable {
    private let lock = NSLock()
    private var lastReport = 0

    /// Returns the new decade boundary when progress has advanced past one.
    func advance(to percent: Int) -> Int? {
        lock.lock()
        defer { lock.unlock() }
        guard percent >= lastReport + 10 else { return nil }
        lastReport = percent - percent % 10
        return lastReport
    }
}

/// Caches the loaded VBx models and builds a manager per track. The manager is
/// not Sendable, so it has to stay local to the call that uses it; this mirrors
/// `FluidAudioDiarizationBackend` in the app, which builds one per finalization.
final class VBxEngine: @unchecked Sendable {
    private let config: OfflineDiarizerConfig
    private let models: OfflineDiarizerModels

    private init(config: OfflineDiarizerConfig, models: OfflineDiarizerModels) {
        self.config = config
        self.models = models
    }

    /// Loads the models off the main actor so they never become main-actor
    /// isolated state that cannot be handed to the concurrent diarizer.
    static func load(config: OfflineDiarizerConfig, modelDirectory: URL) async throws -> VBxEngine {
        VBxEngine(config: config, models: try await OfflineDiarizerModels.load(from: modelDirectory))
    }

    func diarize(_ url: URL) async throws -> [DiarizationRange] {
        let progress = ProgressTracker()
        let manager = OfflineDiarizerManager(config: config)
        manager.initialize(models: models)
        let result = try await manager.process(url) { done, total in
            let percent = Int(Double(done) / Double(max(1, total)) * 100)
            if let milestone = progress.advance(to: percent) {
                log("    \(milestone)% (\(done)/\(total) chunks)")
            }
        }
        return result.segments.map { segment in
            DiarizationRange(
                speakerID: segment.speakerId,
                startOffset: TimeInterval(segment.startTimeSeconds),
                endOffset: TimeInterval(segment.endTimeSeconds),
                qualityScore: segment.qualityScore
            )
        }
    }
}

var vbxEngine: VBxEngine?
var sortformerBackend: ExperimentalSortformerDiarizationBackend?
ModelHub.offlineMode = true
switch engine {
case .fluidAudioVBx:
    var config = OfflineDiarizerConfig.default
    if let clusteringThreshold { config.clustering.threshold = clusteringThreshold }
    config.clustering.minSpeakers = minSpeakers
    config.clustering.maxSpeakers = maxSpeakers
    config.clustering.numSpeakers = numSpeakers
    log("Engine: Standard VBx. Clustering: threshold=\(config.clustering.threshold) min=\(minSpeakers.map(String.init) ?? "-") max=\(maxSpeakers.map(String.init) ?? "-") num=\(numSpeakers.map(String.init) ?? "-")")
    log("Loading offline diarization models from \(modelDirectory.path)…")
    vbxEngine = try await VBxEngine.load(config: config, modelDirectory: modelDirectory)
case .sortformerHybrid:
    if clusteringThreshold != nil || minSpeakers != nil || maxSpeakers != nil {
        log("Note: --threshold, --min-speakers, and --max-speakers only apply to --engine vbx.")
    }
    log("Engine: Sortformer hybrid. Speaker cap: \(numSpeakers.map(String.init) ?? "none")")
    log("Loading Sortformer and embedding models…")
    let backend = ExperimentalSortformerDiarizationBackend()
    try await backend.prepareModels(allowDownload: false)
    sortformerBackend = backend
}
log("Models ready.\n")

let decoder = JSONDecoder()
decoder.dateDecodingStrategy = .secondsSince1970
let encoder = JSONEncoder()
encoder.dateEncodingStrategy = .secondsSince1970
encoder.outputFormatting = [.prettyPrinted, .sortedKeys]

/// Diarizes one retained track with the engine chosen on the command line.
@MainActor
func diarize(_ url: URL, speakerCount: Int?) async throws -> (ranges: [DiarizationRange], timings: DiarizationTimingReport?) {
    if let vbxEngine {
        return (try await vbxEngine.diarize(url), nil)
    } else if let sortformerBackend {
        await sortformerBackend.resetSession()
        let ranges = try await sortformerBackend.diarize(
            fileURL: url,
            options: DiarizationOptions(expectedSpeakerCount: speakerCount)
        )
        return (ranges, await sortformerBackend.lastTimings())
    }
    throw BackfillError(message: "No diarization engine was prepared.")
}

func logSpeakers(_ report: DiarizationDiagnosticReport) {
    for speaker in report.speakers {
        log(String(format: "      %@: %5d ranges, %7.1fs speaking, quality %.2f",
                   speaker.speakerID, speaker.rangeCount, speaker.totalDuration, speaker.averageQuality))
    }
}

if automatic, numSpeakers != nil {
    log("Note: --num-speakers is ignored with --automatic; both tracks are clustered unconstrained.")
}

for identifier in identifiers {
    guard let uuid = UUID(uuidString: identifier) else {
        throw BackfillError(message: "\(identifier) is not a session UUID.")
    }
    let sessionURL = sessionsURL.appendingPathComponent("\(uuid.uuidString).json")
    let microphoneURL = sessionsURL.appendingPathComponent("\(uuid.uuidString).microphone.caf")
    let systemURL = sessionsURL.appendingPathComponent("\(uuid.uuidString).diarization.caf")
    guard FileManager.default.fileExists(atPath: sessionURL.path) else {
        throw BackfillError(message: "No transcript at \(sessionURL.path)")
    }
    guard FileManager.default.fileExists(atPath: microphoneURL.path) else {
        throw BackfillError(message: "No retained microphone audio at \(microphoneURL.path)")
    }
    if automatic, !FileManager.default.fileExists(atPath: systemURL.path) {
        throw BackfillError(message: "No retained system audio at \(systemURL.path); --automatic needs both tracks.")
    }

    var session = try decoder.decode(TranscriptSession.self, from: Data(contentsOf: sessionURL))
    log("=== \(session.title ?? uuid.uuidString)")

    let started = Date()
    let report: DiarizationDiagnosticReport
    let aligned: [TranscriptSegment]
    if automatic {
        // A session the app already finalized has its echoed words removed; the
        // saved record still lets the echo cluster be recognized.
        let echo = RemoteEchoFilter.filter(session.segments, microphoneStartDelay: session.microphoneStartDelay)
            .including(session.speakerEcho)
        if let offset = echo.trackOffset {
            log(String(format: "    Speaker echo: removed %d microphone words in %d spans (track offset %.2fs).",
                       echo.removedWordCount, echo.echoIntervals.count, offset))
        } else {
            log("    Speaker echo: none detected.")
        }
        // Qualified: FluidAudio also exports an `AudioSource`, and this file
        // imports both modules.
        var tracks: [EarsCore.AudioSource: TrackDiarization] = [:]
        var timings: [String: DiarizationTimingReport] = [:]
        let sources = SessionSpeakerAttribution.diarizedSources(for: .automatic, segments: echo.segments)
        for (source, url) in [(EarsCore.AudioSource.others, systemURL), (.me, microphoneURL)] {
            guard sources.contains(source) else {
                log("    \(url.lastPathComponent): too little transcribed speech, skipped.")
                continue
            }
            log("    diarizing \(url.lastPathComponent)…")
            let result = try await diarize(url, speakerCount: nil)
            tracks[source] = TrackDiarization(ranges: result.ranges, isAuthoritative: true)
            if let trackTimings = result.timings { timings[source == .me ? "microphone" : "systemAudio"] = trackTimings }
        }
        let attribution = SessionSpeakerAttribution.attribute(
            echo.segments,
            tracks: tracks,
            topology: .automatic,
            echo: echo
        )
        if attribution.echoSpeakerCount > 0 {
            log("    Dropped \(attribution.echoSpeakerCount) microphone speaker(s) that were remote voices from the speakers.")
        }
        aligned = attribution.segments
        report = DiarizationDiagnosticReport(
            isAuthoritative: true,
            warning: nil,
            ranges: attribution.ranges,
            trackTimings: timings.isEmpty ? nil : timings
        )
        session.captureTopology = .automatic
        session.expectedSpeakerCount = nil
        session.speakerEcho = echo.record
    } else {
        log("    \(session.segments.count) segments; diarizing \(microphoneURL.lastPathComponent)…")
        let result = try await diarize(microphoneURL, speakerCount: numSpeakers)
        var registry = SpeakerIDRegistry()
        let ranges = registry.canonicalize(result.ranges)
        report = DiarizationDiagnosticReport(isAuthoritative: true, warning: nil, ranges: ranges, timings: result.timings)
        // The room is on the microphone, so attribute the `.me` segments.
        aligned = SpeakerAttributor.align(session.segments, to: ranges, tentative: false, diarizedSource: .me)
        session.captureTopology = .inPerson
        session.expectedSpeakerCount = numSpeakers
    }
    let elapsed = Date().timeIntervalSince(started)
    log(String(format: "    %d ranges, %d speakers, %.1fs (%.1fx realtime)",
               report.ranges.count, report.speakers.count, elapsed,
               (session.endedAt ?? session.startedAt).timeIntervalSince(session.startedAt) / max(0.001, elapsed)))
    logSpeakers(report)

    let attributed = aligned.filter { $0.speakerAssignment?.speakerID != nil }.count
    log("    \(aligned.count) segments after alignment; \(attributed) carry a speaker.")

    var speakerNames: [String: String] = [:]
    for speaker in report.speakers {
        speakerNames[speaker.speakerID] = TranscriptFormatter.defaultSpeakerName(for: speaker.speakerID)
    }
    session.segments = aligned
    session.speakerNames = speakerNames
    session.diarizationEnabled = true
    session.diarizationEngine = engine
    let transcript = TranscriptFormatter.format(session)

    let stem = uuid.uuidString
    let reportName = automatic ? "\(stem).automatic-diarization.json" : "\(stem).mic-diarization.json"
    try transcript.write(to: outputRoot.appendingPathComponent("\(stem).diarized.txt"), atomically: true, encoding: .utf8)
    try encoder.encode(report).write(to: outputRoot.appendingPathComponent(reportName))
    try encoder.encode(session).write(to: outputRoot.appendingPathComponent("\(stem).session.json"))
    log("    wrote \(stem).diarized.txt / \(reportName.dropFirst(stem.count)) / .session.json")

    if apply {
        session.userEdits = transcript
        try encoder.encode(session).write(to: sessionURL)
        try transcript.write(to: sessionsURL.appendingPathComponent("\(stem).txt"), atomically: true, encoding: .utf8)
        try encoder.encode(report).write(to: sessionsURL.appendingPathComponent("\(stem).diarization.json"))
        log("    applied to the Ears library.")
    }
    log("")
}

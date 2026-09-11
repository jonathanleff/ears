import AVFoundation
import EarsCore
import EarsDiarization
import FluidAudio
import Foundation

// Developer backfill: re-runs whole-call speaker diarization against a saved
// session's retained MICROPHONE track and marks the session as in-person. Use
// it for recordings that were captured in call mode before the In person
// capture mode existed, to re-cluster an in-person session with a different
// --num-speakers, or to compare the two engines with --engine sortformer|vbx.
// Requires `<uuid>.microphone.caf` beside the session JSON.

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
var index = 0
while index < arguments.count {
    switch arguments[index] {
    case "--apply":
        apply = true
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
        message: "Usage: DiarizeBackfill [--engine vbx|sortformer] [--num-speakers N] [--apply] [--output DIR] <session-uuid>..."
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

var vbxManager: OfflineDiarizerManager?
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
    let manager = OfflineDiarizerManager(config: config)
    log("Loading offline diarization models from \(modelDirectory.path)…")
    let models = try await OfflineDiarizerModels.load(from: modelDirectory)
    manager.initialize(models: models)
    vbxManager = manager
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

for identifier in identifiers {
    guard let uuid = UUID(uuidString: identifier) else {
        throw BackfillError(message: "\(identifier) is not a session UUID.")
    }
    let sessionURL = sessionsURL.appendingPathComponent("\(uuid.uuidString).json")
    let microphoneURL = sessionsURL.appendingPathComponent("\(uuid.uuidString).microphone.caf")
    guard FileManager.default.fileExists(atPath: sessionURL.path) else {
        throw BackfillError(message: "No transcript at \(sessionURL.path)")
    }
    guard FileManager.default.fileExists(atPath: microphoneURL.path) else {
        throw BackfillError(message: "No retained microphone audio at \(microphoneURL.path)")
    }

    var session = try decoder.decode(TranscriptSession.self, from: Data(contentsOf: sessionURL))
    log("=== \(session.title ?? uuid.uuidString)")
    log("    \(session.segments.count) segments; diarizing \(microphoneURL.lastPathComponent)…")

    let started = Date()
    let rawRanges: [DiarizationRange]
    var timings: DiarizationTimingReport?
    if let vbxManager {
        let progress = ProgressTracker()
        let result = try await vbxManager.process(microphoneURL) { done, total in
            let percent = Int(Double(done) / Double(max(1, total)) * 100)
            if let milestone = progress.advance(to: percent) {
                log("    \(milestone)% (\(done)/\(total) chunks)")
            }
        }
        rawRanges = result.segments.map { segment in
            DiarizationRange(
                speakerID: segment.speakerId,
                startOffset: TimeInterval(segment.startTimeSeconds),
                endOffset: TimeInterval(segment.endTimeSeconds),
                qualityScore: segment.qualityScore
            )
        }
    } else if let sortformerBackend {
        await sortformerBackend.resetSession()
        rawRanges = try await sortformerBackend.diarize(
            fileURL: microphoneURL,
            options: DiarizationOptions(expectedSpeakerCount: numSpeakers)
        )
        timings = await sortformerBackend.lastTimings()
    } else {
        throw BackfillError(message: "No diarization engine was prepared.")
    }
    let elapsed = Date().timeIntervalSince(started)

    var registry = SpeakerIDRegistry()
    let ranges = registry.canonicalize(rawRanges)
    let report = DiarizationDiagnosticReport(isAuthoritative: true, warning: nil, ranges: ranges, timings: timings)
    log(String(format: "    %d ranges, %d speakers, %.1fs (%.1fx realtime)",
               ranges.count, report.speakers.count, elapsed,
               (session.endedAt ?? session.startedAt).timeIntervalSince(session.startedAt) / max(0.001, elapsed)))
    for speaker in report.speakers {
        log(String(format: "      %@: %5d ranges, %7.1fs speaking, quality %.2f",
                   speaker.speakerID, speaker.rangeCount, speaker.totalDuration, speaker.averageQuality))
    }

    // The room is on the microphone, so attribute the `.me` segments.
    let aligned = SpeakerAttributor.align(session.segments, to: ranges, tentative: false, diarizedSource: .me)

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
    session.captureTopology = .inPerson
    session.expectedSpeakerCount = numSpeakers
    let transcript = TranscriptFormatter.format(session)

    let stem = uuid.uuidString
    try transcript.write(to: outputRoot.appendingPathComponent("\(stem).diarized.txt"), atomically: true, encoding: .utf8)
    try encoder.encode(report).write(to: outputRoot.appendingPathComponent("\(stem).mic-diarization.json"))
    try encoder.encode(session).write(to: outputRoot.appendingPathComponent("\(stem).session.json"))
    log("    wrote \(stem).diarized.txt / .mic-diarization.json / .session.json")

    if apply {
        session.userEdits = transcript
        try encoder.encode(session).write(to: sessionURL)
        try transcript.write(to: sessionsURL.appendingPathComponent("\(stem).txt"), atomically: true, encoding: .utf8)
        try encoder.encode(report).write(to: sessionsURL.appendingPathComponent("\(stem).diarization.json"))
        log("    applied to the Ears library.")
    }
    log("")
}

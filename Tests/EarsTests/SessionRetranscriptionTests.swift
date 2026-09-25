import AVFoundation
import EarsCore
import EarsDiarization
import Foundation
import Testing
@testable import Ears

// Developer tool, opt in. Re-transcribes one saved session from its two retained
// tracks through the app's own recovery pipeline (AppModel.recover: whole-file
// transcription, echo removal, speaker analysis on both tracks) with the real
// WhisperKit, Sortformer and VBx models, inside a throwaway library, and writes the
// result for comparison. With EARS_RETRANSCRIBE_STAGE=1 it also stages a replacement
// for the saved session, which is applied by hand. Scripts/retranscribe-session.sh
// runs it and snapshots the library and the synced transcript folders before and
// after; README.md ("Re-transcribing a retained session") describes both modes and
// how to apply a staged replacement.
//
// A recovery is not a full finalization: there is no live decoder, so nothing is
// stitched in where the whole-file pass left a gap (LocalTranscriptionService.stitch).
// run.json lists the saved text the recovery has no counterpart for
// (savedTextOutsideRecovery), which a staged replacement drops.
//
// The recovery record carries the microphone start delay the original capture
// measured, as a real recording's record does from its first checkpoint, so echo
// removal searches the same window the session's own finalization did. An automatic
// session saved before the delay was recorded has none, and finalization then
// searched both directions too. A session recorded in Call or In person mode had no
// echo removed at finalization; the recovery removes it.
//
// It is skipped unless EARS_RETRANSCRIBE_SESSION or EARS_RETRANSCRIBE_OUT is set, and
// then fails unless both are:
//
//   EARS_RETRANSCRIBE_SESSION=<session UUID, or path to a saved <UUID>.json> \
//   EARS_RETRANSCRIBE_OUT=/path/to/scratch/output \
//   DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer \
//   swift test -c release -Xswiftc -enable-testing --filter SessionRetranscriptionTests
//
// The session's folder must hold <UUID>.json, <UUID>.microphone.caf and
// <UUID>.diarization.caf, which finalization keeps when "Retain all captured audio"
// is on.
//
// Optional:
//   EARS_RETRANSCRIBE_LIBRARY          Ears library a session UUID is looked up in (default:
//                                      ~/Library/Application Support/Ears, where SessionStore
//                                      keeps it). Models always come from the app's own
//                                      Application Support/Ears/Models, as AppModel loads them.
//   EARS_RETRANSCRIBE_MODEL_FOLDER     WhisperKit folder (default: the app's EarsModelFolder
//                                      setting, else the folder Ears downloads the model to)
//   EARS_RETRANSCRIBE_TIMEOUT_MINUTES  recovery timeout (default 240)
//   EARS_RETRANSCRIBE_REVISION         source revision copied into run.json
//   EARS_RETRANSCRIBE_LABEL            free-form label copied into run.json
//   EARS_RETRANSCRIBE_DIAGNOSTICS=1    start the test's AppModel with "Save local transcription
//                                      diagnostics" and "Retain all captured audio" on, so the
//                                      recovery writes <id>.diagnostics.json and
//                                      <id>.diarization.json. Set through the in-memory
//                                      registration domain only; no preferences file is written.
//   EARS_RETRANSCRIBE_STAGE=1          after a successful recovery, stage the replacement for the
//                                      saved session under <out>/stage (see below)
//   EARS_RETRANSCRIBE_STAGE_KEEP_NAMES comma-separated new speaker IDs that keep the pipeline's
//                                      name instead of being mapped (recorded in run.json)
//
// Staging (EARS_RETRANSCRIBE_STAGE=1) never touches the real library or synced folder:
//   * maps each new speaker to the name the user gave the old cluster, by word-time
//     overlap on the same track (share >= 0.9, names unique). The sole microphone
//     voice has the fixed ID "me" in every automatic session, so a new "me" matched
//     with the old "me" takes the saved session's name for it, which the user may have
//     renamed, or the pipeline's "Me" when the saved session had none. Old microphone
//     words without a speaker, read as Me or Unknown Speaker, count as "me" when the
//     saved session treated the microphone as the user alone (Call mode, or one voice
//     found there). A new "me" needs the same share, so one that merged several named
//     microphone voices is staged only when one of them has it, under that name;
//     if any speaker cannot be mapped, nothing is staged;
//   * builds the replacement TranscriptSession: the recovery's segments, speaker analysis
//     and echo record under the original's id, title, startedAt and endedAt; mapped
//     speakerNames; userEdits = TranscriptFormatter.format; and the original's post-call
//     coaching, applied call context, speaker count and microphone start delay, which
//     transcription does not produce. It is automatic, as every recording by this build
//     is, so a legacy Call or In person session changes topology (reported in run.json).
//     It is saved with a SessionStore rooted at <out>/stage/library, plus the diagnostics
//     the recovery wrote, re-saved under the original id;
//   * writes the synced Markdown copy with TranscriptFolderSync into <out>/stage/drive,
//     passing the app's remembered filenames exactly as AppModel.syncTranscriptCopy does;
//   * re-opens the staged library with a fresh SessionStore and verifies it.
// <out>/stage must not exist before the run.
//
// Safety: the saved files are only ever read, the tracks by FileManager.copyItem and the
// session JSON once into memory; every app call sees the copies inside a fresh
// SessionStore under the output directory, because completeRecovery and retention move
// or delete recovery audio. Their size and modification date are checked afterwards.
// The output directory may not sit inside the Ears library, the session's folder, this
// checkout, iCloud Drive (~/Library/Mobile Documents), ~/Library/CloudStorage, a Google
// Drive folder or /Volumes/GoogleDrive* volume, the app's synced transcript folder, any
// "Ears transcripts" folder, or a folder a File Provider syncs, which covers Desktop and
// Documents when they sync to iCloud. It is checked before it is created and again after.
// Capture and coaching are refused, and folder sync must be off in this process. The
// app's preferences (com.jonathan.ears) are only read.

private let appPreferencesDomain = "com.jonathan.ears"
private let minimumNameShare = 0.9
private let unassignedBucket = "(unassigned)"

/// Either variable opts in; the test then requires both, so a half-configured run
/// fails with a message instead of being skipped.
private let retranscriptionRequested = ["EARS_RETRANSCRIBE_SESSION", "EARS_RETRANSCRIBE_OUT"]
    .contains { ProcessInfo.processInfo.environment[$0] != nil }

private enum RetranscriptionError: LocalizedError {
    case unsafeOutput(String)
    case missingInput(String)
    case recoveryDidNotStart(String)
    case recoveryTimedOut(Double)
    case recoveryFailed(String)
    case stagingFailed(String)

    var errorDescription: String? {
        switch self {
        case let .unsafeOutput(message): "Unsafe output location: \(message)"
        case let .missingInput(message): "Missing input: \(message)"
        case let .recoveryDidNotStart(message): "Recovery did not start: \(message)"
        case let .recoveryTimedOut(minutes): "Recovery did not finish within \(minutes) minutes"
        case let .recoveryFailed(message): "Recovery failed: \(message)"
        case let .stagingFailed(message): "Staging failed: \(message)"
        }
    }
}

/// Stands in for audio capture so a stray Option-Command-R in this process can never
/// open the microphone or system audio.
private final class RefusingAudioCapture: AudioCapturing, @unchecked Sendable {
    private let lock = NSLock()
    private var starts = 0
    var startCount: Int { lock.withLock { starts } }

    func start(
        microphoneURL: URL,
        systemURL: URL,
        handler: @escaping @Sendable (AudioChunk) -> Void,
        failureHandler: @escaping @Sendable (String) -> Void,
        eventHandler: @escaping @Sendable (AudioCaptureDiagnosticEvent) -> Void
    ) async throws {
        lock.withLock { starts += 1 }
        throw RetranscriptionError.recoveryFailed("capture is disabled in the re-transcription tool")
    }

    func stop() async throws {}

    // Nothing is captured, so there is no measured microphone start delay.
    var microphoneStartDelay: TimeInterval? { nil }
}

/// Coaching must stay off; any request is counted and refused.
private final class RefusingCoachingProvider: CoachingProviding, @unchecked Sendable {
    private let lock = NSLock()
    private var requests = 0
    var requestCount: Int { lock.withLock { requests } }

    private func refuse() throws -> Never {
        lock.withLock { requests += 1 }
        throw RetranscriptionError.recoveryFailed("coaching is disabled in the re-transcription tool")
    }

    func live(_ request: LiveCoachingRequest) async throws -> LiveCoachingResponse { try refuse() }
    func postCall(_ request: PostCallCoachingRequest) async throws -> PostCallCoachingResponse { try refuse() }
    func synthesizePostCall(_ request: PostCallSynthesisRequest) async throws -> PostCallCoachingResponse { try refuse() }
}

private final class FactoryCallCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var calls = 0
    var count: Int { lock.withLock { calls } }
    func increment() { lock.withLock { calls += 1 } }
}

private struct FileFingerprint: Codable, Equatable {
    var path: String
    var size: Int
    var modified: Double

    init(_ url: URL) throws {
        let values = try url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey, .isRegularFileKey])
        guard values.isRegularFile == true else {
            throw RetranscriptionError.missingInput("\(url.path) is not a regular file")
        }
        path = url.path
        size = values.fileSize ?? -1
        modified = values.contentModificationDate?.timeIntervalSince1970 ?? 0
    }
}

private struct TrackReport: Codable {
    var source: String
    var original: FileFingerprint
    var copyPath: String
    var durationSeconds: Double
    var sampleRate: Double
    var channels: Int
}

/// A stretch of the saved transcript with no counterpart in the recovery.
private struct SavedPassage: Codable, Equatable {
    var source: String
    var startOffset: Double
    var endOffset: Double
    var speakerID: String?
    /// The name the saved session gave the speaker, if any.
    var speakerName: String?
    var wordCount: Int
    var text: String
}

private struct RetranscriptionRun: Codable {
    var revision: String
    var label: String?
    var tool: String
    var pipeline: String
    var result: String
    var appState: String
    var statusMessage: String
    var finalizationWarning: String?
    var backgroundFinalizationError: String?
    var libraryError: String?
    var sessionID: String
    var originalSessionID: String
    var originalSessionFile: String
    var originalStartedAt: Double
    var originalEndedAt: Double?
    var savedStartedAt: Double
    var savedEndedAt: Double?
    var captureTopology: String
    /// The original's microphone start delay, which the recovery record carried to
    /// the echo filter; nil for a session saved before the delay was recorded.
    var microphoneStartDelay: Double?
    var preferredDiarizationEngine: String
    var sessionDiarizationEngine: String?
    var sortformerModelsInstalled: Bool
    var vbxModelsInstalled: Bool
    var whisperModelFolder: String
    var modelRoot: String
    var diagnosticsEnabled: Bool
    var retainAllCapturedAudio: Bool
    var transcriptSyncFolderPath: String?
    var coachingMode: String
    var coachingProviderFactoryCalls: Int
    var coachingProviderRequests: Int
    var captureStartCalls: Int
    var googleAccountState: String
    var tracks: [TrackReport]
    var retainedAudioAfterRecovery: [String]
    var outputDirectory: String
    var workDirectory: String
    var storeRoot: String
    var runStartedAt: String
    var runFinishedAt: String
    var timings: [String: Double]
    var segmentCount: Int
    var segmentsBySource: [String: Int]
    var lowConfidenceSegments: Int
    var wordCount: Int
    var transcriptLineCount: Int
    var transcriptCharacterCount: Int
    var userEditsMatchFormattedTranscript: Bool
    var speakerIDsBySource: [String: [String]]
    var unassignedSegmentsBySource: [String: Int]
    var speakerNameCount: Int
    /// Saved text the recovery has no counterpart for (savedTextOutsideRecovery):
    /// live text the original finalization kept, which a recovery cannot produce, and
    /// saved text the current build no longer produces. A staged replacement drops it.
    var savedTextOutsideRecovery: [SavedPassage]
    var savedWordsOutsideRecovery: Int
    var savedSecondsOutsideRecovery: Double
    /// EARS_RETRANSCRIBE_DIAGNOSTICS: the test's AppModel started with both settings on.
    var matchedAppDiagnosticSettings: Bool
    /// What the user's app has set (read only from com.jonathan.ears), for comparison.
    var appDiagnosticsEnabled: Bool?
    var appRetainAllCapturedAudio: Bool?
    var stage: StageReport?
}

// MARK: - Staging types

private struct SpeakerNameVote: Codable {
    var newSpeakerID: String
    var sources: [String]
    var pipelineName: String
    /// "overlap" (mapped from the old session), "saved me" (the sole microphone voice,
    /// matched with the old "me", takes the saved session's name for it), "pipeline"
    /// (a new "me" matched with an old "me" the saved session had no name for keeps
    /// the pipeline's) or "pipeline (EARS_RETRANSCRIBE_STAGE_KEEP_NAMES)".
    var method: String
    var name: String?
    var winningOldSpeakerID: String?
    /// Winner's overlap seconds over all overlap seconds, unassigned old words included.
    var share: Double?
    var overlapSeconds: Double
    var newWordSeconds: Double
    /// Old speaker ID (or "(unassigned)") -> seconds of overlap with this speaker's words.
    var votesByOldSpeakerID: [String: Double]
    /// For "me" only: the saved session treated its microphone as the user alone (Call
    /// mode, or an automatic session that found one voice there), so "(unassigned)"
    /// counted with "me" for the winner and the share.
    var unassignedCountsAsMe: Bool?
}

private struct StagedFile: Codable {
    var path: String
    var isDirectory: Bool
    var size: Int?
}

private struct StageVerification: Codable {
    var decodesWithSessionStore: Bool
    var loadSessionsIDs: [String]
    var equalsStagedValue: Bool
    var idIsOriginal: Bool
    var titleIsOriginal: Bool
    var startedAtIsOriginal: Bool
    var endedAtIsOriginal: Bool
    var speakerNamesAreMapping: Bool
    /// Every staged name comes from a vote with at least minimumNameShare of its
    /// overlap, unless EARS_RETRANSCRIBE_STAGE_KEEP_NAMES lists the speaker.
    var namesHaveOverlapShare: Bool
    /// A new "me" matched with the old "me" has the saved session's name for it,
    /// unless EARS_RETRANSCRIBE_STAGE_KEEP_NAMES lists "me".
    var meSpeakerKeepsSavedName: Bool
    var userEditsMatchFormatter: Bool
    var textFileMatchesUserEdits: Bool
    var segmentsAreRecovery: Bool
    var engineIsRecovery: Bool
    var topologyIsRecovery: Bool
    var diarizationFlagsAreRecovery: Bool
    var speakerEchoIsRecovery: Bool
    /// Carried over from the original: transcription produces none of them.
    var coachingIsOriginal: Bool
    var appliedCallContextIsOriginal: Bool
    var expectedSpeakerCountIsOriginal: Bool
    /// The recovery ran with the original's microphone start delay, and the
    /// replacement keeps it for later re-analysis.
    var microphoneStartDelayIsOriginal: Bool
    /// Every speaker ID on a segment has a staged name.
    var everySegmentSpeakerIsNamed: Bool
    /// The staged library holds only <original id>.json and .txt, plus diagnostics.
    var libraryHoldsOnlyOriginalFiles: Bool
    var driveFileMatchesExporter: Bool
    var driveFilenameIsSyncStem: Bool
    /// The staged drive folder holds the one Markdown copy and nothing else.
    var driveFolderHoldsOnlyTheCopy: Bool
    /// The Markdown copy, rebuilt here from the original's title and dates and the
    /// staged userEdits rather than by the exporter, matches byte for byte.
    var driveDocumentIsOriginalHeaderAndUserEdits: Bool

    var allPassed: Bool {
        decodesWithSessionStore && equalsStagedValue && idIsOriginal && titleIsOriginal
            && startedAtIsOriginal && endedAtIsOriginal && speakerNamesAreMapping && namesHaveOverlapShare
            && meSpeakerKeepsSavedName
            && userEditsMatchFormatter && textFileMatchesUserEdits && segmentsAreRecovery
            && engineIsRecovery && topologyIsRecovery && diarizationFlagsAreRecovery
            && speakerEchoIsRecovery && coachingIsOriginal && appliedCallContextIsOriginal
            && expectedSpeakerCountIsOriginal && microphoneStartDelayIsOriginal
            && everySegmentSpeakerIsNamed && libraryHoldsOnlyOriginalFiles
            && driveFileMatchesExporter && driveFilenameIsSyncStem && driveFolderHoldsOnlyTheCopy
            && driveDocumentIsOriginalHeaderAndUserEdits
    }
}

private struct StageReport: Codable {
    var result: String = "failed"
    var failures: [String] = []
    var minimumShare: Double = minimumNameShare
    var originalSessionID: String
    var recoveredSessionID: String
    var originalTopology: String
    /// Set when the saved session was recorded in a legacy mode: the replacement is
    /// automatic, which builds from before that topology cannot decode.
    var topologyChange: String?
    var originalSpeakerNames: [String: String]
    var originalHadCoaching: Bool
    var originalHadAppliedCallContext: Bool
    var originalHadMicrophoneStartDelay: Bool
    /// Fields of the original the replacement keeps because transcription does not
    /// produce them (only those the original had).
    var carriedOver: [String] = []
    /// False means the saved transcript had hand edits beyond speaker names, which the
    /// replacement (formatter output) does not carry over.
    var originalUserEditsMatchedFormatter: Bool
    var mapping: [String: String] = [:]
    var votes: [SpeakerNameVote] = []
    var stageDirectory: String
    var libraryRoot: String
    var libraryFiles: [StagedFile] = []
    /// Diagnostic kind -> staged file name, or why it was not produced.
    var diagnostics: [String: String] = [:]
    /// Staged diagnostic file is byte-identical to what the recovery wrote for its own id.
    var diagnosticsByteIdentical: [String: Bool] = [:]
    var retainedAudio: String = ""
    var driveFolder: String
    var driveFilename: String?
    var driveFiles: [StagedFile] = []
    /// EarsTranscriptSyncFilenames[original id] in the app's preferences (read only).
    var appSyncFilenameForOriginal: String?
    var driveFilenameMatchesAppRecord: Bool?
    /// Whether the app's synced transcript folder already holds a file with the staged
    /// name, which copying the staged file replaces; nil when no folder is set. Checked
    /// by name only; the folder's files are never opened.
    var appSyncFolderHasStagedFilename: Bool?
    var reservedFilenameCount: Int = 0
    var verification: StageVerification?
}

// MARK: - Recovery input

/// The saved session, decoded from its bytes as SessionStore decodes it. Every value
/// the tool takes from the original comes from this one decode: the recovery record's
/// start time and microphone start delay, the times in run.json, and what staging
/// compares with. JSONSerialization must not be used for any of them: it returns some
/// long numbers as NSDecimalNumber, whose Double can be one unit in the last place
/// away from the value JSONDecoder reads, and staging would then find the delay
/// changed. A value of the wrong type fails the decode instead of being dropped.
private func decodeSavedSession(_ data: Data, id: UUID) throws -> TranscriptSession {
    let decoder = JSONDecoder()
    decoder.dateDecodingStrategy = .secondsSince1970
    let session: TranscriptSession
    do {
        session = try decoder.decode(TranscriptSession.self, from: data)
    } catch {
        throw RetranscriptionError.missingInput("the saved session does not decode: \(error)")
    }
    guard session.id == id else {
        throw RetranscriptionError.missingInput("the saved session file holds \(session.id), not \(id)")
    }
    return session
}

/// The session a new automatic recording writes into its recovery record, for the
/// copied tracks. Like a real recording's record after its first checkpoint, it
/// carries the microphone start delay the capture measured, here the original's:
/// AppModel.recover hands this session to the echo filter, which uses the delay to
/// tell speaker echo from the remote side playing the user's own voice back. A
/// session saved before the delay was recorded has none.
private func recoverySession(id: UUID, original: TranscriptSession) -> TranscriptSession {
    TranscriptSession(
        id: id,
        startedAt: original.startedAt,
        status: .recording,
        captureTopology: .automatic,
        microphoneStartDelay: original.microphoneStartDelay
    )
}

// MARK: - Staging helpers

private struct WordSpan {
    let start: Double
    let end: Double
    let speakerID: String?
}

private func wordSpans(in session: TranscriptSession, source: AudioSource) -> [WordSpan] {
    session.segments
        .filter { $0.source == source }
        .flatMap { segment in
            segment.words.compactMap { word in
                word.endOffset > word.startOffset
                    ? WordSpan(start: word.startOffset, end: word.endOffset, speakerID: segment.speakerAssignment?.speakerID)
                    : nil
            }
        }
        .sorted { $0.start < $1.start }
}

/// New speaker ID -> old speaker ID (or "(unassigned)") -> seconds of word overlap.
private func overlapVotes(new newSpans: [WordSpan], old oldSpans: [WordSpan]) -> [String: [String: Double]] {
    let longestOld = oldSpans.map { $0.end - $0.start }.max() ?? 0
    var votes: [String: [String: Double]] = [:]
    for span in newSpans {
        guard let speakerID = span.speakerID else { continue }
        // Old words starting before this bound end before this word starts.
        let bound = span.start - longestOld
        var low = 0
        var high = oldSpans.count
        while low < high {
            let middle = (low + high) / 2
            if oldSpans[middle].start < bound { low = middle + 1 } else { high = middle }
        }
        var index = low
        while index < oldSpans.count, oldSpans[index].start < span.end {
            let old = oldSpans[index]
            let overlap = min(span.end, old.end) - max(span.start, old.start)
            if overlap > 0 {
                votes[speakerID, default: [:]][old.speakerID ?? unassignedBucket, default: 0] += overlap
            }
            index += 1
        }
    }
    return votes
}

/// Saved text the recovery has no counterpart for: the fragments of the saved segments
/// that finalization's own stitching rule (TranscriptReconciler) would keep next to the
/// recovered segments, as it keeps live text next to the whole-file pass. A recovery
/// runs only the whole-file pass, so live text the original finalization kept where
/// its whole-file pass left a gap lands here, and so does saved text the current build
/// no longer produces, such as removed speaker echo or a dropped hallucination. The
/// replacement staging builds has none of it.
private func savedTextOutsideRecovery(original: TranscriptSession, recovered: TranscriptSession) -> [SavedPassage] {
    let recoveredIDs = Set(recovered.segments.map(\.id))
    return TranscriptReconciler()
        .reconcile(stabilized: original.segments, authoritative: recovered.segments)
        .filter { !recoveredIDs.contains($0.id) }
        .map { fragment in
            let speakerID = fragment.speakerAssignment?.speakerID
            return SavedPassage(
                source: fragment.source.rawValue,
                startOffset: fragment.startOffset,
                endOffset: fragment.endOffset,
                speakerID: speakerID,
                speakerName: speakerID.flatMap { original.speakerNames[$0] },
                wordCount: fragment.text.split(whereSeparator: \.isWhitespace).count,
                text: fragment.text
            )
        }
}

private func listTree(_ root: URL) -> [StagedFile] {
    let paths = (try? FileManager.default.subpathsOfDirectory(atPath: root.path)) ?? []
    return paths.sorted().map { path in
        let url = root.appendingPathComponent(path)
        let values = try? url.resourceValues(forKeys: [.isDirectoryKey, .fileSizeKey])
        let isDirectory = values?.isDirectory ?? false
        return StagedFile(path: isDirectory ? path + "/" : path, isDirectory: isDirectory, size: isDirectory ? nil : values?.fileSize)
    }
}

private func appPreference(_ key: String) -> Any? {
    CFPreferencesCopyAppValue(key as CFString, appPreferencesDomain as CFString)
}

/// The app's EarsTranscriptSyncFilenames, decoded as AppModel.decodeTranscriptSyncFilenames does.
private func appTranscriptSyncFilenames() -> [UUID: String] {
    guard let stored = appPreference("EarsTranscriptSyncFilenames") as? [String: Any] else { return [:] }
    return stored.reduce(into: [:]) { result, entry in
        guard let id = UUID(uuidString: entry.key), let name = entry.value as? String else { return }
        result[id] = name
    }
}

/// The saved session with the recovery's transcript: the recovery's segments, speaker
/// analysis, engine, topology and echo record under the original's id, title and dates,
/// with `speakerNames` and text regenerated from them. What the user or the original
/// capture gave the session and transcription does not produce is carried over from
/// the original: post-call coaching (live suggestions included), the applied call
/// context, the in-person speaker count, and the microphone start delay, which the
/// recovery also ran with.
private func replacementSession(
    recovered: TranscriptSession,
    original: TranscriptSession,
    speakerNames: [String: String]
) -> TranscriptSession {
    var replacement = TranscriptSession(
        id: original.id,
        title: original.title,
        startedAt: original.startedAt,
        endedAt: original.endedAt,
        status: recovered.status,
        segments: recovered.segments,
        speakerNames: speakerNames,
        diarizationEnabled: recovered.diarizationEnabled,
        diarizationEngine: recovered.diarizationEngine,
        captureTopology: recovered.captureTopology,
        expectedSpeakerCount: original.expectedSpeakerCount,
        appliedCallContext: original.appliedCallContext,
        coaching: original.coaching,
        microphoneStartDelay: recovered.microphoneStartDelay,
        speakerEcho: recovered.speakerEcho
    )
    replacement.userEdits = TranscriptFormatter.format(replacement)
    return replacement
}

/// Maps names, builds the replacement, saves it into a staging SessionStore, writes the
/// Drive copy with the app's folder-sync writer, and verifies what landed. Never throws:
/// every problem is recorded in the report, and nothing is written once mapping fails.
/// `rememberedFilenames` is the app's EarsTranscriptSyncFilenames.
private func stageReplacement(
    recovered: TranscriptSession,
    original: TranscriptSession,
    recoveryStore: SessionStore,
    stageDirectory: URL,
    keepPipelineNames: Set<String>,
    appSyncFolder: URL?,
    rememberedFilenames remembered: [UUID: String]
) async -> StageReport {
    let libraryRoot = stageDirectory.appendingPathComponent("library", isDirectory: true)
    let driveFolder = stageDirectory.appendingPathComponent("drive", isDirectory: true)
    var report = StageReport(
        originalSessionID: original.id.uuidString,
        recoveredSessionID: recovered.id.uuidString,
        originalTopology: original.captureTopology.rawValue,
        topologyChange: original.captureTopology == recovered.captureTopology
            ? nil
            : "the saved session is \(original.captureTopology.rawValue); the replacement is \(recovered.captureTopology.rawValue), as every recording by this build is, and builds from before the automatic topology skip it in History",
        originalSpeakerNames: original.speakerNames,
        originalHadCoaching: original.coaching != nil,
        originalHadAppliedCallContext: original.appliedCallContext != nil,
        originalHadMicrophoneStartDelay: original.microphoneStartDelay != nil,
        originalUserEditsMatchedFormatter: original.userEdits.map { $0 == TranscriptFormatter.format(original) } ?? true,
        stageDirectory: stageDirectory.path,
        libraryRoot: libraryRoot.path,
        driveFolder: driveFolder.path
    )

    // MARK: 1. Name mapping

    var votesBySource: [AudioSource: [String: [String: Double]]] = [:]
    var newSecondsBySpeaker: [String: Double] = [:]
    for source in AudioSource.allCases {
        let newSpans = wordSpans(in: recovered, source: source)
        votesBySource[source] = overlapVotes(new: newSpans, old: wordSpans(in: original, source: source))
        for span in newSpans {
            if let speakerID = span.speakerID { newSecondsBySpeaker[speakerID, default: 0] += span.end - span.start }
        }
    }
    let newSpeakerIDs = Set(recovered.segments.compactMap { $0.speakerAssignment?.speakerID })
        .union(recovered.speakerNames.keys)
    // Call mode, or an automatic session whose microphone carried one voice: the
    // saved transcript labelled microphone lines without a speaker Me.
    let savedMicrophoneIsTheUser = TranscriptFormatter.microphoneFallbackLabel(for: original) == AudioSource.me.displayName
    var mapping: [String: String] = [:]
    for speakerID in newSpeakerIDs.sorted() {
        let sources = Set(recovered.segments.filter { $0.speakerAssignment?.speakerID == speakerID }.map(\.source))
        let pipelineName = recovered.speakerNames[speakerID] ?? TranscriptFormatter.defaultSpeakerName(for: speakerID)
        var buckets: [String: Double] = [:]
        for source in sources {
            for (bucket, seconds) in votesBySource[source]?[speakerID] ?? [:] { buckets[bucket, default: 0] += seconds }
        }
        let total = buckets.values.reduce(0, +)
        // A saved session that treated its microphone as the user alone showed its
        // microphone words without a speaker as Me, or as Unknown Speaker where
        // speaker analysis left them unknown; all of them count for a new "me".
        var ranked = buckets
        var unassignedCountsAsMe: Bool?
        if speakerID == SpeakerIDRegistry.meSpeakerID {
            unassignedCountsAsMe = savedMicrophoneIsTheUser
            if savedMicrophoneIsTheUser, let unassigned = ranked.removeValue(forKey: unassignedBucket) {
                ranked[SpeakerIDRegistry.meSpeakerID, default: 0] += unassigned
            }
        }
        let winner = ranked.max { lhs, rhs in lhs.value == rhs.value ? lhs.key > rhs.key : lhs.value < rhs.value }
        var vote = SpeakerNameVote(
            newSpeakerID: speakerID,
            sources: sources.map(\.rawValue).sorted(),
            pipelineName: pipelineName,
            method: "overlap",
            winningOldSpeakerID: winner?.key,
            share: winner.map { total > 0 ? $0.value / total : 0 },
            overlapSeconds: total,
            newWordSeconds: newSecondsBySpeaker[speakerID] ?? 0,
            votesByOldSpeakerID: buckets,
            unassignedCountsAsMe: unassignedCountsAsMe
        )
        if keepPipelineNames.contains(speakerID) {
            vote.method = "pipeline (EARS_RETRANSCRIBE_STAGE_KEEP_NAMES)"
            vote.name = pipelineName
            mapping[speakerID] = pipelineName
        } else if let winner, total > 0 {
            let share = winner.value / total
            if speakerID == SpeakerIDRegistry.meSpeakerID, winner.key == SpeakerIDRegistry.meSpeakerID {
                // The same fixed ID names the sole microphone voice in both sessions,
                // and the user may have renamed it. It still needs the share: a new
                // "me" that merged several old microphone voices would otherwise
                // label the others' lines as the user.
                let savedName = original.speakerNames[speakerID]
                vote.method = savedName == nil ? "pipeline" : "saved me"
                vote.name = savedName ?? pipelineName
                mapping[speakerID] = savedName ?? pipelineName
                if share < minimumNameShare {
                    report.failures.append("\(speakerID) -> \(winner.key): share \(share) is below \(minimumNameShare)")
                }
            } else if winner.key == unassignedBucket {
                report.failures.append("\(speakerID): most overlap is with unassigned old words (share \(share))")
            } else if let oldName = original.speakerNames[winner.key] {
                vote.name = oldName
                mapping[speakerID] = oldName
                if share < minimumNameShare {
                    report.failures.append("\(speakerID) -> \(winner.key): share \(share) is below \(minimumNameShare)")
                }
            } else {
                report.failures.append("\(speakerID) -> \(winner.key): the old cluster has no user-given name")
            }
        } else {
            report.failures.append("\(speakerID): no word overlap with the original session on \(vote.sources)")
        }
        report.votes.append(vote)
    }
    let byName = Dictionary(grouping: mapping, by: { $0.value.lowercased() })
    for (_, holders) in byName where holders.count > 1 {
        report.failures.append("\(holders.map(\.key).sorted()) all map to the name \(holders[0].value)")
    }
    for (speakerID, name) in mapping where SessionStore.isReservedSpeakerName(name, for: speakerID) {
        report.failures.append("\(speakerID): \(name) is reserved for the microphone speaker")
    }
    report.mapping = mapping
    guard report.failures.isEmpty else { return report }

    do {
        // MARK: 2. Replacement session, saved by the app's SessionStore

        let replacement = replacementSession(recovered: recovered, original: original, speakerNames: mapping)
        report.carriedOver = [
            original.coaching.map { _ in "coaching" },
            original.appliedCallContext.map { _ in "appliedCallContext" },
            original.expectedSpeakerCount.map { _ in "expectedSpeakerCount" },
            original.microphoneStartDelay.map { _ in "microphoneStartDelay" },
        ].compactMap { $0 }
        let editedText = replacement.userEdits ?? TranscriptFormatter.format(replacement)

        let stageStore = SessionStore(baseURL: libraryRoot)
        try await stageStore.save(replacement)

        // Diagnostics the recovery wrote for its own id, re-saved for the original id.
        let recoverySessions = await recoveryStore.sessionsURL
        let stageSessions = await stageStore.sessionsURL
        func compareBytes(_ suffix: String) -> Bool {
            let recoveryFile = recoverySessions.appendingPathComponent("\(recovered.id.uuidString).\(suffix)")
            let stagedFile = stageSessions.appendingPathComponent("\(original.id.uuidString).\(suffix)")
            return (try? Data(contentsOf: recoveryFile)) == (try? Data(contentsOf: stagedFile))
        }
        if let diarization = try await recoveryStore.diarizationDiagnostics(for: recovered.id) {
            try await stageStore.saveDiarizationDiagnostics(diarization, for: original.id)
            report.diagnostics["diarization"] = "\(original.id.uuidString).diarization.json"
            report.diagnosticsByteIdentical["diarization"] = compareBytes("diarization.json")
        } else {
            report.diagnostics["diarization"] = "not produced: the recovery wrote no \(recovered.id.uuidString).diarization.json (Retain all captured audio is off in the test's AppModel; set EARS_RETRANSCRIBE_DIAGNOSTICS=1)"
        }
        if let segments = try await recoveryStore.diagnostics(for: recovered.id) {
            try await stageStore.saveDiagnostics(segments, for: original.id)
            report.diagnostics["transcription"] = "\(original.id.uuidString).diagnostics.json"
            report.diagnosticsByteIdentical["transcription"] = compareBytes("diagnostics.json")
        } else {
            report.diagnostics["transcription"] = "not produced: the recovery wrote no \(recovered.id.uuidString).diagnostics.json (Save local transcription diagnostics is off in the test's AppModel; set EARS_RETRANSCRIBE_DIAGNOSTICS=1)"
        }
        if let capture = try await recoveryStore.captureDiagnostics(for: recovered.id) {
            try await stageStore.saveCaptureDiagnostics(capture, for: original.id)
            report.diagnostics["capture"] = "\(original.id.uuidString).capture-diagnostics.json"
            report.diagnosticsByteIdentical["capture"] = compareBytes("capture-diagnostics.json")
        } else {
            report.diagnostics["capture"] = "not produced: a recovery records no capture events; the library's existing \(original.id.uuidString).capture-diagnostics.json describes the original capture"
        }
        let retainedCopies = [
            await recoveryStore.retainedMicrophoneAudioURL(for: recovered.id),
            await recoveryStore.retainedSystemAudioURL(for: recovered.id),
        ].filter { FileManager.default.fileExists(atPath: $0.path) }
        report.retainedAudio = retainedCopies.isEmpty
            ? "not staged: the recovery retained no audio in its throwaway store; the library keeps the original's .microphone.caf and .diarization.caf, which were the inputs"
            : "not staged: the recovery retained \(retainedCopies.map(\.lastPathComponent)) in its throwaway store, which are copies of the original's .microphone.caf and .diarization.caf already in the library"

        // MARK: 3. Drive copy, written exactly as AppModel.syncTranscriptCopy writes it

        try FileManager.default.createDirectory(at: driveFolder, withIntermediateDirectories: true)
        let reserved = Set(remembered.filter { $0.key != original.id }.values)
        report.appSyncFilenameForOriginal = remembered[original.id]
        report.reservedFilenameCount = reserved.count
        let written = try TranscriptFolderSync().write(
            session: replacement,
            editedText: editedText,
            to: driveFolder,
            previousFilename: remembered[original.id],
            reservedFilenames: reserved
        )
        report.driveFilename = written.filename
        report.driveFilenameMatchesAppRecord = remembered[original.id].map { $0 == written.filename }
        report.appSyncFolderHasStagedFilename = appSyncFolder.map {
            FileManager.default.fileExists(atPath: $0.appendingPathComponent(written.filename).path)
        }

        // MARK: 4. Verify with a fresh store

        let verifyStore = SessionStore(baseURL: libraryRoot)
        let decoded = try await verifyStore.session(id: original.id)
        let loaded = try await verifyStore.loadSessions()
        let textFile = stageSessions.appendingPathComponent("\(original.id.uuidString).txt")
        let driveData = try Data(contentsOf: written.url)
        let exported = try DefaultTranscriptExporter().makePayload(format: .markdown, session: replacement, editedText: editedText)
        let libraryFiles = listTree(libraryRoot)
        let driveFiles = listTree(driveFolder)
        let stem = original.id.uuidString
        let requiredFiles: Set<String> = ["Sessions/\(stem).json", "Sessions/\(stem).txt"]
        let optionalFiles: Set<String> = [
            "Sessions/\(stem).diarization.json",
            "Sessions/\(stem).diagnostics.json",
            "Sessions/\(stem).capture-diagnostics.json",
        ]
        let stagedLibraryFiles = Set(libraryFiles.filter { !$0.isDirectory }.map(\.path))
        let originalTitle = original.title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        var expectedHeader = "# \(originalTitle.isEmpty ? "Session" : originalTitle)\n\n- Started: \(iso(original.startedAt))\n"
        if let endedAt = original.endedAt { expectedHeader += "- Ended: \(iso(endedAt))\n" }
        let segmentSpeakerIDs = Set(decoded?.segments.compactMap { $0.speakerAssignment?.speakerID } ?? [])
        let meVote = report.votes.first { $0.newSpeakerID == SpeakerIDRegistry.meSpeakerID }
        report.verification = StageVerification(
            decodesWithSessionStore: decoded != nil,
            loadSessionsIDs: loaded.map(\.id.uuidString),
            equalsStagedValue: decoded == replacement,
            idIsOriginal: decoded?.id == original.id,
            titleIsOriginal: decoded?.title == original.title,
            startedAtIsOriginal: decoded?.startedAt == original.startedAt,
            endedAtIsOriginal: decoded?.endedAt == original.endedAt,
            speakerNamesAreMapping: decoded?.speakerNames == mapping,
            namesHaveOverlapShare: report.votes.allSatisfy { vote in
                keepPipelineNames.contains(vote.newSpeakerID) || (vote.share ?? 0) >= minimumNameShare
            },
            meSpeakerKeepsSavedName: keepPipelineNames.contains(SpeakerIDRegistry.meSpeakerID)
                || meVote?.winningOldSpeakerID != SpeakerIDRegistry.meSpeakerID
                || original.speakerNames[SpeakerIDRegistry.meSpeakerID] == nil
                || decoded?.speakerNames[SpeakerIDRegistry.meSpeakerID] == original.speakerNames[SpeakerIDRegistry.meSpeakerID],
            userEditsMatchFormatter: decoded.map { $0.userEdits == TranscriptFormatter.format($0) } ?? false,
            textFileMatchesUserEdits: (try? String(contentsOf: textFile, encoding: .utf8)) == decoded?.userEdits,
            segmentsAreRecovery: decoded?.segments == recovered.segments,
            engineIsRecovery: decoded?.diarizationEngine == recovered.diarizationEngine,
            topologyIsRecovery: decoded?.captureTopology == recovered.captureTopology,
            diarizationFlagsAreRecovery: decoded?.diarizationEnabled == recovered.diarizationEnabled
                && decoded?.status == recovered.status,
            speakerEchoIsRecovery: decoded?.speakerEcho == recovered.speakerEcho,
            coachingIsOriginal: decoded?.coaching == original.coaching,
            appliedCallContextIsOriginal: decoded?.appliedCallContext == original.appliedCallContext,
            expectedSpeakerCountIsOriginal: decoded?.expectedSpeakerCount == original.expectedSpeakerCount,
            microphoneStartDelayIsOriginal: recovered.microphoneStartDelay == original.microphoneStartDelay
                && decoded?.microphoneStartDelay == original.microphoneStartDelay,
            everySegmentSpeakerIsNamed: decoded.map { segmentSpeakerIDs.isSubset(of: $0.speakerNames.keys) } ?? false,
            libraryHoldsOnlyOriginalFiles: requiredFiles.isSubset(of: stagedLibraryFiles)
                && stagedLibraryFiles.isSubset(of: requiredFiles.union(optionalFiles)),
            driveFileMatchesExporter: driveData == exported.data,
            driveFilenameIsSyncStem: written.filename == TranscriptFilename.syncStem(for: replacement) + ".md",
            driveFolderHoldsOnlyTheCopy: driveFiles.map(\.path) == [written.filename],
            driveDocumentIsOriginalHeaderAndUserEdits: driveData
                == Data((expectedHeader + "\n## Transcript\n\n" + (decoded?.userEdits ?? "")).utf8)
        )
        report.libraryFiles = libraryFiles
        report.driveFiles = driveFiles
        if loaded.map(\.id) != [original.id] {
            report.failures.append("the staged library loads \(loaded.count) sessions, expected only \(original.id.uuidString)")
        }
        if report.verification?.allPassed != true {
            report.failures.append("verification failed; see stage.verification")
        }
    } catch {
        report.failures.append(error.localizedDescription)
        report.libraryFiles = listTree(libraryRoot)
        report.driveFiles = listTree(driveFolder)
    }
    report.result = report.failures.isEmpty ? "staged" : "failed"
    return report
}

/// Canonical path with symlinks resolved (so /tmp and /private/tmp compare equal),
/// also for a path whose last components do not exist yet.
private func resolvedPath(_ url: URL) -> String {
    var existing = url.standardizedFileURL
    var missing: [String] = []
    while !FileManager.default.fileExists(atPath: existing.path), existing.path != "/" {
        missing.insert(existing.lastPathComponent, at: 0)
        existing.deleteLastPathComponent()
    }
    guard let real = realpath(existing.path, nil) else { return url.standardizedFileURL.path }
    defer { free(real) }
    return missing.reduce(String(cString: real)) { ($0 as NSString).appendingPathComponent($1) }
}

private func isInside(_ path: String, _ root: String) -> Bool {
    path == root || path.hasPrefix(root.hasSuffix("/") ? root : root + "/")
}

/// Set on the root of every folder a File Provider syncs: iCloud Drive, Desktop and
/// Documents when they sync to iCloud, and each ~/Library/CloudStorage account.
private let fileProviderDomainAttribute = "com.apple.file-provider-domain-id"

/// Folders under `home` that sync to a cloud service wherever they are.
private func syncedRoots(home: URL) -> [URL] {
    [
        home.appendingPathComponent("Library/CloudStorage", isDirectory: true),
        home.appendingPathComponent("Library/Mobile Documents", isDirectory: true),
        home.appendingPathComponent("Google Drive", isDirectory: true),
        home.appendingPathComponent("My Drive", isDirectory: true),
    ]
}

/// Why `url` may not hold the tool's output, or nil when it may. `forbiddenRoots` are
/// resolved paths. The path, resolved, is also refused on a Google Drive volume, in an
/// "Ears transcripts" folder, or when it or an existing ancestor carries
/// `syncAttribute`. The attribute is only read.
private func unsafeOutputReason(
    _ url: URL,
    forbiddenRoots: [String],
    syncAttribute: String = fileProviderDomainAttribute
) -> String? {
    let path = resolvedPath(url)
    for root in forbiddenRoots where isInside(path, root) {
        return "\(path) is inside \(root)"
    }
    let components = (path as NSString).pathComponents
    // Google Drive for desktop mounted each account as /Volumes/GoogleDrive or
    // /Volumes/GoogleDrive-<id> before it moved to ~/Library/CloudStorage.
    if components.count > 2, components[1] == "Volumes", components[2].hasPrefix("GoogleDrive") {
        return "\(path) is on a Google Drive volume"
    }
    if url.standardizedFileURL.pathComponents.contains("Ears transcripts") || components.contains("Ears transcripts") {
        return "\(path) is inside an \"Ears transcripts\" folder"
    }
    var ancestor = path
    while true {
        if getxattr(ancestor, syncAttribute, nil, 0, 0, 0) >= 0 {
            return "\(path) is inside \(ancestor), which a File Provider syncs (iCloud Drive or a cloud storage account)"
        }
        if ancestor == "/" || ancestor.isEmpty { return nil }
        ancestor = (ancestor as NSString).deletingLastPathComponent
    }
}

private func stateLabel(_ state: AppSessionState) -> String {
    switch state {
    case .idle: "idle"
    case .preparing: "preparing"
    case .recording: "recording"
    case .finalizing: "finalizing"
    case .ready: "ready"
    case let .permissionRequired(message): "permissionRequired: \(message)"
    case let .modelUnavailable(message): "modelUnavailable: \(message)"
    case let .failed(message): "failed: \(message)"
    }
}

private func iso(_ date: Date) -> String {
    ISO8601DateFormatter().string(from: date)
}

@Suite(.serialized)
struct SessionRetranscriptionTests {
    @MainActor
    @Test(.enabled(if: retranscriptionRequested))
    func retranscribeRetainedSessionThroughRecovery() async throws {
        let runStartedAt = Date()
        let clock = ContinuousClock()
        let runStart = clock.now
        var timings: [String: Double] = [:]
        func seconds(_ duration: Duration) -> Double {
            Double(duration.components.seconds) + Double(duration.components.attoseconds) / 1e18
        }
        func expandedPath(_ path: String) -> URL {
            URL(fileURLWithPath: NSString(string: path).expandingTildeInPath)
        }

        let environment = ProcessInfo.processInfo.environment
        let fileManager = FileManager.default
        let home = fileManager.homeDirectoryForCurrentUser
        // Where SessionStore and AppModel keep the app's data. Models always come from
        // here, as AppModel loads them; only the library a session UUID is looked up
        // in can be moved.
        let appRoot = fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Ears", isDirectory: true)
        let modelRoot = appRoot.appendingPathComponent("Models", isDirectory: true)
        let libraryRoot = environment["EARS_RETRANSCRIBE_LIBRARY"].map { expandedPath($0) } ?? appRoot

        // MARK: Inputs, located but not yet opened

        let sessionArgument = (environment["EARS_RETRANSCRIBE_SESSION"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !sessionArgument.isEmpty else {
            throw RetranscriptionError.missingInput(
                "EARS_RETRANSCRIBE_SESSION is not set. Set it to the UUID of a saved session in \(libraryRoot.path)/Sessions, or to the path of a saved <UUID>.json, whose .microphone.caf and .diarization.caf tracks were retained"
            )
        }
        let originalSessionJSON = UUID(uuidString: sessionArgument).map {
            libraryRoot.appendingPathComponent("Sessions/\($0.uuidString).json")
        } ?? expandedPath(sessionArgument)
        let stem = originalSessionJSON.deletingPathExtension().lastPathComponent
        guard originalSessionJSON.pathExtension == "json", let originalSessionID = UUID(uuidString: stem) else {
            throw RetranscriptionError.missingInput(
                "EARS_RETRANSCRIBE_SESSION=\(sessionArgument) is neither a session UUID nor the path of a saved <UUID>.json"
            )
        }
        let sessionsDirectory = originalSessionJSON.deletingLastPathComponent()
        let originalMicrophone = sessionsDirectory.appendingPathComponent("\(stem).microphone.caf")
        let originalSystem = sessionsDirectory.appendingPathComponent("\(stem).diarization.caf")
        for (url, description) in [
            (originalSessionJSON, "saved session"),
            (originalMicrophone, "retained microphone track"),
            (originalSystem, "retained system-audio track"),
        ] where !fileManager.fileExists(atPath: url.path) {
            throw RetranscriptionError.missingInput(
                url == originalSessionJSON
                    ? "no \(description) at \(url.path)"
                    : "no \(description) at \(url.path). Both tracks are kept only when the session was finalized with Retain all captured audio on"
            )
        }
        let appModelFolder = (appPreference("EarsModelFolder") as? String).flatMap { $0.isEmpty ? nil : $0 }
        let whisperFolder = (environment["EARS_RETRANSCRIBE_MODEL_FOLDER"] ?? appModelFolder).map { expandedPath($0) }
            ?? modelRoot.appendingPathComponent(
                "models/argmaxinc/whisperkit-coreml/openai_whisper-\(LocalTranscriptionService.modelName)",
                isDirectory: true
            )
        let timeoutMinutes = environment["EARS_RETRANSCRIBE_TIMEOUT_MINUTES"].flatMap(Double.init) ?? 240
        let stageEnabled = environment["EARS_RETRANSCRIBE_STAGE"] == "1"
        let matchAppDiagnostics = environment["EARS_RETRANSCRIBE_DIAGNOSTICS"] == "1"
        let keepPipelineNames = Set(
            (environment["EARS_RETRANSCRIBE_STAGE_KEEP_NAMES"] ?? "")
                .split(separator: ",")
                .map { $0.trimmingCharacters(in: .whitespaces) }
                .filter { !$0.isEmpty }
        )
        let appSyncFolder = (appPreference("EarsTranscriptSyncFolderPath") as? String)
            .flatMap { $0.isEmpty ? nil : URL(fileURLWithPath: $0, isDirectory: true) }

        // MARK: Output location, checked before anything is created

        let outputArgument = (environment["EARS_RETRANSCRIBE_OUT"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !outputArgument.isEmpty else {
            throw RetranscriptionError.missingInput(
                "EARS_RETRANSCRIBE_OUT is not set. Set it to a scratch directory outside the Ears library, this checkout and any synced folder"
            )
        }
        let outputDirectory = expandedPath(outputArgument)
        // This file sits at Tests/EarsTests/ in the checkout.
        let checkoutRoot = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let forbiddenRoots = ([appRoot, libraryRoot, sessionsDirectory, checkoutRoot]
            + syncedRoots(home: home)
            + (appSyncFolder.map { [$0] } ?? [])).map(resolvedPath)
        func refuseUnsafe(_ url: URL) throws {
            if let reason = unsafeOutputReason(url, forbiddenRoots: forbiddenRoots) {
                throw RetranscriptionError.unsafeOutput(reason)
            }
        }
        try refuseUnsafe(outputDirectory)
        let stageDirectory = outputDirectory.appendingPathComponent("stage", isDirectory: true)
        if stageEnabled, fileManager.fileExists(atPath: stageDirectory.path) {
            throw RetranscriptionError.unsafeOutput("\(stageDirectory.path) already exists; stage into a fresh output directory")
        }
        try fileManager.createDirectory(at: outputDirectory, withIntermediateDirectories: true)
        // Again now that every component exists and resolves.
        try refuseUnsafe(outputDirectory)
        let outputPath = resolvedPath(outputDirectory)
        if stageEnabled {
            try #require(isInside(resolvedPath(stageDirectory), outputPath))
            try refuseUnsafe(stageDirectory)
        }

        // MARK: Inputs (read only)

        let microphoneBefore = try FileFingerprint(originalMicrophone)
        let systemBefore = try FileFingerprint(originalSystem)
        let originalSessionBefore = try FileFingerprint(originalSessionJSON)

        // The original session is read into memory once and decoded as SessionStore
        // decodes it; no app code ever opens the file. The recovery record, run.json
        // and staging all take the original's values from this one decode.
        let originalData = try Data(contentsOf: originalSessionJSON)
        let originalSession = try decodeSavedSession(originalData, id: originalSessionID)
        let appDiagnosticsEnabled = appPreference("EarsDiagnosticsEnabled") as? Bool
        let appRetainAllCapturedAudio = appPreference("EarsDiarizationDebugAudioEnabled") as? Bool

        let runStamp = "\(Int(runStartedAt.timeIntervalSince1970))-\(UUID().uuidString.prefix(8))"
        let workDirectory = outputDirectory.appendingPathComponent("work-\(runStamp)", isDirectory: true)
        #expect(!fileManager.fileExists(atPath: workDirectory.path))
        try fileManager.createDirectory(at: workDirectory, withIntermediateDirectories: false)
        let storeRoot = workDirectory.appendingPathComponent("store", isDirectory: true)
        let templatesRoot = workDirectory.appendingPathComponent("templates", isDirectory: true)
        let store = SessionStore(baseURL: storeRoot)
        let storeSessionsURL = await store.sessionsURL
        let storeRecoveryURL = await store.recoveryURL
        for url in [storeSessionsURL, storeRecoveryURL] {
            try #require(isInside(resolvedPath(url), outputPath))
            try refuseUnsafe(url)
        }

        // MARK: Models (read only)

        #expect(fileManager.fileExists(atPath: whisperFolder.path), "WhisperKit folder is missing: \(whisperFolder.path)")
        let sortformerInstalled = ExperimentalSortformerDiarizationBackend.hasInstalledModels(
            in: modelRoot.appendingPathComponent("SortformerAB", isDirectory: true)
        )
        let vbxInstalled = LocalDiarizationService.modelsAreInstalled(in: modelRoot)
        #expect(
            AppModel.modelInstallState(
                whisperFolderExists: fileManager.fileExists(atPath: whisperFolder.path),
                diarizationInstalledFlag: true,
                vbxInstalled: vbxInstalled,
                sortformerInstalled: sortformerInstalled
            ) == .ready,
            "Whisper, VBx and Sortformer models must all be installed under \(modelRoot.path)"
        )

        // MARK: Model wired to the throwaway store

        let capture = RefusingAudioCapture()
        let coachingProvider = RefusingCoachingProvider()
        let coachingFactoryCalls = FactoryCallCounter()
        if matchAppDiagnostics {
            // Registration domain: in this process's memory only. AppModel reads these
            // as its initial values; its didSet (which would persist) never runs.
            UserDefaults.standard.register(defaults: [
                "EarsDiagnosticsEnabled": true,
                "EarsDiarizationDebugAudioEnabled": true,
            ])
        }
        let model = AppModel(
            sessionStore: store,
            contextTemplateStore: CallContextTemplateStore(baseURL: templatesRoot),
            automaticallyBootstrap: false,
            coachingProviderFactory: { _ in
                coachingFactoryCalls.increment()
                return coachingProvider
            },
            capture: capture,
            hasMicrophonePermission: { true }
        )
        // Transcript folder sync reads EarsTranscriptSyncFolderPath from this test
        // process's own defaults domain, never the app's; it must be unset.
        try #require(model.transcriptSyncFolderPath == nil, "transcript folder sync is configured in this process")
        try #require(
            model.preferredDiarizationEngine == .sortformerHybrid,
            "the default engine (Sortformer hybrid) must be in effect, found \(model.preferredDiarizationEngine)"
        )
        try #require(model.coachingMode == .disabled)
        try #require(model.recoveringSessionID == nil)
        if matchAppDiagnostics {
            try #require(
                model.diagnosticsEnabled && model.retainAllCapturedAudio,
                "EARS_RETRANSCRIBE_DIAGNOSTICS=1 but this process's persistent defaults turn a diagnostic setting off"
            )
        }
        model.modelFolder = whisperFolder

        // MARK: Copy the retained tracks into the store's recovery folder

        let sessionID = UUID()
        let session = recoverySession(id: sessionID, original: originalSession)
        let copyStart = clock.now
        let urls = try await store.audioURLs(for: sessionID)
        try #require(isInside(resolvedPath(urls.microphone), outputPath))
        try #require(isInside(resolvedPath(urls.system), outputPath))
        try fileManager.copyItem(at: originalMicrophone, to: urls.microphone)
        try fileManager.copyItem(at: originalSystem, to: urls.system)
        timings["copyAudio"] = seconds(clock.now - copyStart)
        var tracks: [TrackReport] = []
        for (source, original, copy) in [("microphone", microphoneBefore, urls.microphone), ("system", systemBefore, urls.system)] {
            let copied = try FileFingerprint(copy)
            #expect(copied.size == original.size, "\(source) copy size differs from the original")
            let file = try AVAudioFile(forReading: copy)
            tracks.append(TrackReport(
                source: source,
                original: original,
                copyPath: copy.path,
                durationSeconds: Double(file.length) / file.fileFormat.sampleRate,
                sampleRate: file.fileFormat.sampleRate,
                channels: Int(file.fileFormat.channelCount)
            ))
        }

        // The record a new automatic recording writes, marked as having heard sound, as
        // ingest() does on the first audible chunk, with the capture's start delay as
        // checkpointRecovery() adds it.
        let record = RecoveryRecord(
            session: session,
            microphoneAudioPath: urls.microphone.path,
            systemAudioPath: urls.system.path,
            updatedAt: Date(),
            audioActivityState: .meaningful,
            microphoneCaptureState: .complete
        )
        try await store.writeRecovery(record)
        try await model.refreshLibrary()
        let loaded = try #require(model.recoveries.first { $0.session.id == sessionID }, "the recovery did not load")
        try #require(model.canRecover(loaded))

        // MARK: Recover

        let recoveryStart = clock.now
        model.recover(loaded)
        guard model.recoveringSessionID == sessionID else {
            throw RetranscriptionError.recoveryDidNotStart("\(stateLabel(model.state)); \(model.statusMessage)")
        }
        let deadline = clock.now.advanced(by: .seconds(timeoutMinutes * 60))
        var lastReport = clock.now
        while model.recoveringSessionID == sessionID {
            if clock.now >= deadline { throw RetranscriptionError.recoveryTimedOut(timeoutMinutes) }
            if clock.now - lastReport >= .seconds(60) {
                lastReport = clock.now
                print("RETRANSCRIBE_PROGRESS elapsed=\(Int(seconds(clock.now - recoveryStart)))s state=\(stateLabel(model.state))")
            }
            try await Task.sleep(for: .milliseconds(500))
        }
        timings["recover"] = seconds(clock.now - recoveryStart)

        let finalState = model.state
        let saved = try await store.session(id: sessionID)
        let result: String
        switch finalState {
        case .ready where saved != nil: result = "success"
        default: result = "failure"
        }

        // MARK: Outputs

        let transcript = saved.map { TranscriptFormatter.format($0) } ?? ""
        let sessionFile = storeSessionsURL.appendingPathComponent("\(sessionID.uuidString).json")
        if saved != nil {
            // Byte-for-byte what SessionStore wrote.
            let target = outputDirectory.appendingPathComponent("session.json")
            try? fileManager.removeItem(at: target)
            try fileManager.copyItem(at: sessionFile, to: target)
            try Data(transcript.utf8).write(to: outputDirectory.appendingPathComponent("transcript.txt"), options: .atomic)
        }
        let retainedAfter = [
            await store.retainedMicrophoneAudioURL(for: sessionID),
            await store.retainedSystemAudioURL(for: sessionID),
            urls.microphone,
            urls.system,
        ]
            .filter { fileManager.fileExists(atPath: $0.path) }
            .map(\.path)

        let segments = saved?.segments ?? []
        var segmentsBySource: [String: Int] = [:]
        var speakerIDs: [String: Set<String>] = [:]
        var unassigned: [String: Int] = [:]
        for segment in segments {
            segmentsBySource[segment.source.rawValue, default: 0] += 1
            if let speakerID = segment.speakerAssignment?.speakerID {
                speakerIDs[segment.source.rawValue, default: []].insert(speakerID)
            } else {
                unassigned[segment.source.rawValue, default: 0] += 1
            }
        }
        let outsideRecovery = saved.map { savedTextOutsideRecovery(original: originalSession, recovered: $0) } ?? []
        var stageReport: StageReport?
        if stageEnabled, result == "success", let saved {
            let stageStart = clock.now
            stageReport = await stageReplacement(
                recovered: saved,
                original: originalSession,
                recoveryStore: store,
                stageDirectory: stageDirectory,
                keepPipelineNames: keepPipelineNames,
                appSyncFolder: appSyncFolder,
                rememberedFilenames: appTranscriptSyncFilenames()
            )
            timings["stage"] = seconds(clock.now - stageStart)
        }
        timings["total"] = seconds(clock.now - runStart)

        let run = RetranscriptionRun(
            revision: environment["EARS_RETRANSCRIBE_REVISION"] ?? "unknown",
            label: environment["EARS_RETRANSCRIBE_LABEL"],
            tool: "Tests/EarsTests/SessionRetranscriptionTests.swift",
            pipeline: "AppModel.recover (whole-file recovery pass, echo filter, per-track diarization; no live pass, so no live/whole-file stitching)",
            result: result,
            appState: stateLabel(finalState),
            statusMessage: model.statusMessage,
            finalizationWarning: model.finalizationWarnings[sessionID],
            backgroundFinalizationError: model.backgroundFinalizationErrors[sessionID],
            libraryError: model.libraryError,
            sessionID: sessionID.uuidString,
            originalSessionID: originalSessionID.uuidString,
            originalSessionFile: originalSessionJSON.path,
            originalStartedAt: originalSession.startedAt.timeIntervalSince1970,
            originalEndedAt: originalSession.endedAt?.timeIntervalSince1970,
            savedStartedAt: saved?.startedAt.timeIntervalSince1970 ?? 0,
            savedEndedAt: saved?.endedAt?.timeIntervalSince1970,
            captureTopology: (saved?.captureTopology ?? session.captureTopology).rawValue,
            microphoneStartDelay: session.microphoneStartDelay,
            preferredDiarizationEngine: model.preferredDiarizationEngine.rawValue,
            sessionDiarizationEngine: saved?.diarizationEngine?.rawValue,
            sortformerModelsInstalled: sortformerInstalled,
            vbxModelsInstalled: vbxInstalled,
            whisperModelFolder: whisperFolder.path,
            modelRoot: modelRoot.path,
            diagnosticsEnabled: model.diagnosticsEnabled,
            retainAllCapturedAudio: model.retainAllCapturedAudio,
            transcriptSyncFolderPath: model.transcriptSyncFolderPath,
            coachingMode: "\(model.coachingMode)",
            coachingProviderFactoryCalls: coachingFactoryCalls.count,
            coachingProviderRequests: coachingProvider.requestCount,
            captureStartCalls: capture.startCount,
            googleAccountState: "\(model.googleAccount.state)",
            tracks: tracks,
            retainedAudioAfterRecovery: retainedAfter,
            outputDirectory: outputDirectory.path,
            workDirectory: workDirectory.path,
            storeRoot: storeRoot.path,
            runStartedAt: iso(runStartedAt),
            runFinishedAt: iso(Date()),
            timings: timings,
            segmentCount: segments.count,
            segmentsBySource: segmentsBySource,
            lowConfidenceSegments: segments.filter { $0.confidence != .high }.count,
            wordCount: segments.reduce(0) { $0 + $1.words.count },
            transcriptLineCount: transcript.split(separator: "\n").count,
            transcriptCharacterCount: transcript.count,
            userEditsMatchFormattedTranscript: saved.map { $0.userEdits == transcript } ?? false,
            speakerIDsBySource: speakerIDs.mapValues { $0.sorted() },
            unassignedSegmentsBySource: unassigned,
            speakerNameCount: saved?.speakerNames.count ?? 0,
            savedTextOutsideRecovery: outsideRecovery,
            savedWordsOutsideRecovery: outsideRecovery.reduce(0) { $0 + $1.wordCount },
            savedSecondsOutsideRecovery: outsideRecovery.reduce(0) { $0 + ($1.endOffset - $1.startOffset) },
            matchedAppDiagnosticSettings: matchAppDiagnostics,
            appDiagnosticsEnabled: appDiagnosticsEnabled,
            appRetainAllCapturedAudio: appRetainAllCapturedAudio,
            stage: stageReport
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(run).write(to: outputDirectory.appendingPathComponent("run.json"), options: .atomic)
        print("RETRANSCRIBE_RESULT result=\(result) segments=\(segments.count) lines=\(run.transcriptLineCount) engine=\(run.sessionDiarizationEngine ?? "none") recover=\(Int(timings["recover"] ?? 0))s out=\(outputDirectory.path)")
        // Counts only: the passages' words stay in run.json.
        if !outsideRecovery.isEmpty {
            let outsideSeconds = String(format: "%.1f", run.savedSecondsOutsideRecovery)
            print("RETRANSCRIBE_NOTE \(outsideRecovery.count) passages of the saved transcript (\(run.savedWordsOutsideRecovery) words, \(outsideSeconds) s) have no counterpart in the recovery, which has no live pass: live text the original finalization kept, or text this build no longer produces.\(stageEnabled ? " A staged replacement does not have them." : "") See savedTextOutsideRecovery in run.json.")
        }

        // MARK: Checks

        // The originals must be exactly as they were.
        #expect(try FileFingerprint(originalMicrophone) == microphoneBefore)
        #expect(try FileFingerprint(originalSystem) == systemBefore)
        #expect(try FileFingerprint(originalSessionJSON) == originalSessionBefore)
        #expect(capture.startCount == 0)
        #expect(coachingFactoryCalls.count == 0)
        #expect(coachingProvider.requestCount == 0)
        #expect(model.transcriptSyncFolderPath == nil)

        guard result == "success", let saved else {
            throw RetranscriptionError.recoveryFailed(
                "\(stateLabel(finalState)); \(model.statusMessage); record failure: \(model.recoveries.first { $0.session.id == sessionID }?.failureReason ?? "none")"
            )
        }
        #expect(saved.status == .ready)
        #expect(saved.captureTopology == .automatic)
        #expect(saved.microphoneStartDelay == session.microphoneStartDelay)
        #expect(!saved.segments.isEmpty)
        #expect(!transcript.isEmpty)
        if saved.diarizationEngine != .sortformerHybrid {
            print("RETRANSCRIBE_WARNING session engine is \(saved.diarizationEngine?.rawValue ?? "none"), not Sortformer hybrid; see statusMessage in run.json")
        }

        if stageEnabled {
            let stage = try #require(stageReport, "staging did not run")
            let shares = stage.votes
                .map { "\($0.newSpeakerID)=\($0.method == "overlap" ? String(format: "%.3f", $0.share ?? 0) : $0.method)" }
                .joined(separator: ",")
            print("RETRANSCRIBE_STAGE result=\(stage.result) shares=\(shares) carriedOver=\(stage.carriedOver) drive=\(stage.driveFilename ?? "none") files=\(stage.libraryFiles.map(\.path)) out=\(stageDirectory.path)")
            if let change = stage.topologyChange { print("RETRANSCRIBE_STAGE_NOTE \(change)") }
            guard stage.result == "staged" else {
                throw RetranscriptionError.stagingFailed(stage.failures.joined(separator: "; "))
            }
            #expect(stage.verification?.allPassed == true)
        }
    }
}

// MARK: - The tool's own logic, on synthetic sessions (always runs)

private enum Synthetic {
    static let startedAt = Date(timeIntervalSince1970: 978_307_200)

    /// Words 0.4 s apart, each 0.32 s long.
    static func segment(_ source: AudioSource, _ text: String, at start: TimeInterval, speaker: String? = nil) -> TranscriptSegment {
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
            words: words,
            speakerAssignment: speaker.map { SpeakerAssignment(speakerID: $0, confidence: .high) }
        )
    }

    /// A finalized automatic session as the library holds it: one microphone voice
    /// and one remote voice, named by the user.
    static func original(
        speakerNames: [String: String] = ["me": "Me", "remote-1": "Sam"],
        microphoneStartDelay: TimeInterval? = 0.35,
        appliedCallContext: AppliedCallContext? = nil,
        coaching: CoachingRecord? = nil
    ) -> TranscriptSession {
        var session = TranscriptSession(
            title: "Launch checklist review",
            startedAt: startedAt,
            endedAt: startedAt.addingTimeInterval(600),
            status: .ready,
            segments: [
                segment(.me, "let us walk through the launch checklist before lunch", at: 1, speaker: "me"),
                segment(.others, "sounds good I will share the tracker in a minute", at: 6, speaker: "remote-1"),
            ],
            speakerNames: speakerNames,
            diarizationEngine: .sortformerHybrid,
            captureTopology: .automatic,
            appliedCallContext: appliedCallContext,
            coaching: coaching,
            microphoneStartDelay: microphoneStartDelay
        )
        session.userEdits = TranscriptFormatter.format(session)
        return session
    }

    /// A finalized session with the given lines, for staging cases the two-line
    /// original does not cover.
    static func session(
        _ segments: [TranscriptSegment],
        speakerNames: [String: String],
        topology: CaptureTopology = .automatic
    ) -> TranscriptSession {
        var session = TranscriptSession(
            title: "Planning sync",
            startedAt: startedAt,
            endedAt: startedAt.addingTimeInterval(600),
            status: .ready,
            segments: segments,
            speakerNames: speakerNames,
            diarizationEngine: topology == .automatic ? .sortformerHybrid : .fluidAudioVBx,
            captureTopology: topology
        )
        session.userEdits = TranscriptFormatter.format(session)
        return session
    }

    static let appliedCallContext = AppliedCallContext(
        context: CallContext(participantNames: ["Sam"], vocabulary: ["tracker"], meetingPurpose: "Review the launch checklist"),
        appliedAt: startedAt.addingTimeInterval(-60),
        source: .savedTemplate(id: UUID(), name: "Weekly launch review")
    )

    static let coaching = CoachingRecord(
        consentedAt: startedAt,
        provider: CoachingProviderIdentity(name: "Test provider", configuredModel: nil, actualModel: "test-model"),
        liveSuggestions: [
            LiveCoachingSuggestion(category: .unclearCommitment, message: "Confirm who owns the tracker.", evidence: [], createdAt: startedAt),
        ],
        postCallAnalysis: PostCallAnalysis(actionItems: [
            CoachingFinding(kind: .recommendation, text: "Share the tracker after the call.", evidence: []),
        ])
    )

    /// What AppModel.recover saves for the same tracks: a new id, slightly different
    /// words at the same times, and the pipeline's default speaker names.
    static func recovered(from original: TranscriptSession, microphoneStartDelay: TimeInterval?) -> TranscriptSession {
        var session = TranscriptSession(
            title: "Generated title",
            startedAt: original.startedAt,
            endedAt: original.startedAt.addingTimeInterval(601),
            status: .ready,
            segments: [
                segment(.me, "let us walk through the launch checklist before noon", at: 1, speaker: "me"),
                segment(.others, "sounds good I will share the tracker in one minute", at: 6, speaker: "remote-1"),
            ],
            speakerNames: [
                "me": TranscriptFormatter.defaultSpeakerName(for: "me"),
                "remote-1": TranscriptFormatter.defaultSpeakerName(for: "remote-1"),
            ],
            diarizationEngine: .sortformerHybrid,
            captureTopology: .automatic,
            microphoneStartDelay: microphoneStartDelay
        )
        session.userEdits = TranscriptFormatter.format(session)
        return session
    }

    static func temporaryDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("ears-retranscribe-tool-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    /// The saved JSON's bytes, as SessionStore wrote them and the tool reads them.
    static func savedData(_ session: TranscriptSession, in root: URL) async throws -> Data {
        let store = SessionStore(baseURL: root.appendingPathComponent("library", isDirectory: true))
        try await store.save(session)
        return try Data(contentsOf: await store.sessionsURL.appendingPathComponent("\(session.id.uuidString).json"))
    }

    /// The recovery record's session after SessionStore wrote and reloaded it, as
    /// AppModel.recover reads it.
    static func throughRecoveryRecord(_ session: TranscriptSession, in root: URL) async throws -> TranscriptSession {
        let store = SessionStore(baseURL: root.appendingPathComponent("work", isDirectory: true))
        let urls = try await store.audioURLs(for: session.id)
        try await store.writeRecovery(RecoveryRecord(
            session: session,
            microphoneAudioPath: urls.microphone.path,
            systemAudioPath: urls.system.path,
            audioActivityState: .meaningful,
            microphoneCaptureState: .complete
        ))
        return try #require(try await store.loadRecoveries().first { $0.session.id == session.id }).session
    }

    static func stage(
        recovered: TranscriptSession,
        original: TranscriptSession,
        in root: URL,
        keepPipelineNames: Set<String> = []
    ) async -> StageReport {
        await stageReplacement(
            recovered: recovered,
            original: original,
            recoveryStore: SessionStore(baseURL: root.appendingPathComponent("recovery-store", isDirectory: true)),
            stageDirectory: root.appendingPathComponent("stage", isDirectory: true),
            keepPipelineNames: keepPipelineNames,
            appSyncFolder: nil,
            rememberedFilenames: [:]
        )
    }

    static func staged(_ id: UUID, in root: URL) async throws -> TranscriptSession? {
        try await SessionStore(baseURL: root.appendingPathComponent("stage/library", isDirectory: true)).session(id: id)
    }
}

private let playedBackSentence =
    "the quarterly numbers came in well above what we planned for the northern region this spring"

struct RetranscriptionToolTests {
    // The recovery must search the echo window the session's own finalization did.
    // With the measured delay a microphone that leads the system track by a second is
    // the remote side playing the user's voice back, which stays; the symmetric
    // search a missing delay falls back to would take it for echo.
    @Test func recoveryRecordCarriesTheOriginalMicrophoneStartDelayToTheEchoFilter() async throws {
        let root = try Synthetic.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let saved = Synthetic.original(microphoneStartDelay: 0.35)
        let original = try decodeSavedSession(try await Synthetic.savedData(saved, in: root), id: saved.id)

        let session = recoverySession(id: UUID(), original: original)
        #expect(session.microphoneStartDelay == 0.35)
        #expect(session.startedAt == saved.startedAt)
        #expect(session.captureTopology == .automatic)
        #expect(session.status == .recording)

        // Through the record exactly as AppModel.recover reads it back.
        let loaded = try await Synthetic.throughRecoveryRecord(session, in: root)
        #expect(loaded.microphoneStartDelay == 0.35)

        let user = Synthetic.segment(.me, playedBackSentence, at: 10)
        let playedBack = Synthetic.segment(.others, playedBackSentence, at: 11)
        let kept = RemoteEchoFilter.filter([user, playedBack], microphoneStartDelay: loaded.microphoneStartDelay)
        #expect(kept.trackOffset == nil)
        #expect(kept.segments.contains(user))
        let guessed = RemoteEchoFilter.filter([user, playedBack], microphoneStartDelay: nil)
        #expect(guessed.trackOffset != nil)
        #expect(!guessed.segments.contains(user))
    }

    @Test func recoverySessionOfAnOlderSessionHasNoStartDelay() async throws {
        let root = try Synthetic.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let older = Synthetic.original(microphoneStartDelay: nil)
        let data = try await Synthetic.savedData(older, in: root)
        #expect(!String(decoding: data, as: UTF8.self).contains("microphoneStartDelay"))
        let original = try decodeSavedSession(data, id: older.id)
        #expect(original.microphoneStartDelay == nil)
        #expect(recoverySession(id: UUID(), original: original).microphoneStartDelay == nil)

        // A delay that is not a number fails the run rather than being dropped.
        let withDelay = Synthetic.original(microphoneStartDelay: 0.35)
        let text = String(decoding: try await Synthetic.savedData(withDelay, in: root), as: UTF8.self)
        let malformed = text.replacingOccurrences(of: "\"microphoneStartDelay\" : 0.35", with: "\"microphoneStartDelay\" : \"0.35\"")
        #expect(malformed != text)
        #expect(throws: RetranscriptionError.self) { try decodeSavedSession(Data(malformed.utf8), id: withDelay.id) }
        // So does a file that holds another session.
        #expect(throws: RetranscriptionError.self) { try decodeSavedSession(Data(text.utf8), id: UUID()) }
    }

    // AudioCaptureService measures the delay as a difference of two host times, so it
    // has a long mantissa, and below 0.1 s JSONSerialization reads many such values one
    // unit in the last place off (0.061707791668595746 comes back as
    // 0.061707791668595725). The tool reads the saved session with JSONDecoder only, so
    // the recovery, the replacement and the original all carry the same delay and
    // staging passes.
    @Test func longMantissaStartDelayBelowATenthOfASecondSurvivesStaging() async throws {
        let root = try Synthetic.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let delay = 0.061707791668595746
        let saved = Synthetic.original(microphoneStartDelay: delay)
        let original = try decodeSavedSession(try await Synthetic.savedData(saved, in: root), id: saved.id)
        #expect(original.microphoneStartDelay?.bitPattern == delay.bitPattern)

        let record = try await Synthetic.throughRecoveryRecord(recoverySession(id: UUID(), original: original), in: root)
        #expect(record.microphoneStartDelay?.bitPattern == delay.bitPattern)
        let recovered = Synthetic.recovered(from: original, microphoneStartDelay: record.microphoneStartDelay)

        let report = await Synthetic.stage(recovered: recovered, original: original, in: root)

        #expect(report.result == "staged", "\(report.failures)")
        #expect(report.verification?.microphoneStartDelayIsOriginal == true)
        #expect(report.verification?.allPassed == true)
        #expect(try await Synthetic.staged(original.id, in: root)?.microphoneStartDelay?.bitPattern == delay.bitPattern)
    }

    // More delays measured the way AudioCaptureService measures them, all under 0.1 s:
    // each reaches the recovery record exactly as saved.
    @Test func hostTimeStartDelaysReachTheRecoveryRecordExactly() async throws {
        let root = try Synthetic.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = SessionStore(baseURL: root.appendingPathComponent("library", isDirectory: true))
        let sessionsURL = await store.sessionsURL
        let base: UInt64 = 86_400 * 24_000_000
        var session = Synthetic.original()
        for index in 0..<200 {
            let system = base + UInt64(index) * 7_919_311
            let microphone = system + 1 + UInt64(index * 11_939 % 2_399_000)
            let delay = AVAudioTime.seconds(forHostTime: microphone) - AVAudioTime.seconds(forHostTime: system)
            try #require(delay > 0 && delay < 0.1)
            session.microphoneStartDelay = delay
            try await store.save(session)
            let data = try Data(contentsOf: sessionsURL.appendingPathComponent("\(session.id.uuidString).json"))
            let original = try decodeSavedSession(data, id: session.id)
            #expect(recoverySession(id: UUID(), original: original).microphoneStartDelay?.bitPattern == delay.bitPattern, "\(delay)")
        }
    }

    @Test func stagedReplacementKeepsTheOriginalMicrophoneStartDelay() async throws {
        let root = try Synthetic.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let original = Synthetic.original(microphoneStartDelay: 0.35)
        let recovered = Synthetic.recovered(from: original, microphoneStartDelay: 0.35)

        let report = await Synthetic.stage(recovered: recovered, original: original, in: root)

        #expect(report.result == "staged", "\(report.failures)")
        #expect(report.verification?.microphoneStartDelayIsOriginal == true)
        #expect(report.verification?.allPassed == true)
        #expect(try await Synthetic.staged(original.id, in: root)?.microphoneStartDelay == 0.35)
    }

    // The sole microphone voice is "me" in both sessions. A user who renamed it keeps
    // that name, in the speaker list and on every line of the regenerated transcript.
    @Test func stagedReplacementKeepsTheUsersNameForTheMicrophoneVoice() async throws {
        let root = try Synthetic.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let original = Synthetic.original(speakerNames: ["me": "Alex", "remote-1": "Sam"])
        let recovered = Synthetic.recovered(from: original, microphoneStartDelay: original.microphoneStartDelay)
        #expect(recovered.speakerNames["me"] == "Me")

        let report = await Synthetic.stage(recovered: recovered, original: original, in: root)

        #expect(report.result == "staged", "\(report.failures)")
        #expect(report.mapping == ["me": "Alex", "remote-1": "Sam"])
        #expect(report.votes.first { $0.newSpeakerID == "me" }?.method == "saved me")
        #expect(report.verification?.meSpeakerKeepsSavedName == true)
        let staged = try #require(try await Synthetic.staged(original.id, in: root))
        #expect(staged.speakerNames == ["me": "Alex", "remote-1": "Sam"])
        let text = try #require(staged.userEdits)
        #expect(text.contains("Alex: let us walk through the launch checklist before noon"))
        #expect(!text.contains("Me:"))

        // Listed in EARS_RETRANSCRIBE_STAGE_KEEP_NAMES, it keeps the pipeline's name.
        let keepRoot = try Synthetic.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: keepRoot) }
        let kept = await Synthetic.stage(recovered: recovered, original: original, in: keepRoot, keepPipelineNames: ["me"])
        #expect(kept.result == "staged", "\(kept.failures)")
        #expect(kept.mapping["me"] == "Me")
    }

    // A Call-mode session never analysed the microphone, so it has no name for "me";
    // the new microphone voice keeps the pipeline's "Me".
    @Test func microphoneVoiceKeepsMeWhenTheSavedSessionHadNoNameForIt() async throws {
        let root = try Synthetic.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        var original = TranscriptSession(
            title: "Vendor call",
            startedAt: Synthetic.startedAt,
            endedAt: Synthetic.startedAt.addingTimeInterval(600),
            status: .ready,
            segments: [
                Synthetic.segment(.me, "let us walk through the launch checklist before lunch", at: 1),
                Synthetic.segment(.others, "sounds good I will share the tracker in a minute", at: 6, speaker: "remote-1"),
            ],
            speakerNames: ["remote-1": "Sam"],
            diarizationEngine: .fluidAudioVBx,
            captureTopology: .remoteCall
        )
        original.userEdits = TranscriptFormatter.format(original)
        let recovered = Synthetic.recovered(from: original, microphoneStartDelay: nil)

        let report = await Synthetic.stage(recovered: recovered, original: original, in: root)

        #expect(report.result == "staged", "\(report.failures)")
        #expect(report.mapping == ["me": "Me", "remote-1": "Sam"])
        #expect(report.votes.first { $0.newSpeakerID == "me" }?.method == "pipeline")
        #expect(report.votes.first { $0.newSpeakerID == "me" }?.unassignedCountsAsMe == true)
        #expect(report.topologyChange != nil)
    }

    // The saved session heard two named people on the microphone; the re-run hears one
    // voice there, as VBx can when it merges a room, so it is "me". Neither saved voice
    // has 90% of its overlap, and taking the user's name would label the colleague's
    // line as the user's, so nothing is staged. A legacy In person session, whose
    // microphone voices are remote-N, fails the same way.
    @Test func microphoneVoiceThatMergesNamedVoicesIsNotStaged() async throws {
        let firstLine = "let us walk through the launch checklist before lunch"
        let secondLine = "I can take the second half of the list today"
        let remoteLine = "sounds good I will share the tracker in a minute"
        let recovered = Synthetic.session(
            [
                Synthetic.segment(.me, firstLine, at: 1, speaker: "me"),
                Synthetic.segment(.me, secondLine, at: 6, speaker: "me"),
                Synthetic.segment(.others, remoteLine, at: 12, speaker: "remote-1"),
            ],
            speakerNames: ["me": "Me", "remote-1": "Speaker 1"]
        )
        let automatic = Synthetic.session(
            [
                Synthetic.segment(.me, firstLine, at: 1, speaker: "room-1"),
                Synthetic.segment(.me, secondLine, at: 6, speaker: "room-2"),
                Synthetic.segment(.others, remoteLine, at: 12, speaker: "remote-3"),
            ],
            speakerNames: ["room-1": "Alex", "room-2": "Jordan", "remote-3": "Sam"]
        )
        let inPerson = Synthetic.session(
            [
                Synthetic.segment(.me, firstLine, at: 1, speaker: "remote-1"),
                Synthetic.segment(.me, secondLine, at: 6, speaker: "remote-2"),
            ],
            speakerNames: ["remote-1": "Alex", "remote-2": "Jordan"],
            topology: .inPerson
        )

        for (original, merged) in [(automatic, "room-2"), (inPerson, "remote-2")] {
            let root = try Synthetic.temporaryDirectory()
            defer { try? FileManager.default.removeItem(at: root) }

            let report = await Synthetic.stage(recovered: recovered, original: original, in: root)

            #expect(report.result == "failed")
            #expect(report.failures.contains { $0.hasPrefix("me -> \(merged): share") }, "\(report.failures)")
            let vote = try #require(report.votes.first { $0.newSpeakerID == "me" })
            #expect(vote.winningOldSpeakerID == merged)
            // Nine words of the first line against ten of the second, 0.32 s each.
            #expect(abs((vote.share ?? 1) - 10.0 / 19.0) < 1e-9)
            #expect(vote.unassignedCountsAsMe == false)
            #expect(report.verification == nil)
            #expect(!FileManager.default.fileExists(atPath: root.appendingPathComponent("stage").path))
        }
    }

    // A re-run "me" whose overlap is 90% with one named speaker other than the saved
    // "me" takes that speaker's name, as any new speaker does: the one microphone voice
    // of an In person session, or a room voice that did nearly all the talking.
    @Test func microphoneVoiceMatchedWithAnotherNamedSpeakerTakesItsName() async throws {
        let firstLine = "let us walk through the launch checklist before lunch"
        let secondLine = "I can take the second half of the list today"
        let remoteLine = "sounds good I will share the tracker in a minute"
        let inPerson = Synthetic.session(
            [
                Synthetic.segment(.me, firstLine, at: 1, speaker: "remote-1"),
                Synthetic.segment(.me, secondLine, at: 6, speaker: "remote-1"),
            ],
            speakerNames: ["remote-1": "Dana"],
            topology: .inPerson
        )
        let recoveredInPerson = Synthetic.session(
            [
                Synthetic.segment(.me, firstLine, at: 1, speaker: "me"),
                Synthetic.segment(.me, secondLine, at: 6, speaker: "me"),
            ],
            speakerNames: ["me": "Me"]
        )
        // Nineteen words from Alex and one from Jordan: 19/20 of the overlap is Alex's.
        let dominant = Synthetic.session(
            [
                Synthetic.segment(.me, firstLine, at: 1, speaker: "room-1"),
                Synthetic.segment(.me, secondLine, at: 6, speaker: "room-1"),
                Synthetic.segment(.me, "right", at: 10.5, speaker: "room-2"),
                Synthetic.segment(.others, remoteLine, at: 12, speaker: "remote-3"),
            ],
            speakerNames: ["room-1": "Alex", "room-2": "Jordan", "remote-3": "Sam"]
        )
        let recoveredDominant = Synthetic.session(
            [
                Synthetic.segment(.me, firstLine, at: 1, speaker: "me"),
                Synthetic.segment(.me, secondLine, at: 6, speaker: "me"),
                Synthetic.segment(.me, "right", at: 10.5, speaker: "me"),
                Synthetic.segment(.others, remoteLine, at: 12, speaker: "remote-1"),
            ],
            speakerNames: ["me": "Me", "remote-1": "Speaker 1"]
        )

        for (original, recovered, winner, mapping) in [
            (inPerson, recoveredInPerson, "remote-1", ["me": "Dana"]),
            (dominant, recoveredDominant, "room-1", ["me": "Alex", "remote-1": "Sam"]),
        ] {
            let root = try Synthetic.temporaryDirectory()
            defer { try? FileManager.default.removeItem(at: root) }

            let report = await Synthetic.stage(recovered: recovered, original: original, in: root)

            #expect(report.result == "staged", "\(report.failures)")
            #expect(report.mapping == mapping)
            let vote = try #require(report.votes.first { $0.newSpeakerID == "me" })
            #expect(vote.method == "overlap")
            #expect(vote.winningOldSpeakerID == winner)
            #expect((vote.share ?? 0) >= 0.9)
            #expect(report.verification?.namesHaveOverlapShare == true)
            #expect(report.verification?.allPassed == true)
            let staged = try #require(try await Synthetic.staged(original.id, in: root))
            #expect(staged.userEdits?.contains("\(mapping["me"]!): I can take the second half of the list today") == true)
        }
    }

    // Microphone words the saved session left without a speaker read "Me", or "Unknown
    // Speaker" where speaker analysis left them unknown, when it treated the microphone
    // as the user alone; all of them count for a new "me". When it heard several people
    // there they read "Speaker", and a "me" matched mostly with them is not staged.
    @Test func unassignedMicrophoneWordsCountAsMeOnlyWhenTheSavedMicrophoneWasTheUser() async throws {
        let firstLine = "let us walk through the launch checklist before lunch"
        let secondLine = "I can take the second half of the list today"
        let remoteLine = "sounds good I will share the tracker in a minute"
        let recovered = Synthetic.session(
            [
                Synthetic.segment(.me, firstLine, at: 1, speaker: "me"),
                Synthetic.segment(.me, "right", at: 5, speaker: "me"),
                Synthetic.segment(.me, secondLine, at: 6, speaker: "me"),
                Synthetic.segment(.me, "sure", at: 10.5, speaker: "me"),
                Synthetic.segment(.others, remoteLine, at: 12, speaker: "remote-1"),
            ],
            speakerNames: ["me": "Me", "remote-1": "Speaker 1"]
        )

        // One voice on the microphone: nine words from "me", twelve with no speaker, ten
        // of them marked unknown.
        var unknownLine = Synthetic.segment(.me, secondLine, at: 6)
        unknownLine.speakerAssignment = SpeakerAssignment(speakerID: nil, confidence: .low, isUnknown: true)
        let oneVoice = Synthetic.session(
            [
                Synthetic.segment(.me, firstLine, at: 1, speaker: "me"),
                Synthetic.segment(.me, "right", at: 5),
                unknownLine,
                Synthetic.segment(.me, "sure", at: 10.5),
                Synthetic.segment(.others, remoteLine, at: 12, speaker: "remote-1"),
            ],
            speakerNames: ["me": "Alex", "remote-1": "Sam"]
        )
        #expect(TranscriptFormatter.microphoneFallbackLabel(for: oneVoice) == "Me")
        #expect(oneVoice.userEdits?.contains("Unknown Speaker?: \(secondLine)") == true, "\(oneVoice.userEdits ?? "")")
        let root = try Synthetic.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let report = await Synthetic.stage(recovered: recovered, original: oneVoice, in: root)
        #expect(report.result == "staged", "\(report.failures)")
        #expect(report.mapping == ["me": "Alex", "remote-1": "Sam"])
        let vote = try #require(report.votes.first { $0.newSpeakerID == "me" })
        #expect(vote.method == "saved me")
        #expect(vote.unassignedCountsAsMe == true)
        #expect(vote.winningOldSpeakerID == "me")
        #expect(abs((vote.share ?? 0) - 1) < 1e-12)
        #expect(report.verification?.meSpeakerKeepsSavedName == true)
        #expect(report.verification?.allPassed == true)

        // Two named voices, each with one word, and the rest with no speaker.
        let room = Synthetic.session(
            [
                Synthetic.segment(.me, firstLine, at: 1),
                Synthetic.segment(.me, "right", at: 5, speaker: "room-1"),
                Synthetic.segment(.me, secondLine, at: 6),
                Synthetic.segment(.me, "sure", at: 10.5, speaker: "room-2"),
                Synthetic.segment(.others, remoteLine, at: 12, speaker: "remote-3"),
            ],
            speakerNames: ["room-1": "Alex", "room-2": "Jordan", "remote-3": "Sam"]
        )
        #expect(TranscriptFormatter.microphoneFallbackLabel(for: room) == "Speaker")
        let roomRoot = try Synthetic.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: roomRoot) }
        let roomReport = await Synthetic.stage(recovered: recovered, original: room, in: roomRoot)
        #expect(roomReport.result == "failed")
        #expect(roomReport.failures.contains { $0.hasPrefix("me: most overlap is with unassigned old words") }, "\(roomReport.failures)")
        #expect(roomReport.votes.first { $0.newSpeakerID == "me" }?.unassignedCountsAsMe == false)
    }

    // Coaching, the applied call context and the speaker count come from the user or
    // the original capture, not from transcription; applying the replacement must not
    // remove them from the library.
    @Test func stagedReplacementKeepsCoachingAndAppliedCallContext() async throws {
        let root = try Synthetic.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let original = Synthetic.original(appliedCallContext: Synthetic.appliedCallContext, coaching: Synthetic.coaching)
        let recovered = Synthetic.recovered(from: original, microphoneStartDelay: original.microphoneStartDelay)
        #expect(recovered.coaching == nil && recovered.appliedCallContext == nil)

        let report = await Synthetic.stage(recovered: recovered, original: original, in: root)

        #expect(report.result == "staged", "\(report.failures)")
        #expect(report.carriedOver == ["coaching", "appliedCallContext", "microphoneStartDelay"])
        #expect(report.topologyChange == nil)
        let verification = try #require(report.verification)
        #expect(verification.coachingIsOriginal && verification.appliedCallContextIsOriginal)
        #expect(verification.allPassed)
        let staged = try #require(try await Synthetic.staged(original.id, in: root))
        #expect(staged.coaching == Synthetic.coaching)
        #expect(staged.appliedCallContext == Synthetic.appliedCallContext)
        #expect(staged.segments == recovered.segments)
        // The exported copies stay free of coaching, as every export is.
        let drive = try #require(report.driveFilename)
        let markdown = try String(contentsOf: root.appendingPathComponent("stage/drive/\(drive)"), encoding: .utf8)
        #expect(!markdown.contains("tracker after the call"))
    }

    // A session recorded in a legacy mode is replaced by an automatic one, as
    // DiarizeBackfill --automatic does; the report says so, and the in-person speaker
    // count is kept with the session.
    @Test func stagingALegacyInPersonSessionReportsTheTopologyChange() async throws {
        let root = try Synthetic.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        var original = TranscriptSession(
            title: "Room planning",
            startedAt: Synthetic.startedAt,
            endedAt: Synthetic.startedAt.addingTimeInterval(300),
            status: .ready,
            segments: [
                Synthetic.segment(.me, "can everyone see the whiteboard from the back row", at: 1, speaker: "remote-1"),
                Synthetic.segment(.me, "yes but the lower half is hard to read", at: 6, speaker: "remote-2"),
            ],
            speakerNames: ["remote-1": "Dana", "remote-2": "Lee"],
            diarizationEngine: .fluidAudioVBx,
            captureTopology: .inPerson,
            expectedSpeakerCount: 2
        )
        original.userEdits = TranscriptFormatter.format(original)
        var recovered = TranscriptSession(
            startedAt: original.startedAt,
            endedAt: original.startedAt.addingTimeInterval(300),
            status: .ready,
            segments: [
                Synthetic.segment(.me, "can everyone see the whiteboard from the back row", at: 1, speaker: "room-1"),
                Synthetic.segment(.me, "yes but the lower half is hard to see", at: 6, speaker: "room-2"),
            ],
            speakerNames: ["room-1": "Speaker 1", "room-2": "Speaker 2"],
            diarizationEngine: .sortformerHybrid,
            captureTopology: .automatic
        )
        recovered.userEdits = TranscriptFormatter.format(recovered)

        let report = await Synthetic.stage(recovered: recovered, original: original, in: root)

        #expect(report.result == "staged", "\(report.failures)")
        #expect(report.originalTopology == "inPerson")
        #expect(report.topologyChange?.contains("automatic") == true)
        #expect(report.carriedOver == ["expectedSpeakerCount"])
        #expect(report.verification?.expectedSpeakerCountIsOriginal == true)
        let staged = try #require(try await Synthetic.staged(original.id, in: root))
        #expect(staged.captureTopology == .automatic)
        #expect(staged.expectedSpeakerCount == 2)
        #expect(staged.speakerNames == ["room-1": "Dana", "room-2": "Lee"])
    }

    // A recovery has no live pass. A short reply only the live decoder caught, which
    // the original finalization kept in a gap of its whole-file pass, has no
    // counterpart in the recovery. Staging still passes every check, and its
    // replacement does not have the reply, so the run must list it.
    @Test func savedTextWithNoCounterpartInTheRecoveryIsListed() async throws {
        let root = try Synthetic.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        var original = Synthetic.original()
        let liveReply = Synthetic.segment(.others, "okay that works for me", at: 12, speaker: "remote-1")
        original.segments.append(liveReply)
        original.userEdits = TranscriptFormatter.format(original)
        let recovered = Synthetic.recovered(from: original, microphoneStartDelay: original.microphoneStartDelay)

        let outside = savedTextOutsideRecovery(original: original, recovered: recovered)

        // Words the recovery transcribed differently at the same times ("noon" for
        // "lunch", "one" for "a") are covered by it; only the reply is listed.
        #expect(outside == [SavedPassage(
            source: "others",
            startOffset: liveReply.startOffset,
            endOffset: liveReply.endOffset,
            speakerID: "remote-1",
            speakerName: "Sam",
            wordCount: 5,
            text: "okay that works for me"
        )])

        let report = await Synthetic.stage(recovered: recovered, original: original, in: root)
        #expect(report.result == "staged", "\(report.failures)")
        let staged = try #require(try await Synthetic.staged(original.id, in: root))
        #expect(!(staged.userEdits ?? "").contains("okay that works for me"))
    }

    // Only the part of a saved segment outside the recovery's coverage is listed, by
    // the rule finalization uses for live text: the recovery's segments count with
    // TranscriptReconciler.coverageTolerance on each side, so "and", which starts
    // 0.08 s after the recovered segment ends, is covered and the words after it are
    // not.
    @Test func onlyTheUncoveredPartOfASavedSegmentIsListed() {
        var original = Synthetic.original()
        original.segments[1] = Synthetic.segment(
            .others, "sounds good I will share the tracker in a minute and then send the notes around", at: 6, speaker: "remote-1"
        )
        let recovered = Synthetic.recovered(from: original, microphoneStartDelay: original.microphoneStartDelay)
        let recoveredEnd = recovered.segments[1].endOffset
        #expect(abs(recoveredEnd - 9.92) < 1e-9)

        let outside = savedTextOutsideRecovery(original: original, recovered: recovered)

        #expect(outside.map(\.text) == ["then send the notes around"])
        #expect(outside.first?.source == "others")
        #expect(outside.first.map { $0.startOffset > recoveredEnd + TranscriptReconciler.coverageTolerance } == true)
        #expect(outside.first?.wordCount == 5)
        #expect(savedTextOutsideRecovery(original: recovered, recovered: recovered).isEmpty)
    }

    // A recovery that ran without the delay searched the wrong window, and its
    // replacement would erase the delay from the library: nothing may pass as staged.
    @Test func stagingFailsWhenTheRecoveryRanWithoutTheOriginalMicrophoneStartDelay() async throws {
        let root = try Synthetic.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let original = Synthetic.original(microphoneStartDelay: 0.35)
        let recovered = Synthetic.recovered(from: original, microphoneStartDelay: nil)

        let report = await Synthetic.stage(recovered: recovered, original: original, in: root)

        #expect(report.result == "failed")
        #expect(report.verification?.microphoneStartDelayIsOriginal == false)
    }
}

// The output holds meeting text and copies of both tracks, so it must never land in a
// folder that uploads it.
struct RetranscriptionOutputSafetyTests {
    @Test func outputIsRefusedInsideSyncedFolders() throws {
        let root = try Synthetic.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let home = root.appendingPathComponent("home", isDirectory: true)
        let roots = syncedRoots(home: home).map(resolvedPath)
        // A stand-in for the File Provider attribute, so the test never marks a real
        // folder as synced.
        let marker = "com.example.ears-retranscribe-test.synced"
        func reason(_ url: URL) -> String? { unsafeOutputReason(url, forbiddenRoots: roots, syncAttribute: marker) }

        #expect(reason(home.appendingPathComponent("Library/Mobile Documents/com~apple~CloudDocs/retx")) != nil)
        #expect(reason(home.appendingPathComponent("Library/CloudStorage/GoogleDrive-someone@example.com/My Drive/retx")) != nil)
        #expect(reason(home.appendingPathComponent("My Drive/retx")) != nil)
        #expect(reason(URL(fileURLWithPath: "/Volumes/GoogleDrive-123/My Drive/retx")) != nil)
        #expect(reason(URL(fileURLWithPath: "/Volumes/GoogleDrive/retx")) != nil)
        #expect(reason(root.appendingPathComponent("notes/Ears transcripts/retx")) != nil)

        // A File Provider marks only the root of what it syncs, as with Documents synced
        // to iCloud; everything below it is refused, existing or not.
        let documents = home.appendingPathComponent("Documents", isDirectory: true)
        try FileManager.default.createDirectory(at: documents.appendingPathComponent("projects"), withIntermediateDirectories: true)
        #expect(reason(documents.appendingPathComponent("projects/retx")) == nil)
        let value = Array("domain".utf8)
        #expect(value.withUnsafeBytes { setxattr(documents.path, marker, $0.baseAddress, $0.count, 0, 0) } == 0)
        #expect(reason(documents) != nil)
        #expect(reason(documents.appendingPathComponent("projects/retx"))?.contains(resolvedPath(documents)) == true)
        // Reached through a symbolic link, as iCloud Drive's Desktop and Documents are.
        let link = root.appendingPathComponent("link-to-documents")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: documents)
        #expect(reason(link.appendingPathComponent("retx")) != nil)

        #expect(reason(home.appendingPathComponent("Downloads/retx")) == nil)
        #expect(reason(root.appendingPathComponent("scratch/retx")) == nil)
    }

    // The wrapper runs the same checks before it creates the output directory.
    // --check-only exits before creating anything, so a regression here can never
    // write into a synced folder.
    @Test func wrapperRefusesSyncedOutputBeforeCreatingIt() async throws {
        let root = try Synthetic.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        // Outside the output: the wrapper also refuses the session's own folder.
        let sessions = root.appendingPathComponent("library/Sessions", isDirectory: true)
        try FileManager.default.createDirectory(at: sessions, withIntermediateDirectories: true)
        let sessionFile = sessions.appendingPathComponent("\(UUID().uuidString).json")
        try Data("{}".utf8).write(to: sessionFile)
        let script = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("Scripts/retranscribe-session.sh")
        let home = FileManager.default.homeDirectoryForCurrentUser
        // Waits for the script without holding a thread; its output is a line or two,
        // well within the pipe's buffer, and is read once it has exited.
        func check(_ output: String) async throws -> (status: Int32, output: String) {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/bin/zsh")
            process.arguments = [script.path, "--check-only", sessionFile.path, output]
            process.environment = ["HOME": home.path, "PATH": "/usr/bin:/bin:/usr/sbin:/sbin"]
            let pipe = Pipe()
            process.standardOutput = pipe
            process.standardError = pipe
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                process.terminationHandler = { _ in continuation.resume() }
                do {
                    try process.run()
                } catch {
                    process.terminationHandler = nil
                    continuation.resume(throwing: error)
                }
            }
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            return (process.terminationStatus, String(decoding: data, as: UTF8.self))
        }

        let unique = "ears-retranscribe-check-\(UUID().uuidString)"
        var refused = [
            home.appendingPathComponent("Library/Mobile Documents/com~apple~CloudDocs/\(unique)").path,
            home.appendingPathComponent("Library/CloudStorage/\(unique)").path,
            "/Volumes/GoogleDrive-\(unique)/My Drive/retx",
            root.appendingPathComponent("Ears transcripts/retx").path,
            sessions.appendingPathComponent("retx").path,
        ]
        // Desktop and Documents count only on a Mac that syncs them to iCloud.
        for folder in ["Documents", "Desktop"] {
            let url = home.appendingPathComponent(folder, isDirectory: true)
            if getxattr(url.path, fileProviderDomainAttribute, nil, 0, 0, 0) >= 0 {
                refused.append(url.appendingPathComponent(unique).path)
            }
        }
        let roots = (syncedRoots(home: home) + [sessions]).map(resolvedPath)
        for output in refused {
            let result = try await check(output)
            #expect(result.status == 2, "\(output): \(result.output)")
            #expect(result.output.contains("refusing output"), "\(output): \(result.output)")
            #expect(!FileManager.default.fileExists(atPath: output))
            #expect(unsafeOutputReason(URL(fileURLWithPath: output), forbiddenRoots: roots) != nil, "\(output)")
        }

        let accepted = root.appendingPathComponent("out").path
        let result = try await check(accepted)
        #expect(result.status == 0, "\(result.output)")
        #expect(result.output.contains("output location accepted"))
        #expect(!FileManager.default.fileExists(atPath: accepted))
    }
}

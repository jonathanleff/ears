import Foundation

public enum TranscriptSanitizer {
    /// Removes Whisper control/timestamp tokens such as `<|startoftranscript|>`
    /// and `<|12.34|>` without changing the recognized words.
    public static func clean(_ text: String) -> String {
        let pattern = #"<\|[^>]*\|>"#
        let range = NSRange(text.startIndex..., in: text)
        let withoutTokens: String
        if let expression = try? NSRegularExpression(pattern: pattern) {
            withoutTokens = expression.stringByReplacingMatches(in: text, range: range, withTemplate: " ")
        } else {
            withoutTokens = text
        }

        let cleaned = withoutTokens
            .split(separator: "\n", omittingEmptySubsequences: false)
            .map { line in line.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ") }
            .joined(separator: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard cleaned.unicodeScalars.contains(where: CharacterSet.alphanumerics.contains) else { return "" }
        return cleaned
    }
}

public enum AudioActivityDetector {
    public static let minimumRMS: Float = AdaptiveAudioGate.minimumActivityThreshold

    /// A conservative gate that rejects digital silence and extremely quiet
    /// background noise before Whisper can invent text for it.
    public static func hasAudibleSignal(_ samples: [Float], minimumRMS: Float = AudioActivityDetector.minimumRMS) -> Bool {
        guard !samples.isEmpty else { return false }
        let sumOfSquares = samples.reduce(into: Double.zero) { total, sample in
            total += Double(sample) * Double(sample)
        }
        return sqrt(sumOfSquares / Double(samples.count)) >= Double(minimumRMS)
    }
}

public enum TranscriptFormatter {
    public static func timestamp(_ seconds: TimeInterval) -> String {
        let total = max(0, Int(seconds.rounded(.down)))
        let hours = total / 3_600
        let minutes = (total % 3_600) / 60
        let remainingSeconds = total % 60
        if hours > 0 {
            return String(format: "%02d:%02d:%02d", hours, minutes, remainingSeconds)
        }
        return String(format: "%02d:%02d", minutes, remainingSeconds)
    }

    public static func format(
        _ segments: [TranscriptSegment],
        speakerNames: [String: String] = [:],
        diarizedSource: AudioSource = .others
    ) -> String {
        format(segments, speakerNames: speakerNames, diarizedSources: [diarizedSource])
    }

    public static func format(
        _ segments: [TranscriptSegment],
        speakerNames: [String: String] = [:],
        diarizedSources: Set<AudioSource>
    ) -> String {
        let microphoneLabel = microphoneFallbackLabel(for: segments, diarizedSources: diarizedSources)
        return segments
            .sorted { lhs, rhs in
                if lhs.startOffset == rhs.startOffset { return lhs.source.rawValue < rhs.source.rawValue }
                return lhs.startOffset < rhs.startOffset
            }
            .compactMap { segment in
                let text = TranscriptSanitizer.clean(segment.text)
                guard !text.isEmpty else { return nil }
                let name = displayName(
                    for: segment,
                    speakerNames: speakerNames,
                    diarizationEnabled: true,
                    diarizedSources: diarizedSources,
                    microphoneLabel: microphoneLabel
                )
                return "[\(timestamp(segment.startOffset))] \(name): \(text)"
            }
            .joined(separator: "\n")
    }

    public static func format(_ session: TranscriptSession) -> String {
        let microphoneLabel = microphoneFallbackLabel(for: session)
        return session.segments
            .sorted { lhs, rhs in
                if lhs.startOffset == rhs.startOffset { return lhs.source.rawValue < rhs.source.rawValue }
                return lhs.startOffset < rhs.startOffset
            }
            .compactMap { segment in
                let text = TranscriptSanitizer.clean(segment.text)
                guard !text.isEmpty else { return nil }
                let name = displayName(
                    for: segment,
                    speakerNames: session.speakerNames,
                    diarizationEnabled: session.diarizationEnabled,
                    diarizedSources: session.captureTopology.diarizedSources,
                    microphoneLabel: microphoneLabel
                )
                return "[\(timestamp(segment.startOffset))] \(name): \(text)"
            }
            .joined(separator: "\n")
    }

    public static func displayName(
        for segment: TranscriptSegment,
        speakerNames: [String: String] = [:],
        diarizedSource: AudioSource = .others
    ) -> String {
        displayName(for: segment, speakerNames: speakerNames, diarizationEnabled: true, diarizedSources: [diarizedSource])
    }

    public static func displayName(
        for segment: TranscriptSegment,
        speakerNames: [String: String] = [:],
        diarizedSources: Set<AudioSource>
    ) -> String {
        displayName(for: segment, speakerNames: speakerNames, diarizationEnabled: true, diarizedSources: diarizedSources)
    }

    /// Label shown for a segment that carries no usable speaker assignment.
    /// A microphone segment is "Me" unless the microphone is the only track
    /// being diarized; in a legacy in-person room it is an anonymous "Speaker".
    public static func undiarizedLabel(for source: AudioSource, diarizedSource: AudioSource) -> String {
        undiarizedLabel(for: source, diarizedSources: [diarizedSource])
    }

    public static func undiarizedLabel(for source: AudioSource, diarizedSources: Set<AudioSource>) -> String {
        source == .me && diarizedSources == [.me] ? "Speaker" : source.displayName
    }

    /// Label for a microphone line without a usable speaker, when the whole
    /// session is known. An automatic session's microphone is "Me" only while it
    /// is known to carry one voice. When it carried several people, or its
    /// analysis failed so nobody knows, the line is an anonymous "Speaker", as in
    /// a legacy in-person room, rather than calling everyone in the room "Me".
    public static func microphoneFallbackLabel(
        for segments: [TranscriptSegment],
        diarizedSources: Set<AudioSource>
    ) -> String {
        let neutral = undiarizedLabel(for: .me, diarizedSources: [.me])
        guard diarizedSources.contains(.me) else { return AudioSource.me.displayName }
        guard diarizedSources != [.me] else { return neutral }
        let othersOnMicrophone = segments.contains { segment in
            guard segment.source == .me, let assignment = segment.speakerAssignment else { return false }
            if assignment.isTentative { return true }
            return assignment.speakerID.map { $0 != SpeakerIDRegistry.meSpeakerID } ?? false
        }
        return othersOnMicrophone ? neutral : AudioSource.me.displayName
    }

    public static func microphoneFallbackLabel(for session: TranscriptSession) -> String {
        microphoneFallbackLabel(for: session.segments, diarizedSources: session.captureTopology.diarizedSources)
    }

    public static func displayName(
        for segment: TranscriptSegment,
        speakerNames: [String: String] = [:],
        diarizationEnabled: Bool,
        diarizedSource: AudioSource = .others
    ) -> String {
        displayName(
            for: segment,
            speakerNames: speakerNames,
            diarizationEnabled: diarizationEnabled,
            diarizedSources: [diarizedSource]
        )
    }

    /// - Parameter microphoneLabel: the session's `microphoneFallbackLabel`;
    ///   omitted, the microphone label follows the topology alone.
    public static func displayName(
        for segment: TranscriptSegment,
        speakerNames: [String: String] = [:],
        diarizationEnabled: Bool,
        diarizedSources: Set<AudioSource>,
        microphoneLabel: String? = nil
    ) -> String {
        let baseLabel = segment.source == .me
            ? microphoneLabel ?? undiarizedLabel(for: .me, diarizedSources: diarizedSources)
            : undiarizedLabel(for: segment.source, diarizedSources: diarizedSources)
        let isDiarized = diarizedSources.contains(segment.source)
        if isDiarized, !diarizationEnabled { return baseLabel }
        guard isDiarized, let assignment = segment.speakerAssignment else {
            return baseLabel
        }
        let baseName = assignment.speakerID.map { speakerNames[$0] ?? defaultSpeakerName(for: $0) }
            ?? (assignment.isUnknown ? "Unknown Speaker" : baseLabel)
        return assignment.confidence == .low ? "\(baseName)?" : baseName
    }

    public static func defaultSpeakerName(for speakerID: String) -> String {
        if speakerID == SpeakerIDRegistry.meSpeakerID { return AudioSource.me.displayName }
        for prefix in [SpeakerIDRegistry.remotePrefix, SpeakerIDRegistry.roomPrefix] {
            if speakerID.hasPrefix("\(prefix)-"), let number = Int(speakerID.dropFirst(prefix.count + 1)) {
                return "Speaker \(number)"
            }
        }
        return "Speaker"
    }

    public static func replacingSpeakerName(in transcript: String, oldName: String, newName: String) -> String {
        let escapedName = NSRegularExpression.escapedPattern(for: oldName)
        let pattern = "(?m)^(\\[[0-9:]+\\]\\s+)\(escapedName)(\\??:)"
        guard let expression = try? NSRegularExpression(pattern: pattern) else { return transcript }
        let range = NSRange(transcript.startIndex..., in: transcript)
        let replacementName = NSRegularExpression.escapedTemplate(for: newName)
        return expression.stringByReplacingMatches(
            in: transcript,
            range: range,
            withTemplate: "$1\(replacementName)$2"
        )
    }

    public static func settingDiarizationEnabled(
        _ enabled: Bool,
        in transcript: String,
        for session: TranscriptSession
    ) -> String {
        guard enabled != session.diarizationEnabled else { return transcript }
        var updated = session
        updated.diarizationEnabled = enabled
        return relabeling(transcript, from: session, to: updated) { session.captureTopology.diarizes($0.source) }
    }

    /// Renames one speaker by rewriting only the lines of that speaker's
    /// segments, found in order by timestamp and current label. Unlike
    /// `replacingSpeakerName(in:oldName:newName:)` it cannot touch another line
    /// that happens to show the same label, such as unassigned microphone lines
    /// that also read "Me". With labels hidden nothing is rewritten; the new
    /// name appears when they are shown again.
    public static func renamingSpeaker(
        _ speakerID: String,
        to newName: String,
        in transcript: String,
        for session: TranscriptSession
    ) -> String {
        guard session.diarizationEnabled else { return transcript }
        var updated = session
        updated.speakerNames[speakerID] = newName
        return relabeling(transcript, from: session, to: updated) { segment in
            session.captureTopology.diarizes(segment.source) && segment.speakerAssignment?.speakerID == speakerID
        }
    }

    /// Relabels every line from how `current` renders it to how `replacement`
    /// does, as when a speaker merge moves segments between speakers and may
    /// change the label of unassigned microphone lines with them.
    public static func relabelingLines(
        _ transcript: String,
        from current: TranscriptSession,
        to replacement: TranscriptSession
    ) -> String {
        relabeling(transcript, from: current, to: replacement) { _ in true }
    }

    /// Rewrites the label prefix of each selected segment's line from how
    /// `current` renders it to how `replacement` does, leaving body edits alone.
    /// Each segment is rendered as `replacement` has it, found by ID.
    ///
    /// Lines are found in segment order, each after the one before, and every
    /// segment's line is found whether selected or not. Two segments that start
    /// in the same second under the same label, as a merge leaves them, then
    /// each keep their own line, told apart by their words when one was deleted.
    private static func relabeling(
        _ transcript: String,
        from current: TranscriptSession,
        to replacement: TranscriptSession,
        where isSelected: (TranscriptSegment) -> Bool
    ) -> String {
        let segments = current.segments.sorted { lhs, rhs in
            if lhs.startOffset == rhs.startOffset { return lhs.source.rawValue < rhs.source.rawValue }
            return lhs.startOffset < rhs.startOffset
        }
        let diarizedSources = current.captureTopology.diarizedSources
        let microphoneLabel = microphoneFallbackLabel(for: current)
        let replacementMicrophoneLabel = microphoneFallbackLabel(for: replacement)
        let replacementSegments = Dictionary(replacement.segments.map { ($0.id, $0) }, uniquingKeysWith: { lhs, _ in lhs })
        // Each segment's line as `current` renders it: its label prefix and words.
        let rendered: [(segment: TranscriptSegment, timestampPrefix: String, prefix: String, name: String, text: String)] =
            segments.compactMap { segment in
                let text = TranscriptSanitizer.clean(segment.text)
                guard !text.isEmpty else { return nil }
                let timestampPrefix = "[\(timestamp(segment.startOffset))] "
                let name = displayName(
                    for: segment,
                    speakerNames: current.speakerNames,
                    diarizationEnabled: current.diarizationEnabled,
                    diarizedSources: diarizedSources,
                    microphoneLabel: microphoneLabel
                )
                return (segment, timestampPrefix, "\(timestampPrefix)\(name):", name, text)
            }
        var lines = transcript.components(separatedBy: "\n")
        func words(of line: String, after prefix: String) -> String {
            String(line.dropFirst(prefix.count)).trimmingCharacters(in: .whitespaces)
        }
        var searchIndex = 0
        for (position, line) in rendered.enumerated() {
            guard searchIndex < lines.count,
                  let first = lines[searchIndex...].firstIndex(where: { $0.hasPrefix(line.prefix) }) else {
                continue
            }
            // The lines from here that start in the same second under the same
            // label could be this segment's or a neighbour's. Take the first
            // that has this segment's words or words no later segment has, so
            // a line the user deleted cannot take its neighbour's line, and an
            // edited line is not passed over for a later one that has its
            // original words.
            var candidates: [Int] = []
            var index = first
            while index < lines.count, lines[index].hasPrefix(line.timestampPrefix) {
                if lines[index].hasPrefix(line.prefix) { candidates.append(index) }
                index += 1
            }
            let laterWords = Set(rendered[(position + 1)...].prefix { $0.timestampPrefix == line.timestampPrefix }
                .filter { $0.prefix == line.prefix }
                .map(\.text))
            guard let match = candidates.first(where: {
                let lineWords = words(of: lines[$0], after: line.prefix)
                return lineWords == line.text || !laterWords.contains(lineWords)
            }) else {
                continue
            }
            if isSelected(line.segment) {
                let replacementName = displayName(
                    for: replacementSegments[line.segment.id] ?? line.segment,
                    speakerNames: replacement.speakerNames,
                    diarizationEnabled: replacement.diarizationEnabled,
                    diarizedSources: diarizedSources,
                    microphoneLabel: replacementMicrophoneLabel
                )
                if replacementName != line.name {
                    lines[match].replaceSubrange(lines[match].startIndex..<lines[match].index(
                        lines[match].startIndex,
                        offsetBy: line.prefix.count
                    ), with: "\(line.timestampPrefix)\(replacementName):")
                }
            }
            searchIndex = match + 1
        }
        return lines.joined(separator: "\n")
    }
}

public enum SessionTitleGenerator {
    public static let maximumOpeningTextLength = 60

    public static func generate(for session: TranscriptSession, dateText: String) -> String {
        let openingText = session.segments
            .sorted { lhs, rhs in
                if lhs.startOffset == rhs.startOffset { return lhs.source.rawValue < rhs.source.rawValue }
                return lhs.startOffset < rhs.startOffset
            }
            .map(\.text)
            .map(TranscriptSanitizer.clean)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
            .split(whereSeparator: \.isWhitespace)
            .joined(separator: " ")

        guard !openingText.isEmpty else { return "\(dateText) — Session" }
        return "\(dateText) — \(truncated(openingText))"
    }

    private static func truncated(_ text: String) -> String {
        guard text.count > maximumOpeningTextLength else { return text }
        let available = maximumOpeningTextLength - 1
        var prefix = String(text.prefix(available)).trimmingCharacters(in: .whitespacesAndNewlines)
        if let lastSpace = prefix.lastIndex(of: " ") {
            prefix = String(prefix[..<lastSpace])
        }
        return prefix + "…"
    }
}

public protocol TranscriptPostProcessor: Sendable {
    func process(_ transcript: String) async throws -> String
}

public struct NoOpTranscriptPostProcessor: TranscriptPostProcessor {
    public init() {}
    public func process(_ transcript: String) async throws -> String { transcript }
}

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
        segments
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
                    diarizedSources: diarizedSources
                )
                return "[\(timestamp(segment.startOffset))] \(name): \(text)"
            }
            .joined(separator: "\n")
    }

    public static func format(_ session: TranscriptSession) -> String {
        session.segments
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
                    diarizedSources: session.captureTopology.diarizedSources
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

    public static func displayName(
        for segment: TranscriptSegment,
        speakerNames: [String: String] = [:],
        diarizationEnabled: Bool,
        diarizedSources: Set<AudioSource>
    ) -> String {
        let baseLabel = undiarizedLabel(for: segment.source, diarizedSources: diarizedSources)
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
        let segments = session.segments.sorted { lhs, rhs in
            if lhs.startOffset == rhs.startOffset { return lhs.source.rawValue < rhs.source.rawValue }
            return lhs.startOffset < rhs.startOffset
        }
        let diarizedSources = session.captureTopology.diarizedSources
        var lines = transcript.components(separatedBy: "\n")
        var searchIndex = 0
        for segment in segments where diarizedSources.contains(segment.source) {
            let timestampPrefix = "[\(timestamp(segment.startOffset))] "
            let currentName = displayName(
                for: segment,
                speakerNames: session.speakerNames,
                diarizationEnabled: session.diarizationEnabled,
                diarizedSources: diarizedSources
            )
            let replacementName = displayName(
                for: segment,
                speakerNames: session.speakerNames,
                diarizationEnabled: enabled,
                diarizedSources: diarizedSources
            )
            let currentPrefix = "\(timestampPrefix)\(currentName):"
            guard searchIndex < lines.count,
                  let index = lines[searchIndex...].firstIndex(where: { $0.hasPrefix(currentPrefix) }) else {
                continue
            }
            lines[index].replaceSubrange(lines[index].startIndex..<lines[index].index(
                lines[index].startIndex,
                offsetBy: currentPrefix.count
            ), with: "\(timestampPrefix)\(replacementName):")
            searchIndex = index + 1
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

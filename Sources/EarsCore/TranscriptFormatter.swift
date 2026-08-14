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

        return withoutTokens
            .split(separator: "\n", omittingEmptySubsequences: false)
            .map { line in line.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ") }
            .joined(separator: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

public enum AudioActivityDetector {
    /// A conservative gate that rejects digital silence and extremely quiet
    /// background noise before Whisper can invent text for it.
    public static func hasAudibleSignal(_ samples: [Float], minimumRMS: Float = 0.001) -> Bool {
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

    public static func format(_ segments: [TranscriptSegment]) -> String {
        segments
            .sorted { lhs, rhs in
                if lhs.startOffset == rhs.startOffset { return lhs.source.rawValue < rhs.source.rawValue }
                return lhs.startOffset < rhs.startOffset
            }
            .compactMap { segment in
                let text = TranscriptSanitizer.clean(segment.text)
                guard !text.isEmpty else { return nil }
                return "[\(timestamp(segment.startOffset))] \(segment.source.displayName): \(text)"
            }
            .joined(separator: "\n")
    }
}

public protocol TranscriptPostProcessor: Sendable {
    func process(_ transcript: String) async throws -> String
}

public struct NoOpTranscriptPostProcessor: TranscriptPostProcessor {
    public init() {}
    public func process(_ transcript: String) async throws -> String { transcript }
}

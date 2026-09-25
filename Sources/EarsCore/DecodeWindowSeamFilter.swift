import Foundation

/// Removes whole-file words that Whisper aligned past the audio its decode
/// window held.
///
/// WhisperKit pads every decode window to 30 s with zeros. When a window's last
/// segment closes with a single timestamp, WhisperKit seeks back to it and, if
/// more than a second of the voice-activity chunk is left, decodes that sliver
/// as a new window that is almost all padding. Whisper fills the padding with a
/// stock phrase (`<0.00> Thank you.<29.98>`), and word alignment places those
/// words 20+ seconds past the sliver, in the next chunk's speech, where the
/// activity gate finds speech and accepts them. A decoder loop that runs on
/// past the end of a chunk ("I mean…I mean…I mean") lands there the same way.
///
/// A word that starts after its window's audio cannot have been heard in that
/// window. For a segment with such words, this filter:
/// - drops the segment when all its words start past the audio and the
///   decoder's own last timestamp for it reaches the end of the audio or runs
///   past it: Whisper wrote the whole segment into the padding. A silence
///   hallucination that spans its whole window (`<0.00> Thank you.<22.50>` in
///   a 22.5 s window) closes exactly where the audio stops; a word the decoder
///   actually heard ends before the chunk's cut, which voice-activity chunking
///   places in a pause;
/// - removes out-of-window words that only repeat a phrase just before them,
///   when they hold at least one full extra repetition of it (a loop running
///   on into the padding);
/// - keeps every other out-of-window word, usually a real last word that
///   alignment slid too far, and clamps its timing to the window's last
///   `clampedWordDuration`. A whole segment is clamped the same way when the
///   decoder placed it inside the audio, such as a real "Yes." whose alignment
///   slid past the end of the chunk.
///
/// Words that start inside the window keep their text and start time; only an
/// end that runs past the audio is pulled back to it. Segments whose words all
/// start inside the window are returned unchanged, so a genuine repeat ("yeah,
/// yeah, yeah") inside the window is never touched.
public struct DecodeWindowSeamFilter: Sendable {
    public enum Outcome: Equatable, Sendable {
        /// Every word starts inside the window's audio.
        case unchanged
        /// A non-empty prefix of the input words, with out-of-window words
        /// clamped to the window's audio and any loop tail removed.
        case adjusted([TranscriptWord])
        /// Whisper wrote the whole segment into the window's zero padding.
        case dropped
    }

    /// Whisper's fixed decode window. WhisperKit never decodes more audio than
    /// this at once, and never reaches past the voice-activity chunk the window
    /// was cut from.
    public static let windowDuration: TimeInterval = 30

    /// One Whisper timestamp step. A word starting this close to the end of the
    /// audio has nothing left to have been heard in, and a decoder timestamp
    /// this close to it counts as reaching the end.
    public var tolerance: TimeInterval
    /// Longest phrase checked for a loop running on into the padding.
    public var maximumLoopPhraseLength: Int
    /// Span at the end of the window's audio that clamped words are placed in.
    public var clampedWordDuration: TimeInterval

    public init(
        tolerance: TimeInterval = 0.02,
        maximumLoopPhraseLength: Int = 4,
        clampedWordDuration: TimeInterval = 0.2
    ) {
        self.tolerance = tolerance
        self.maximumLoopPhraseLength = maximumLoopPhraseLength
        self.clampedWordDuration = clampedWordDuration
    }

    /// The end of the real audio a decode window held: at most one window
    /// length after it starts, and never past the end of its chunk.
    public static func decodedAudioEnd(windowStart: TimeInterval, chunkEnd: TimeInterval) -> TimeInterval {
        min(windowStart + windowDuration, chunkEnd)
    }

    /// - Parameters:
    ///   - words: The segment's words in order, on the same timeline as
    ///     `decodedAudioEnd`.
    ///   - decodedAudioEnd: See `decodedAudioEnd(windowStart:chunkEnd:)`.
    ///   - decoderEnd: The segment's last decoder timestamp, or `nil` when it
    ///     is unknown. Without it, a segment is clamped rather than dropped.
    public func filter(
        words: [TranscriptWord],
        decodedAudioEnd: TimeInterval,
        decoderEnd: TimeInterval?
    ) -> Outcome {
        guard let firstOutside = words.firstIndex(where: { $0.startOffset >= decodedAudioEnd - tolerance }) else {
            return .unchanged
        }
        if firstOutside == 0, let decoderEnd, decoderEnd >= decodedAudioEnd - tolerance {
            return .dropped
        }

        let inside = Array(words[..<firstOutside])
        let outside = Array(words[firstOutside...])
        let loopStart = loopContinuationStart(inside: inside, outside: outside)
        var kept = inside.map { word in
            var clamped = word
            clamped.endOffset = min(word.endOffset, decodedAudioEnd)
            return clamped
        }
        // Like WhisperKit's own words at the end of a full 30 s window, clamped
        // words after the first collapse to zero width at the end of the audio.
        var nextStart = max(kept.last?.endOffset ?? -.infinity, decodedAudioEnd - clampedWordDuration)
        for word in outside[..<loopStart] {
            var clamped = word
            clamped.startOffset = nextStart
            clamped.endOffset = decodedAudioEnd
            kept.append(clamped)
            nextStart = decodedAudioEnd
        }
        return .adjusted(kept)
    }

    /// Index into `outside` from which every word repeats the word `period`
    /// places earlier, for some phrase length up to `maximumLoopPhraseLength`,
    /// with at least one full extra repetition of that phrase (and never fewer
    /// than two words) past the window. `outside.count` when there is no loop.
    ///
    /// One word past the window is never a loop, even when it matches a word
    /// before it: "go to the store the" keeps its last word.
    private func loopContinuationStart(inside: [TranscriptWord], outside: [TranscriptWord]) -> Int {
        let keys = (inside + outside).map(Self.key)
        for start in 0..<outside.count {
            let tailStart = inside.count + start
            let tailLength = outside.count - start
            guard tailLength >= 2 else { break }
            for period in 1...max(1, maximumLoopPhraseLength) where tailLength >= period && tailStart >= period {
                let isLoop = (tailStart..<keys.count).allSatisfy { index in
                    !keys[index].isEmpty && keys[index] == keys[index - period]
                }
                if isLoop { return start }
            }
        }
        return outside.count
    }

    private static func key(_ word: TranscriptWord) -> String {
        String(word.text.lowercased().unicodeScalars.filter {
            CharacterSet.alphanumerics.contains($0) || $0 == "'"
        })
    }
}

import Foundation
import Testing
@testable import EarsCore

// Regression coverage: live and whole-file passes must not be interleaved.
// Synthetic tokens preserve overlap and repetition without private speech.

private func candidate(_ text: String, _ start: Double, _ end: Double, words: Bool) -> TranscriptSegment {
    var segment = TranscriptSegment(source: .me, startOffset: start, endOffset: end, text: text, isFinal: true)
    guard words else { return segment }
    let tokens = text.split(separator: " ").map(String.init)
    let step = (end - start) / Double(tokens.count)
    segment.words = tokens.enumerated().map { index, token in
        TranscriptWord(
            text: (index == 0 ? "" : " ") + token,
            startOffset: start + step * Double(index),
            endOffset: start + step * Double(index + 1),
            probability: 0.9
        )
    }
    return segment
}

private func normalizedWords(_ segments: [TranscriptSegment]) -> [String] {
    segments.flatMap { segment in
        segment.text.lowercased().split(whereSeparator: \.isWhitespace).map { token in
            String(token.unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) || $0 == "'" })
        }
    }.filter { !$0.isEmpty }
}

private func repeatedBigrams(_ words: [String]) -> [String] {
    guard words.count >= 4 else { return [] }
    var result: [String] = []
    for index in 0..<(words.count - 3) {
        let repeated = words[index] == words[index + 2] && words[index + 1] == words[index + 3]
        if repeated { result.append("\(words[index]) \(words[index + 1])") }
    }
    return result
}

@Test(arguments: [true, false])
func overlappingLiveHypothesesAreReplacedByTheAuthoritativePass(withWordTimings: Bool) {
    let reconciler = TranscriptReconciler()

    let overlappingWords = reconciler.reconcile(
        stabilized: [
            candidate("token035 token039 token038.", 19.786, 20.936, words: withWordTimings),
            candidate("token011 token039 token038.", 21.836, 22.896, words: withWordTimings),
        ],
        authoritative: [
            candidate("token035 token036 token037 token038 token011.", 19.920, 22.520, words: withWordTimings),
            candidate("token029 token039 token038.", 22.200, 22.860, words: withWordTimings),
        ]
    )
    #expect(overlappingWords.map(\.text) == ["token035 token036 token037 token038 token011.", "token029 token039 token038."])

    let repeatedTail = reconciler.reconcile(
        stabilized: [
            candidate("token023 token029 token058 token059, token060 token126 token062 token012 token028.", 44.419, 47.439, words: withWordTimings),
            candidate("token060 token035 token061 token062 token012 token028", 46.107, 47.427, words: withWordTimings),
        ],
        authoritative: [
            candidate("token023 token029 token058 token059, token060 token035 token061 token062 token012 token028.", 44.420, 47.440, words: withWordTimings),
        ]
    )
    #expect(repeatedTail.map(\.text) == ["token023 token029 token058 token059, token060 token035 token061 token062 token012 token028."])

    let overlappingSegments = reconciler.reconcile(
        stabilized: [
            candidate("token009 token040 token077, token009 token023 token071 token078", 62.007, 64.097, words: withWordTimings),
            candidate("token009 token040 token077, token009 token023 token071 token078,", 62.117, 64.297, words: withWordTimings),
            candidate("token009 token023 token079 token080 token010 token063 token037 token001 token081.", 65.007, 67.857, words: withWordTimings),
            candidate("token009 token040 token061 token082 token001 token063 token083 token001 token072", 69.040, 72.060, words: withWordTimings),
            candidate("token001 token063 token083 token001 token072 token073.", 70.200, 72.480, words: withWordTimings),
        ],
        authoritative: [
            candidate("token009 token040 token077, token009 token023 token071 token072 token073.", 62.030, 64.380, words: withWordTimings),
            candidate("token078 token009 token023 token079 token080 token010 token063 token037 token001 token081 token009 token040 token061 token082 token001 token063 token083", 63.800, 71.280, words: withWordTimings),
            candidate("token001 token072 token073. token009 token004 token084 token085 token086 token087 token088 token060 token026 token089 token067.", 71.570, 76.180, words: withWordTimings),
        ]
    )
    #expect(overlappingSegments.map(\.text) == [
        "token009 token040 token077, token009 token023 token071 token072 token073.",
        "token078 token009 token023 token079 token080 token010 token063 token037 token001 token081 token009 token040 token061 token082 token001 token063 token083",
        "token001 token072 token073. token009 token004 token084 token085 token086 token087 token088 token060 token026 token089 token067.",
    ])
}

private func fixtureSegments(authoritative: Bool) -> [TranscriptSegment] {
    StitchingFixture.candidates
        .filter { $0.isAuthoritative == authoritative }
        .map { candidate($0.text, $0.start, $0.end, words: false) }
}

@Test func syntheticSessionReconcilesToTheAuthoritativePass() {
    let live = fixtureSegments(authoritative: false)
    let whole = fixtureSegments(authoritative: true)
    let result = TranscriptReconciler().reconcile(stabilized: live, authoritative: whole)

    // Every authoritative segment survives untouched and in order.
    #expect(result.filter { whole.contains($0) } == whole)

    // Live text survives only where the authoritative pass produced nothing.
    let survivors = result.filter { !whole.contains($0) }
    for survivor in survivors {
        let overlapping = whole.filter {
            min($0.endOffset, survivor.endOffset) - max($0.startOffset, survivor.startOffset)
                > TranscriptReconciler.coverageTolerance
        }
        #expect(overlapping.isEmpty, "\(survivor.text) overlaps \(overlapping.map(\.text))")
    }
    #expect(survivors.count <= 3, "Unexpected live survivors: \(survivors.map(\.text))")

    // Nothing is repeated at candidate boundaries beyond what the authoritative
    // decoder itself produced.
    #expect(repeatedBigrams(normalizedWords(result)) == repeatedBigrams(normalizedWords(whole)))
}

@Test func syntheticSessionSpeakerTurnsDoNotSplitAtStitchingSeams() {
    let live = fixtureSegments(authoritative: false)
    let whole = fixtureSegments(authoritative: true)
    let reconciled = TranscriptReconciler().reconcile(stabilized: live, authoritative: whole)
    let attributed = SpeakerAttributor.align(
        reconciled,
        to: StitchingFixture.diarizationRanges,
        tentative: false,
        diarizedSource: .me
    )
    for turn in attributed {
        print("[\(String(format: "%6.2f", turn.startOffset))] \(turn.speakerAssignment?.speakerID ?? "-"): \(turn.text)")
    }
    // The three duplicated spans from TSK-209 each sit inside one turn.
    for (start, end) in [(19.7, 23.0), (44.4, 47.5), (62.0, 72.5)] {
        let turns = attributed.filter { $0.endOffset > start && $0.startOffset < end }
        #expect(turns.count == 1, "\(start)–\(end) s split across \(turns.map(\.text))")
    }
}

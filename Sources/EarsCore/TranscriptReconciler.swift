import Foundation

public struct TranscriptReconciler: Sendable {
    public init() {}

    public func reconcile(stabilized: [TranscriptSegment], authoritative: [TranscriptSegment]) -> [TranscriptSegment] {
        AudioSource.allCases.flatMap { source in
            reconcileSource(
                stabilized.filter { $0.source == source },
                authoritative.filter { $0.source == source }
            )
        }.sorted {
            if $0.segment.startOffset != $1.segment.startOffset {
                return $0.segment.startOffset < $1.segment.startOffset
            }
            if $0.segment.source != $1.segment.source {
                return $0.segment.source.rawValue < $1.segment.source.rawValue
            }
            if $0.order != $1.order { return $0.order < $1.order }
            return $0.sequence < $1.sequence
        }.map(\.segment)
    }

    private struct Token {
        let raw: String
        let normalized: String
        let word: TranscriptWord?
    }

    private struct Fragment {
        let segment: TranscriptSegment
        // A sorting hint only: never fabricate word timestamps for old sessions.
        let order: TimeInterval
        let sequence: Int
    }

    private func reconcileSource(_ live: [TranscriptSegment], _ whole: [TranscriptSegment]) -> [Fragment] {
        let live = live.sorted { $0.startOffset < $1.startOffset }
        let whole = whole.sorted { $0.startOffset < $1.startOffset }
        let liveTokens = live.map { tokens($0) }
        let wholeTokens = whole.map { tokens($0) }
        var keepLive = liveTokens.map { Array(repeating: true, count: $0.count) }
        var keepWhole = wholeTokens.map { Array(repeating: true, count: $0.count) }
        var usedWhole = wholeTokens.map { Array(repeating: false, count: $0.count) }
        var liveBreaks = live.map { _ in Set<Int>() }
        var wholeBreaks = whole.map { _ in Set<Int>() }
        var liveOrder = live.indices.map { tokenOrder(live[$0], tokens: liveTokens[$0]) }
        let wholeOrder = whole.indices.map { tokenOrder(whole[$0], tokens: wholeTokens[$0]) }

        for li in live.indices {
            let stable = live[li]
            // Align against all overlapping authoritative segments, including
            // already partially matched segments. Never consume a whole segment
            // merely because a shorter hypothesis matches part of it.
            let candidates: [(segment: Int, token: Int)] = whole.indices.flatMap { ai -> [(segment: Int, token: Int)] in
                guard min(stable.endOffset, whole[ai].endOffset)
                    > max(stable.startOffset, whole[ai].startOffset) else { return [] }
                return wholeTokens[ai].indices.compactMap { ti in
                    usedWhole[ai][ti] ? nil : (ai, ti)
                }
            }
            let left = liveTokens[li]
            let right = candidates.map { wholeTokens[$0.segment][$0.token] }
            let pairs = alignment(left, right)
            guard let first = pairs.first, let last = pairs.last else { continue }
            let liveCoverage = Double(pairs.count) / Double(max(1, left.count))
            let authCoverage = Double(pairs.count) / Double(last.1 - first.1 + 1)
            let boundaryMatch = (first.0 == 0 && last.1 == right.count - 1)
                || (last.0 == left.count - 1 && first.1 == 0)
            guard liveCoverage >= 0.60 || boundaryMatch else { continue }
            let preferWhole = (liveCoverage + authCoverage) / 2 >= 0.82

            for (l, r) in pairs {
                let location = candidates[r]
                usedWhole[location.segment][location.token] = true
                if preferWhole { keepLive[li][l] = false }
                else { keepWhole[location.segment][location.token] = false }
            }
            // Equal-length gaps bracketed by matching words are alternate
            // wording (e.g. "starts" / "start"), not prefix/suffix growth.
            // Insertions and unequal gaps remain intact on both sides.
            for index in pairs.indices.dropFirst() {
                let previous = pairs[index - 1]
                let next = pairs[index]
                let leftGap = (previous.0 + 1)..<next.0
                let rightGap = (previous.1 + 1)..<next.1
                guard !leftGap.isEmpty, leftGap.count == rightGap.count else { continue }
                if preferWhole {
                    for token in leftGap { keepLive[li][token] = false }
                }
                for token in rightGap {
                    let location = candidates[token]
                    usedWhole[location.segment][location.token] = true
                    if !preferWhole { keepWhole[location.segment][location.token] = false }
                }
            }
            // Split the opposite segment around an insertion. Otherwise a
            // retained interior word would be appended after a whole phrase.
            for index in pairs.indices.dropFirst() {
                let previous = pairs[index - 1]
                let next = pairs[index]
                if ((previous.0 + 1)..<next.0).contains(where: { keepLive[li][$0] }) {
                    let location = candidates[next.1]
                    wholeBreaks[location.segment].insert(location.token)
                }
                if ((previous.1 + 1)..<next.1).contains(where: {
                    let location = candidates[$0]
                    return keepWhole[location.segment][location.token]
                }) {
                    liveBreaks[li].insert(next.0)
                }
            }
            // Use aligned anchors for ordering fragments, without modifying
            // the retained source timestamps or fabricating word timestamps.
            let anchors = pairs.map { pair in
                let location = candidates[pair.1]
                return (pair.0, wholeOrder[location.segment][location.token])
            }
            for (index, order) in anchors { liveOrder[li][index] = order }
            for index in left.indices where !pairs.contains(where: { $0.0 == index }) {
                let previous = anchors.last { $0.0 < index }
                let next = anchors.first { $0.0 > index }
                let lo = previous?.1 ?? min(stable.startOffset, anchors[0].1) - 0.000_001
                let hi = next?.1 ?? max(stable.endOffset, anchors[anchors.count - 1].1) + 0.000_001
                let startIndex = previous?.0 ?? -1
                let endIndex = next?.0 ?? left.count
                liveOrder[li][index] = lo + (hi - lo) * Double(index - startIndex) / Double(endIndex - startIndex)
            }
        }

        var result: [Fragment] = []
        for index in live.indices {
            result += fragments(live[index], tokens: liveTokens[index], keep: keepLive[index], breaks: liveBreaks[index], order: liveOrder[index], sequence: result.count)
        }
        for index in whole.indices {
            result += fragments(whole[index], tokens: wholeTokens[index], keep: keepWhole[index], breaks: wholeBreaks[index], order: wholeOrder[index], sequence: result.count)
        }
        return result
    }

    // Ordered matching preserves repeated words. Work is bounded to one live
    // segment and its temporal neighbors, rather than a whole-call token matrix.
    private func alignment(_ left: [Token], _ right: [Token]) -> [(Int, Int)] {
        guard !left.isEmpty, !right.isEmpty else { return [] }
        var lengths = Array(repeating: Array(repeating: 0, count: right.count + 1), count: left.count + 1)
        func matches(_ i: Int, _ j: Int) -> Bool {
            guard !left[i].normalized.isEmpty, left[i].normalized == right[j].normalized else { return false }
            if let l = left[i].word, let r = right[j].word {
                return min(l.endOffset, r.endOffset) + 0.75 >= max(l.startOffset, r.startOffset)
            }
            return true
        }
        for i in left.indices.reversed() {
            for j in right.indices.reversed() {
                lengths[i][j] = matches(i, j)
                    ? 1 + lengths[i + 1][j + 1]
                    : max(lengths[i + 1][j], lengths[i][j + 1])
            }
        }
        var result: [(Int, Int)] = []
        var i = 0
        var j = 0
        while i < left.count && j < right.count {
            if matches(i, j) {
                result.append((i, j)); i += 1; j += 1
            } else if lengths[i + 1][j] > lengths[i][j + 1] {
                i += 1
            } else {
                j += 1
            }
        }
        return result
    }

    private func tokens(_ segment: TranscriptSegment) -> [Token] {
        let raw = segment.text.split(whereSeparator: \.isWhitespace).map(String.init)
        let words = segment.words.flatMap { word in
            word.text.split(whereSeparator: \.isWhitespace).map { (normalize(String($0)), word) }
        }
        let wordsMatch = raw.map(normalize) == words.map { $0.0 }
        return raw.enumerated().map { index, text in
            Token(raw: text, normalized: normalize(text), word: wordsMatch ? words[index].1 : nil)
        }
    }

    private func normalize(_ text: String) -> String {
        String(text.lowercased().unicodeScalars.filter {
            CharacterSet.alphanumerics.contains($0) || $0 == "'" || $0 == "\u{2019}"
        })
    }

    private func tokenOrder(_ segment: TranscriptSegment, tokens: [Token]) -> [TimeInterval] {
        tokens.indices.map { index in
            tokens[index].word?.startOffset
                ?? segment.startOffset + (segment.endOffset - segment.startOffset) * Double(index) / Double(tokens.count)
        }
    }

    private func fragments(_ original: TranscriptSegment, tokens: [Token], keep: [Bool], breaks: Set<Int>, order: [TimeInterval], sequence: Int) -> [Fragment] {
        if keep.allSatisfy({ $0 }), breaks.isEmpty {
            return [Fragment(segment: original, order: order.first ?? original.startOffset, sequence: sequence)]
        }
        var result: [Fragment] = []
        var index = 0
        while index < tokens.count {
            guard keep[index] else { index += 1; continue }
            let start = index
            index += 1
            while index < tokens.count && keep[index] && !breaks.contains(index) { index += 1 }
            let retained = tokens[start..<index]
            var segment = original
            segment.id = UUID()
            segment.text = retained.map(\.raw).joined(separator: " ")
            segment.words = retained.compactMap(\.word).reduce(into: []) { words, word in
                if words.last != word { words.append(word) }
            }
            if let first = segment.words.first, let last = segment.words.last {
                segment.startOffset = first.startOffset
                segment.endOffset = last.endOffset
            } else {
                // Legacy transcripts lack word timing. Bound fragment-level
                // estimates to the source range; leave words empty so these
                // estimates can never masquerade as decoder word timestamps.
                segment.startOffset = max(original.startOffset, min(original.endOffset, order[start]))
                segment.endOffset = max(segment.startOffset, min(original.endOffset, index < order.count ? order[index] : original.endOffset))
            }
            result.append(Fragment(segment: segment, order: order[start], sequence: sequence + result.count))
        }
        return result
    }
}

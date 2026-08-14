import Foundation

public enum SessionSearchMatchKind: Equatable, Sendable {
    case all
    case title
    case editedText
    case segment
}

public struct TextMatchRange: Equatable, Sendable {
    public let start: Int
    public let length: Int

    public init(start: Int, length: Int) {
        self.start = start
        self.length = length
    }
}

public struct SessionSearchResult: Identifiable, Equatable, Sendable {
    public var id: UUID { sessionID }
    public let sessionID: UUID
    public let title: String
    public let snippet: String
    public let matchKind: SessionSearchMatchKind
    public let titleMatch: TextMatchRange?
    public let snippetMatch: TextMatchRange?
}

public protocol SessionSearching: Sendable {
    func search(query: String, sessions: [TranscriptSession]) -> [SessionSearchResult]
}

public struct LocalSessionSearcher: SessionSearching {
    private let snippetLength: Int

    public init(snippetLength: Int = 120) {
        self.snippetLength = max(40, snippetLength)
    }

    public func search(query: String, sessions: [TranscriptSession]) -> [SessionSearchResult] {
        let query = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let sorted = sessions.sorted { $0.startedAt > $1.startedAt }
        if query.isEmpty {
            return sorted.map { session in
                let title = displayTitle(session)
                let body = searchableEditedText(session)
                return SessionSearchResult(
                    sessionID: session.id,
                    title: title,
                    snippet: makeSnippet(text: body, match: nil).text,
                    matchKind: .all,
                    titleMatch: nil,
                    snippetMatch: nil
                )
            }
        }

        return sorted.compactMap { session in
            let title = displayTitle(session)
            if let range = matchingRange(of: query, in: title) {
                return SessionSearchResult(
                    sessionID: session.id,
                    title: title,
                    snippet: makeSnippet(text: searchableEditedText(session), match: nil).text,
                    matchKind: .title,
                    titleMatch: offsetRange(range, in: title),
                    snippetMatch: nil
                )
            }

            let editedText = session.userEdits.map(collapseWhitespace)
            if let editedText, let range = matchingRange(of: query, in: editedText) {
                let snippet = makeSnippet(text: editedText, match: range)
                return SessionSearchResult(
                    sessionID: session.id,
                    title: title,
                    snippet: snippet.text,
                    matchKind: .editedText,
                    titleMatch: nil,
                    snippetMatch: snippet.match
                )
            }

            let segments = collapseWhitespace(session.segments.map(\.text).joined(separator: " "))
            if let range = matchingRange(of: query, in: segments) {
                let snippet = makeSnippet(text: segments, match: range)
                return SessionSearchResult(
                    sessionID: session.id,
                    title: title,
                    snippet: snippet.text,
                    matchKind: .segment,
                    titleMatch: nil,
                    snippetMatch: snippet.match
                )
            }
            return nil
        }
    }

    private func displayTitle(_ session: TranscriptSession) -> String {
        let title = session.title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return title.isEmpty ? "Untitled session" : title
    }

    private func searchableEditedText(_ session: TranscriptSession) -> String {
        collapseWhitespace(session.userEdits ?? TranscriptFormatter.format(session.segments))
    }

    private func collapseWhitespace(_ text: String) -> String {
        text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    private func matchingRange(of query: String, in text: String) -> Range<String.Index>? {
        text.range(of: query, options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive])
    }

    private func offsetRange(_ range: Range<String.Index>, in text: String) -> TextMatchRange {
        TextMatchRange(
            start: text.distance(from: text.startIndex, to: range.lowerBound),
            length: text.distance(from: range.lowerBound, to: range.upperBound)
        )
    }

    private func makeSnippet(
        text: String,
        match: Range<String.Index>?
    ) -> (text: String, match: TextMatchRange?) {
        guard !text.isEmpty else { return ("No transcript text", nil) }
        guard text.count > snippetLength else {
            return (text, match.map { offsetRange($0, in: text) })
        }

        let matchStart = match.map { text.distance(from: text.startIndex, to: $0.lowerBound) } ?? 0
        let matchLength = match.map { text.distance(from: $0.lowerBound, to: $0.upperBound) } ?? 0
        let proposedStart = max(0, matchStart - snippetLength / 3)
        let startOffset = min(proposedStart, text.count - snippetLength)
        let endOffset = min(text.count, startOffset + snippetLength)
        let start = text.index(text.startIndex, offsetBy: startOffset)
        let end = text.index(text.startIndex, offsetBy: endOffset)
        let leading = startOffset > 0 ? "…" : ""
        let trailing = endOffset < text.count ? "…" : ""
        let snippet = leading + text[start..<end] + trailing
        let snippetMatch = match.map { _ in
            TextMatchRange(start: leading.count + matchStart - startOffset, length: matchLength)
        }
        return (String(snippet), snippetMatch)
    }
}

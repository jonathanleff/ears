import Foundation

public struct GoogleDriveDocument: Codable, Equatable, Sendable {
    public let id: String
    public let name: String
    public let webViewLink: URL
}

public enum GoogleDriveExportError: LocalizedError, Equatable, Sendable {
    case invalidResponse
    case httpError(status: Int, message: String)
    case malformedResponse

    public var errorDescription: String? {
        switch self {
        case .invalidResponse:
            "Google Drive returned an invalid response. Try exporting again."
        case let .httpError(status, message):
            "Google Drive export failed (\(status)): \(message)"
        case .malformedResponse:
            "Google Drive created no usable document link. Try exporting again."
        }
    }
}

public protocol GoogleDocumentExporting: Sendable {
    func export(title: String, editedText: String, accessToken: String) async throws -> GoogleDriveDocument
}

public struct GoogleDriveDocumentExporter: GoogleDocumentExporting, @unchecked Sendable {
    private let session: URLSession
    private let boundaryProvider: @Sendable () -> String

    public init(
        session: URLSession = .shared,
        boundaryProvider: @escaping @Sendable () -> String = { "ears-\(UUID().uuidString)" }
    ) {
        self.session = session
        self.boundaryProvider = boundaryProvider
    }

    public func export(title: String, editedText: String, accessToken: String) async throws -> GoogleDriveDocument {
        let url = URL(string: "https://www.googleapis.com/upload/drive/v3/files?uploadType=multipart&fields=id,name,webViewLink")!
        let boundary = boundaryProvider()
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
        request.setValue("multipart/related; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        request.httpBody = try multipartBody(boundary: boundary, title: title, editedText: editedText)

        let (data, response) = try await session.data(for: request)
        guard let response = response as? HTTPURLResponse else {
            throw GoogleDriveExportError.invalidResponse
        }
        guard (200..<300).contains(response.statusCode) else {
            throw GoogleDriveExportError.httpError(
                status: response.statusCode,
                message: driveErrorMessage(from: data) ?? HTTPURLResponse.localizedString(forStatusCode: response.statusCode)
            )
        }
        guard let document = try? JSONDecoder().decode(GoogleDriveDocument.self, from: data),
              document.webViewLink.scheme == "https" else {
            throw GoogleDriveExportError.malformedResponse
        }
        return document
    }

    private func multipartBody(boundary: String, title: String, editedText: String) throws -> Data {
        struct Metadata: Encodable {
            let mimeType = "application/vnd.google-apps.document"
            let name: String
        }

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let metadata = try encoder.encode(Metadata(name: title))
        var body = Data()
        body.append(Data("--\(boundary)\r\nContent-Type: application/json; charset=utf-8\r\n\r\n".utf8))
        body.append(metadata)
        body.append(Data("\r\n--\(boundary)\r\nContent-Type: text/plain; charset=utf-8\r\n\r\n".utf8))
        body.append(Data(editedText.utf8))
        body.append(Data("\r\n--\(boundary)--\r\n".utf8))
        return body
    }

    private func driveErrorMessage(from data: Data) -> String? {
        struct ErrorEnvelope: Decodable {
            struct DriveError: Decodable { let message: String }
            let error: DriveError
        }
        return try? JSONDecoder().decode(ErrorEnvelope.self, from: data).error.message
    }
}

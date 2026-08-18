import Foundation
import Testing
@testable import EarsCore

@Suite(.serialized)
struct GoogleDriveDocumentExporterTests {
    @Test func createsNativeGoogleDocumentWithRestrictedAuthenticatedMultipartUpload() async throws {
        // TS-53-7: Google export sends canonical edits as a native Docs import and returns its link.
        let captured = LockedRequest()
        MockURLProtocol.handler = { request in
            captured.set(request, body: requestBody(request))
            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: 200,
                httpVersion: nil,
                headerFields: ["Content-Type": "application/json"]
            )!
            return (response, Data(#"{"id":"doc-1","name":"Weekly sync","webViewLink":"https://docs.google.com/document/d/doc-1/edit"}"#.utf8))
        }
        let exporter = GoogleDriveDocumentExporter(
            session: mockSession(),
            boundaryProvider: { "ears-test-boundary" }
        )

        let document = try await exporter.export(
            title: "Weekly sync",
            editedText: "Café notes\nExact edits ✅",
            accessToken: "access-token"
        )
        let request = try #require(captured.value)
        let body = try #require(captured.body.flatMap { String(data: $0, encoding: .utf8) })

        #expect(request.url?.absoluteString == "https://www.googleapis.com/upload/drive/v3/files?uploadType=multipart&fields=id,name,webViewLink")
        #expect(request.httpMethod == "POST")
        #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer access-token")
        #expect(request.value(forHTTPHeaderField: "Content-Type") == "multipart/related; boundary=ears-test-boundary")
        #expect(body.contains(#""mimeType":"application/vnd.google-apps.document""#))
        #expect(body.contains("Content-Type: text/plain; charset=utf-8\r\n\r\nCafé notes\nExact edits ✅"))
        #expect(document.id == "doc-1")
        #expect(document.webViewLink.absoluteString == "https://docs.google.com/document/d/doc-1/edit")
    }

    @Test func reportsDriveErrorMessageWithoutLeakingToken() async throws {
        // TS-53-8: Drive failures produce an actionable typed error without credential disclosure.
        MockURLProtocol.handler = { request in
            let response = HTTPURLResponse(url: request.url!, statusCode: 403, httpVersion: nil, headerFields: nil)!
            return (response, Data(#"{"error":{"message":"Drive access was denied"}}"#.utf8))
        }
        let exporter = GoogleDriveDocumentExporter(session: mockSession())

        await #expect(throws: GoogleDriveExportError.httpError(status: 403, message: "Drive access was denied")) {
            try await exporter.export(title: "Denied", editedText: "Text", accessToken: "secret-token")
        }
    }

    @Test func rejectsMalformedSuccessfulDriveResponse() async throws {
        // TS-53-9: A nominal 2xx response without a usable document link is not reported as success.
        MockURLProtocol.handler = { request in
            let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            return (response, Data(#"{"id":"doc-1","name":"Missing link"}"#.utf8))
        }
        let exporter = GoogleDriveDocumentExporter(session: mockSession())

        await #expect(throws: GoogleDriveExportError.malformedResponse) {
            try await exporter.export(title: "Malformed", editedText: "Text", accessToken: "token")
        }
    }

    private func mockSession() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [MockURLProtocol.self]
        return URLSession(configuration: configuration)
    }

}

private final class LockedRequest: @unchecked Sendable {
    private let lock = NSLock()
    private var request: URLRequest?
    private var requestBody: Data?

    var value: URLRequest? {
        lock.withLock { request }
    }

    var body: Data? {
        lock.withLock { requestBody }
    }

    func set(_ request: URLRequest, body: Data?) {
        lock.withLock {
            self.request = request
            requestBody = body
        }
    }
}

private func requestBody(_ request: URLRequest) -> Data? {
    if let body = request.httpBody { return body }
    guard let stream = request.httpBodyStream else { return nil }
    stream.open()
    defer { stream.close() }
    var data = Data()
    var buffer = [UInt8](repeating: 0, count: 4_096)
    while stream.hasBytesAvailable {
        let count = stream.read(&buffer, maxLength: buffer.count)
        guard count > 0 else { break }
        data.append(buffer, count: count)
    }
    return data
}

private final class MockURLProtocol: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) static var handler: ((URLRequest) throws -> (HTTPURLResponse, Data))?

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        do {
            let handler = try #require(Self.handler)
            let (response, data) = try handler(request)
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}
}

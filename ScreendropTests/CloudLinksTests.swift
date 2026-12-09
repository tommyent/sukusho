import Foundation
import Testing

/// A stand-in Worker: answers each request from the test's route and records it.
nonisolated private final class LinksURLProtocol: URLProtocol, @unchecked Sendable {
    typealias Route = @Sendable (URLRequest) -> (Int, String)

    private static let lock = NSLock()
    nonisolated(unsafe) private static var route: Route = { _ in (500, "") }
    nonisolated(unsafe) private static var recorded: [String] = []

    static func configure(_ route: @escaping Route) {
        lock.withLock { self.route = route; recorded = [] }
    }
    /// "METHOD path?query" of each request, in order.
    static var calls: [String] { lock.withLock { recorded } }
    static var session: URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [LinksURLProtocol.self]
        return URLSession(configuration: config)
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let reply = Self.lock.withLock {
            let url = request.url!
            Self.recorded.append((request.httpMethod ?? "") + " " + url.path + (url.query.map { "?" + $0 } ?? ""))
            return Self.route(request)
        }
        let response = HTTPURLResponse(url: request.url!, statusCode: reply.0, httpVersion: nil,
                                       headerFields: ["Content-Type": "application/json"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(reply.1.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

@Suite(.serialized)
struct CloudLinksTests {
    static let worker = "https://share.example.com"

    // MARK: Bug 9

    /// An upload the Worker no longer has (expired, or deleted from the other Mac) was already deleted.
    @Test func aDeleteTheWorkerAnswersNotFoundCountsAsDeleted() async throws {
        LinksURLProtocol.configure { _ in (404, #"{"error":"Upload not found"}"#) }
        try await CloudUploadList.delete(uploadID: "gone1", workerBase: Self.worker, token: "t", session: LinksURLProtocol.session)
        #expect(LinksURLProtocol.calls == ["DELETE /api/upload/gone1"])

        LinksURLProtocol.configure { _ in (200, #"{"deleted":true}"#) }
        try await CloudUploadList.delete(uploadID: "live1", workerBase: Self.worker, token: "t", session: LinksURLProtocol.session)
    }

    @Test func aDeleteTheWorkerRefusesStillFails() async {
        for status in [401, 500] {
            LinksURLProtocol.configure { _ in (status, #"{"error":"no"}"#) }
            await #expect(throws: CloudUploadError.self) {
                try await CloudUploadList.delete(uploadID: "x1", workerBase: Self.worker, token: "t", session: LinksURLProtocol.session)
            }
        }
    }
}

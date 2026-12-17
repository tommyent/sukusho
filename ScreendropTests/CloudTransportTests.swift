import Foundation
import Network
import Testing

private nonisolated final class TransferURLProtocol: URLProtocol, @unchecked Sendable {
    static var session: URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [Self.self]
        return URLSession(configuration: configuration)
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let url = request.url!
        let mode = url.lastPathComponent
        var headers = [String: String]()
        if mode == "short" { headers["Content-Length"] = "1" }
        if mode == "declared-large" { headers["Content-Length"] = "100" }
        if mode == "held" { headers["Content-Length"] = String(128 << 10) }
        let response = HTTPURLResponse(url: url, statusCode: mode == "error" ? 500 : 200, httpVersion: nil, headerFields: headers)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        if mode == "held" {
            client?.urlProtocol(self, didLoad: Data(repeating: 65, count: 64 << 10))
            return
        }
        client?.urlProtocol(self, didLoad: Data("ABCD".utf8))
        if mode == "over" || mode == "short" { client?.urlProtocol(self, didLoad: Data("E".utf8)) }
        if mode == "error" { client?.urlProtocol(self, didLoad: Data(repeating: 120, count: 50_000)) }
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

/// Answers each PUT on this Mac with the next status, and notes which connection it came on.
private nonisolated final class PartServer: @unchecked Sendable {
    private let queue = DispatchQueue(label: "PartServer")
    private let listener: NWListener
    private var statuses: [Int]
    private var connections = 0
    private var seen: [Int] = []

    /// The connection each request came on, 1 for the first.
    var requests: [Int] { queue.sync { seen } }

    init(statuses: [Int]) throws {
        self.statuses = statuses
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        listener = try NWListener(using: parameters)
    }

    func start() async throws -> URL {
        listener.newConnectionHandler = { [self] connection in
            connections += 1
            let number = connections
            connection.start(queue: queue)
            read(connection, number, Data())
        }
        let port = try await withCheckedThrowingContinuation { (ready: CheckedContinuation<UInt16, Error>) in
            listener.stateUpdateHandler = { [listener] state in
                switch state {
                case .ready: ready.resume(returning: listener.port!.rawValue)
                case .failed(let error): ready.resume(throwing: error)
                default: return
                }
                listener.stateUpdateHandler = nil
            }
            listener.start(queue: queue)
        }
        return URL(string: "http://127.0.0.1:\(port)/part")!
    }

    func stop() { listener.cancel() }

    private func read(_ connection: NWConnection, _ number: Int, _ buffered: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 1 << 16) { [self] data, _, done, error in
            guard let data, error == nil else { return connection.cancel() }
            let all = buffered + data
            guard let head = all.range(of: Data("\r\n\r\n".utf8)) else { return read(connection, number, all) }
            let length = String(decoding: all[..<head.lowerBound], as: UTF8.self).lowercased().split(separator: "\r\n")
                .first { $0.hasPrefix("content-length:") }.flatMap { Int($0.dropFirst(15).trimmingCharacters(in: .whitespaces)) } ?? 0
            guard all.count - all.distance(from: all.startIndex, to: head.upperBound) >= length else { return read(connection, number, all) }
            seen.append(number)
            let status = statuses.isEmpty ? 200 : statuses.removeFirst()
            if status == 0 { return connection.cancel() }
            connection.send(content: Data("HTTP/1.1 \(status) X\r\nContent-Length: 2\r\nConnection: keep-alive\r\n\r\nok".utf8),
                            completion: .contentProcessed { _ in })
            if !done { read(connection, number, Data()) }
        }
    }
}

struct CloudTransportTests {
    /// The upload token rides on every request to the Worker's address, so an address typed with `http://` is asked
    /// over https. Only a Worker on this Mac, as `wrangler dev` runs one, stays on http.
    @Test func aWorkerAddressIsAskedOverHTTPSUnlessItIsThisMac() {
        #expect(CloudTransport.workerBase(" share.example.com/ ") == "https://share.example.com")
        #expect(CloudTransport.workerBase("https://share.example.com/") == "https://share.example.com")
        #expect(CloudTransport.workerBase("http://share.example.com") == "https://share.example.com")
        #expect(CloudTransport.workerBase("HTTP://share.example.com:8787/") == "https://share.example.com:8787")
        #expect(CloudTransport.workerBase("httpbin.example.com") == "https://httpbin.example.com")
        for local in ["http://localhost:8787", "http://127.0.0.1:8787", "http://[::1]:8787"] {
            #expect(CloudTransport.workerBase(local + "/") == local)
        }
        // A host that only starts like this Mac's name is not this Mac.
        #expect(CloudTransport.workerBase("http://localhost.example.com") == "https://localhost.example.com")
    }

    /// A dropped part's connection can look open until it times out, about 80 s later (sd-k3z3).
    @Test func aRetriedPartAndTheOnesAfterItUseANewConnection() async throws {
        let server = try PartServer(statuses: [200, 503, 200, 200])
        var request = URLRequest(url: try await server.start())
        defer { server.stop() }
        request.httpMethod = "PUT"
        for _ in 1...3 {
            let (_, response) = try await CloudTransport.uploadPart(request, Data("part".utf8), pause: .milliseconds(1)) { _, _ in }
            #expect((response as? HTTPURLResponse)?.statusCode == 200)
        }
        // Parts 1 and 2 on the first connection, then part 2 again and part 3 on the second.
        #expect(server.requests == [1, 1, 2, 2])
    }

    /// The same when the connection drops with no answer at all, as in sd-k3z3.
    @Test func aPartWhoseConnectionDropsIsSentAgain() async throws {
        let server = try PartServer(statuses: [0, 0, 200])
        var request = URLRequest(url: try await server.start())
        defer { server.stop() }
        request.httpMethod = "PUT"
        let (_, response) = try await CloudTransport.uploadPart(request, Data("part".utf8), pause: .milliseconds(1)) { _, _ in }
        #expect((response as? HTTPURLResponse)?.statusCode == 200)
        #expect(server.requests == [1, 2, 3])
    }

    private static func request(_ name: String) -> URLRequest { URLRequest(url: URL(string: "https://fixture.invalid/" + name)!) }

    @Test func unsplashRedirectsKeepCredentialsOnTheAPIAndAllowItsCDNs() async throws {
        func request(_ url: String) -> URLRequest { URLRequest(url: URL(string: url)!) }
        var original = request("https://api.unsplash.com/photos/one/download")
        original.setValue("Client-ID sample", forHTTPHeaderField: "Authorization")
        let next = try #require(await redirect(request("https://api.unsplash.com:443/other"), from: original, using: UnsplashAPI.api))
        #expect(next.value(forHTTPHeaderField: "Authorization") == "Client-ID sample")
        for target in ["http://api.unsplash.com/p", "https://api.unsplash.com:444/p",
                       "https://api.unsplash.com.invalid/p", "https://images.unsplash.com/p"] {
            #expect(await redirect(request(target), from: original, using: UnsplashAPI.api) == nil)
        }
        let image = request("https://images.unsplash.com/p")
        let cdn = try #require(await redirect(request("https://plus.unsplash.com/p"), from: image, using: UnsplashAPI.images))
        #expect(cdn.value(forHTTPHeaderField: "Authorization") == nil)
        #expect(await redirect(request("https://images.unsplash.com.invalid/p"), from: image, using: UnsplashAPI.images) == nil)
    }

    @Test func freeToUseRedirectsStayOnTheCatalogueOrMediaOrigins() async {
        func request(_ url: String) -> URLRequest { URLRequest(url: URL(string: url)!) }
        let catalogue = request("https://api.freetouse.com/v3/music/tracks")
        let audio = request("https://music.data.freetouse.com/song.mp3")
        #expect(await redirect(request("https://api.freetouse.com/v3/other"), from: catalogue, using: FreeToUseMusicAPI.catalogue) != nil)
        #expect(await redirect(audio, from: catalogue, using: FreeToUseMusicAPI.catalogue) == nil)
        #expect(await redirect(catalogue, from: audio, using: FreeToUseMusicAPI.media) == nil)
        #expect(await redirect(request("https://other.data.freetouse.com/song.mp3"), from: audio, using: FreeToUseMusicAPI.media) != nil)
        for target in ["http://music.data.freetouse.com/p", "https://music.data.freetouse.com:444/p",
                       "https://user@music.data.freetouse.com/p", "https://music.data.freetouse.com.invalid/p"] {
            #expect(await redirect(request(target), from: audio, using: FreeToUseMusicAPI.media) == nil)
        }
    }

    private func redirect(_ target: URLRequest, from original: URLRequest, using policy: CloudTransport.Destinations) async -> URLRequest? {
        let session = TransferURLProtocol.session
        let task = session.dataTask(with: original)
        defer { task.cancel(); session.invalidateAndCancel() }
        let transfer = CloudResponseTransfer(limit: 32, destinations: policy)
        let reply = HTTPURLResponse(url: original.url!, statusCode: 302, httpVersion: nil, headerFields: nil)!
        return await withCheckedContinuation { continuation in
            transfer.urlSession(session, task: task, willPerformHTTPRedirection: reply, newRequest: target) {
                continuation.resume(returning: $0)
            }
        }
    }

    @Test func countsRealBodyBytesAndKeepsOnlyBoundedHTTPDiagnostics() async throws {
        let session = TransferURLProtocol.session
        let (data, _) = try await CloudTransport.data(for: Self.request("exact"), session: session, limit: 4)
        #expect(data == Data("ABCD".utf8))
        for name in ["over", "short", "declared-large"] {
            await #expect(throws: CloudTransport.Failure.tooLarge) {
                _ = try await CloudTransport.data(for: Self.request(name), session: session, limit: 4)
            }
        }
        let (errorBody, error) = try await CloudTransport.data(for: Self.request("error"), session: session)
        #expect((error as? HTTPURLResponse)?.statusCode == 500)
        #expect(errorBody.count == CloudTransport.errorBytes)
        #expect(errorBody.starts(with: Data("ABCD".utf8)))
    }

    @Test func quickLookStartsWhileEightThumbnailsArePending() async throws {
        let session = TransferURLProtocol.session
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        let thumbnails = (0..<8).map { index in
            Task {
                try await CloudTransport.download(for: Self.request("\(index)/held"), session: session,
                                                  limit: CloudTransport.thumbnailBytes, budget: CloudTransport.thumbnails,
                                                  directory: folder) { _, _ in }
            }
        }
        defer { thumbnails.forEach { $0.cancel() } }
        var active = 0
        for _ in 0..<300 {
            let partials = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.fileSizeKey])
            active = try partials.filter { try $0.resourceValues(forKeys: [.fileSizeKey]).fileSize == 64 << 10 }.count
            if active >= 4 { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(active == 4)
        #expect(throws: CloudTransport.Failure.busy) {
            try CloudTransport.thumbnails.reserve(CloudTransport.thumbnailBytes)
            CloudTransport.thumbnails.release(CloudTransport.thumbnailBytes)
        }
        let data = try await withThrowingTaskGroup(of: Data.self) { group in
            group.addTask {
                try await CloudTransport.download(for: Self.request("exact"), session: session,
                                                  limit: CloudTransport.previewBytes) { url, _ in try Data(contentsOf: url) }
            }
            group.addTask {
                try await Task.sleep(for: .seconds(3))
                Issue.record("Quick Look waited for thumbnail transfers")
                throw CancellationError()
            }
            defer { group.cancelAll() }
            return try await group.next()
        }
        #expect(data == Data("ABCD".utf8))
        thumbnails.forEach { $0.cancel() }
        for thumbnail in thumbnails { _ = await thumbnail.result }
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path).isEmpty)
    }

    @Test func cancelsOversizeFilesAndCleansTemporaryFilesAndReservations() async throws {
        let session = TransferURLProtocol.session
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        let limit = 128 << 10
        let budget = CloudTransport.Budget(bytes: limit + 3, transfers: 4)
        let held = Task {
            try await CloudTransport.download(for: Self.request("held"), session: session, limit: limit,
                                              budget: budget, directory: folder) { _, _ in }
        }
        defer { held.cancel() }
        var partialSize = 0
        for _ in 0..<400 {
            let partial = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.fileSizeKey]).first
            partialSize = try partial?.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
            if partialSize == 64 << 10 { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        try #require(partialSize == 64 << 10)
        let queued = Task {
            try await CloudTransport.download(for: Self.request("exact"), session: session, limit: 4,
                                              budget: budget, directory: folder) { url, _ in try Data(contentsOf: url) }
        }
        let cancelledBeforeTransfer = Task {
            try await CloudTransport.download(for: Self.request("exact"), session: session, limit: 4,
                                              budget: budget, directory: folder) { _, _ in }
        }
        cancelledBeforeTransfer.cancel()
        await #expect(throws: CancellationError.self) { try await cancelledBeforeTransfer.value }
        held.cancel()
        await #expect(throws: (any Error).self) { try await held.value }
        #expect(try await queued.value == Data("ABCD".utf8))
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path).isEmpty)

        await #expect(throws: CloudTransport.Failure.tooLarge) {
            try await CloudTransport.download(for: Self.request("over"), session: session, limit: 4,
                                              budget: budget, directory: folder) { _, _ in
                Issue.record("Oversized file reached the consumer")
            }
        }
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path).isEmpty)
        let payload = try await CloudTransport.download(for: Self.request("exact"), session: session, limit: 4,
                                                       budget: budget, directory: folder) { url, _ in try Data(contentsOf: url) }
        #expect(payload == Data("ABCD".utf8))
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path).isEmpty)
    }
}

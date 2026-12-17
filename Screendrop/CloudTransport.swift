import Foundation
import os

nonisolated enum CloudTransport {
    /// The Worker's address as Settings holds it, made into the base every request is built on. The upload token goes
    /// with each request, so the base is https even when the address was typed with `http://`; only a Worker on this
    /// Mac, as `wrangler dev` runs one, keeps http.
    static func workerBase(_ raw: String) -> String {
        let trimmed = raw
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let lowercased = trimmed.lowercased()
        if lowercased.hasPrefix("https://") { return trimmed }
        guard lowercased.hasPrefix("http://") else { return "https://" + trimmed }
        let host = URLComponents(string: trimmed)?.host?.lowercased() ?? ""
        if ["localhost", "127.0.0.1", "::1", "[::1]"].contains(host) { return trimmed }
        return "https://" + trimmed.dropFirst("http://".count)
    }

    static let jsonBytes = 4 << 20
    static let errorBytes = 16 << 10
    static let thumbnailBytes = 64 << 20
    static let previewBytes = 8 << 30
    private static let memory = Budget(bytes: 128 << 20, transfers: 64)
    private static let disk = Budget(bytes: 16 << 30, transfers: 8)
    static let thumbnails = Budget(bytes: 256 << 20, transfers: 4)
    private static let metadataSession = makeSession(resourceTimeout: 120)
    private static let fileSessions = OSAllocatedUnfairLock(initialState: makeSession())
    private static var fileSession: URLSession { fileSessions.withLock { $0 } }

    enum Failure: LocalizedError, Equatable {
        case invalidResponse, destination, tooLarge, busy, pagination

        var errorDescription: String? {
            switch self {
            case .invalidResponse: "The server didn’t send an HTTP response."
            case .destination: "The server tried to send the request to an unexpected address."
            case .tooLarge: "The server’s response exceeds the download limit."
            case .busy: "Too many transfers are in progress. Try again when one finishes."
            case .pagination: "The server’s list exceeds Sukusho’s limit."
            }
        }
    }

    final class Budget: @unchecked Sendable {
        private let lock = NSLock()
        private let bytes: Int
        private let transfers: Int
        private var reserved = 0
        private var active = 0
        private var waiting: [(id: UUID, amount: Int, continuation: CheckedContinuation<Void, Error>)] = []

        init(bytes: Int, transfers: Int) {
            self.bytes = bytes
            self.transfers = transfers
        }

        func reserve(_ amount: Int) throws {
            try lock.withLock {
                guard take(amount) else { throw Failure.busy }
            }
        }

        func waitForReservation(_ amount: Int) async throws {
            let id = UUID()
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                    lock.withLock {
                        if Task.isCancelled { continuation.resume(throwing: CancellationError()) }
                        else if waiting.isEmpty && take(amount) { continuation.resume() }
                        else if amount > bytes || waiting.count >= 128 { continuation.resume(throwing: Failure.busy) }
                        else { waiting.append((id, amount, continuation)) }
                    }
                }
            } onCancel: {
                lock.withLock {
                    guard let index = waiting.firstIndex(where: { $0.id == id }) else { return }
                    waiting.remove(at: index).continuation.resume(throwing: CancellationError())
                    grantWaiting()
                }
            }
        }

        func release(_ amount: Int) {
            lock.withLock {
                reserved -= amount
                active -= 1
                grantWaiting()
            }
        }

        private func grantWaiting() {
            while let next = waiting.first, take(next.amount) {
                waiting.removeFirst().continuation.resume()
            }
        }

        private func take(_ amount: Int) -> Bool {
            guard amount <= bytes - reserved, active < transfers else { return false }
            reserved += amount
            active += 1
            return true
        }
    }

    struct Pages {
        static let maximumPages = 128
        static let maximumItems = 25_000
        private var pages = 0
        private var items = 0
        private var bytes = 0

        mutating func start() throws {
            try Task.checkCancellation()
            guard pages < Self.maximumPages else { throw Failure.pagination }
            pages += 1
        }

        mutating func append(items count: Int, bytes size: Int, pageSize: Int) throws {
            guard count <= pageSize, count <= Self.maximumItems - items, size <= (64 << 20) - bytes else {
                throw Failure.pagination
            }
            items += count
            bytes += size
        }
    }

    struct Destinations: Sendable {
        let allows: @Sendable (URL) -> Bool

        func check(_ url: URL?) -> Bool {
            guard let url, url.scheme?.lowercased() == "https", url.user == nil, url.password == nil,
                  url.port == nil || url.port == 443 else { return false }
            return allows(url)
        }

        func redirect(_ request: URLRequest, from previous: URLRequest?) -> URLRequest? {
            guard check(request.url) else { return nil }
            var request = request
            let sameOrigin = check(previous?.url) && request.url?.host?.lowercased() == previous?.url?.host?.lowercased()
            let authorization = sameOrigin ? previous?.value(forHTTPHeaderField: "Authorization") : nil
            request.setValue(authorization, forHTTPHeaderField: "Authorization")
            return request
        }
    }

    static func data(
        for request: URLRequest, session: URLSession = .shared, limit: Int = jsonBytes,
        destinations: Destinations? = nil, followRedirects: Bool = true, upload: Data? = nil,
        onUpload: (@Sendable (Int64, Int64) -> Void)? = nil
    ) async throws -> (Data, URLResponse) {
        let reservation = max(limit, errorBytes)
        try memory.reserve(reservation)
        defer { memory.release(reservation) }
        let transfer = CloudResponseTransfer(limit: limit, destinations: destinations, followRedirects: followRedirects, onUpload: onUpload)
        let connection = session === URLSession.shared ? (upload == nil ? metadataSession : fileSession) : session
        let response = try await run(request, session: connection, transfer: transfer, upload: upload)
        return (transfer.data, response)
    }

    /// The same PUT can replace its own part in R2, so gateway and network
    /// failures don't discard the parts the upload has already sent.
    static func uploadPart(_ request: URLRequest, _ chunk: Data, pause: Duration = .seconds(2),
                           progress: @escaping @Sendable (Int64, Int64) -> Void) async throws -> (Data, URLResponse) {
        var attempt = 1
        while true {
            try Task.checkCancellation()
            do {
                let result = try await data(for: request, upload: chunk, onUpload: progress)
                guard attempt < 3, let response = result.1 as? HTTPURLResponse,
                      [502, 503, 504].contains(response.statusCode) else { return result }
            } catch let error as URLError where error.code != .cancelled && attempt < 3 {}
            attempt += 1
            // A dropped part's connection can look open until it times out, 79 s later on 2026-12-09: this retry and the
            // parts after it start on a new one. Transfers still running keep the old session until they end.
            fileSessions.withLock { $0 = makeSession() }
            try await Task.sleep(for: pause * attempt)
        }
    }

    /// The temporary file and its budget stay owned here through the caller’s save or decode.
    static func download<Result: Sendable>(
        for request: URLRequest, session: URLSession = .shared, limit: Int,
        destinations: Destinations? = nil, budget: Budget = disk,
        directory: URL = FileManager.default.temporaryDirectory, workingMemory: Int = 0,
        expectedSize: Int? = nil, progress: (@Sendable (Double) -> Void)? = nil,
        use: (URL, HTTPURLResponse) throws -> Result
    ) async throws -> Result {
        try validate(request.url, destinations: destinations)
        try await budget.waitForReservation(limit)
        defer { budget.release(limit) }
        if workingMemory > 0 { try await memory.waitForReservation(workingMemory) }
        defer { if workingMemory > 0 { memory.release(workingMemory) } }
        try Task.checkCancellation()
        let temporary = directory.appending(path: "sukusho-download-\(UUID().uuidString)")
        let manager = FileManager.default
        guard manager.createFile(atPath: temporary.path, contents: nil, attributes: [.posixPermissions: 0o600]) else {
            throw CocoaError(.fileWriteUnknown)
        }
        defer { try? manager.removeItem(at: temporary) }
        let file = try FileHandle(forWritingTo: temporary)
        let transfer = CloudResponseTransfer(limit: limit, destinations: destinations, file: file, expectedSize: expectedSize, progress: progress)
        let connection = session === URLSession.shared ? fileSession : session
        let response = try await run(request, session: connection, transfer: transfer)
        return try use(temporary, response)
    }

    private static func validate(_ url: URL?, destinations: Destinations?) throws {
        if let destinations, !destinations.check(url) { throw Failure.destination }
    }

    private static func makeSession(resourceTimeout: TimeInterval? = nil) -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        if let resourceTimeout { config.timeoutIntervalForResource = resourceTimeout }
        #if DEBUG
        if CloudCheckSeam.isOn, let worker = CloudCheckSeam.worker { config.protocolClasses = [worker] }
        #endif
        return URLSession(configuration: config)
    }

    private static func run(_ request: URLRequest, session: URLSession, transfer: CloudResponseTransfer,
                            upload: Data? = nil) async throws -> HTTPURLResponse {
        try validate(request.url, destinations: transfer.destinations)
        try Task.checkCancellation()
        let task = upload.map { session.uploadTask(with: request, from: $0) } ?? session.dataTask(with: request)
        task.delegate = transfer
        let response = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                transfer.start(task, continuation: continuation)
            }
        } onCancel: { transfer.cancel(task) }
        try Task.checkCancellation()
        return response
    }
}

nonisolated final class CloudResponseTransfer: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    let destinations: CloudTransport.Destinations?
    private let file: FileHandle?
    private let followRedirects: Bool
    private let limit: Int
    private let expectedSize: Int?
    private let progress: (@Sendable (Double) -> Void)?
    private let onUpload: (@Sendable (Int64, Int64) -> Void)?
    private let startLock = NSLock()
    private var started = false
    private var cancelled = false
    // The session’s serial delegate queue owns these after start and until completion.
    private var continuation: CheckedContinuation<HTTPURLResponse, Error>?
    private var response: HTTPURLResponse?
    private var failure: Error?
    private var droppingBody = false
    private var received = 0
    private var lastProgress: ContinuousClock.Instant?
    private(set) var data = Data()

    init(limit: Int, destinations: CloudTransport.Destinations?, followRedirects: Bool = true, file: FileHandle? = nil,
         expectedSize: Int? = nil, progress: (@Sendable (Double) -> Void)? = nil,
         onUpload: (@Sendable (Int64, Int64) -> Void)? = nil) {
        self.limit = limit
        self.destinations = destinations
        self.followRedirects = followRedirects
        self.file = file
        self.expectedSize = expectedSize
        self.progress = progress
        self.onUpload = onUpload
    }

    func start(_ task: URLSessionTask, continuation: CheckedContinuation<HTTPURLResponse, Error>) {
        let shouldCancel = startLock.withLock {
            self.continuation = continuation
            started = true
            return cancelled
        }
        if shouldCancel { task.cancel() } else { task.resume() }
    }

    func cancel(_ task: URLSessionTask) {
        let shouldCancel = startLock.withLock {
            cancelled = true
            return started
        }
        if shouldCancel { task.cancel() }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        guard followRedirects else { completionHandler(nil); return }
        guard let destinations else { completionHandler(request); return }
        let redirect = destinations.redirect(request, from: task.originalRequest)
        if redirect == nil { failure = CloudTransport.Failure.destination }
        completionHandler(redirect)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive reply: URLResponse,
                    completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void) {
        guard let http = reply as? HTTPURLResponse else {
            failure = CloudTransport.Failure.invalidResponse
            completionHandler(.cancel)
            return
        }
        if let destinations, !destinations.check(http.url) { failure = CloudTransport.Failure.destination }
        response = http
        let success = (200..<300).contains(http.statusCode)
        if !success && (file != nil || reply.expectedContentLength > CloudTransport.errorBytes) { droppingBody = true }
        if success && reply.expectedContentLength > limit { failure = CloudTransport.Failure.tooLarge }
        completionHandler(failure == nil && !droppingBody ? .allow : .cancel)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive bytes: Data) {
        guard failure == nil, !droppingBody, let response else { return }
        let success = (200..<300).contains(response.statusCode)
        let maximum = success ? limit : CloudTransport.errorBytes
        guard bytes.count <= maximum - received else {
            if success {
                failure = CloudTransport.Failure.tooLarge
            } else {
                data.append(bytes.prefix(maximum - received))
                droppingBody = true
            }
            dataTask.cancel()
            return
        }
        do {
            if let file { try file.write(contentsOf: bytes) } else { data.append(bytes) }
            received += bytes.count
            if let progress {
                let now = ContinuousClock.now
                if lastProgress.map({ now - $0 >= .milliseconds(100) }) ?? true {
                    let expected = response.expectedContentLength > 0 ? response.expectedContentLength : Int64(expectedSize ?? 0)
                    if expected > 0 { progress(min(1, Double(received) / Double(expected))) }
                    lastProgress = now
                }
            }
        } catch {
            failure = error
            dataTask.cancel()
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didSendBodyData bytesSent: Int64,
                    totalBytesSent: Int64, totalBytesExpectedToSend: Int64) {
        onUpload?(totalBytesSent, totalBytesExpectedToSend)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        do { try file?.close() } catch { failure = failure ?? error }
        if let error = failure ?? (droppingBody ? nil : error) {
            continuation?.resume(throwing: error)
        } else if let response {
            continuation?.resume(returning: response)
        } else {
            continuation?.resume(throwing: CloudTransport.Failure.invalidResponse)
        }
        continuation = nil
    }
}

#if DEBUG
/// scripts/check-cloud-links.swift's way in, compiled only into Debug builds. On only when its script starts the
/// process with SUKUSHO_CLOUD_CHECK_HOME naming the throwaway home under /private/tmp it also gives the process
/// (CFFIXED_USER_HOME), so Sukusho Dev, whose home is the real one, never turns it on. While on, the Keychain is a
/// dictionary in memory, and `worker`, the check's stand-in Worker, answers every Cloud request.
nonisolated enum CloudCheckSeam {
    static let isOn: Bool = {
        guard let home = ProcessInfo.processInfo.environment["SUKUSHO_CLOUD_CHECK_HOME"], home.hasPrefix("/private/tmp/") else {
            return false
        }
        let fixed = URL(fileURLWithPath: NSHomeDirectory()).resolvingSymlinksInPath().path
        return fixed == URL(fileURLWithPath: home).resolvingSymlinksInPath().path
    }()

    /// The stand-in Worker, a URLProtocol the check sets before its first request.
    nonisolated(unsafe) static var worker: AnyClass?

    /// Account → value, label, creation date.
    nonisolated(unsafe) static var keychain: [String: (value: String, label: String, created: Date)] = [:]
}
#endif

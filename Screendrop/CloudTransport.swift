import Foundation

nonisolated enum CloudTransport {
    static let jsonBytes = 4 << 20
    static let errorBytes = 16 << 10
    static let thumbnailBytes = 64 << 20
    static let previewBytes = 8 << 30
    private static let memory = Budget(bytes: 128 << 20, transfers: 64)
    private static let disk = Budget(bytes: 16 << 30, transfers: 8)

    enum Failure: LocalizedError, Equatable {
        case invalidResponse, destination, tooLarge, busy, pagination

        var errorDescription: String? {
            switch self {
            case .invalidResponse: "The server didn’t send an HTTP response."
            case .destination: "The server tried to send the request to an unexpected address."
            case .tooLarge: "The server’s response exceeds the download limit."
            case .busy: "Too many downloads are in progress. Try again when one finishes."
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
                        else if take(amount) { continuation.resume() }
                        else if amount > bytes || waiting.count >= 128 { continuation.resume(throwing: Failure.busy) }
                        else { waiting.append((id, amount, continuation)) }
                    }
                }
            } onCancel: {
                lock.withLock {
                    guard let index = waiting.firstIndex(where: { $0.id == id }) else { return }
                    waiting.remove(at: index).continuation.resume(throwing: CancellationError())
                }
            }
        }

        func release(_ amount: Int) {
            lock.withLock {
                reserved -= amount
                active -= 1
                while let next = waiting.first, take(next.amount) {
                    waiting.removeFirst().continuation.resume()
                }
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
        let response = try await run(request, session: session, transfer: transfer, upload: upload)
        return (transfer.data, response)
    }

    /// The temporary file and its budget stay owned here through the caller’s save or decode.
    static func download<Result: Sendable>(
        for request: URLRequest, session: URLSession = .shared, limit: Int,
        destinations: Destinations? = nil, budget: Budget? = nil,
        directory: URL = FileManager.default.temporaryDirectory, workingMemory: Int = 0,
        waitForBudget: Bool = false,
        expectedSize: Int? = nil, progress: (@Sendable (Double) -> Void)? = nil,
        use: (URL, HTTPURLResponse) throws -> Result
    ) async throws -> Result {
        try validate(request.url, destinations: destinations)
        let budget = budget ?? disk
        if waitForBudget { try await budget.waitForReservation(limit) }
        else { try budget.reserve(limit) }
        defer { budget.release(limit) }
        try Task.checkCancellation()
        if workingMemory > 0 { try memory.reserve(workingMemory) }
        defer { if workingMemory > 0 { memory.release(workingMemory) } }
        let temporary = directory.appending(path: "sukusho-download-\(UUID().uuidString)")
        let manager = FileManager.default
        guard manager.createFile(atPath: temporary.path, contents: nil, attributes: [.posixPermissions: 0o600]) else {
            throw CocoaError(.fileWriteUnknown)
        }
        defer { try? manager.removeItem(at: temporary) }
        let file = try FileHandle(forWritingTo: temporary)
        let transfer = CloudResponseTransfer(limit: limit, destinations: destinations, file: file, expectedSize: expectedSize, progress: progress)
        let response = try await run(request, session: session, transfer: transfer)
        return try use(temporary, response)
    }

    private static func validate(_ url: URL?, destinations: Destinations?) throws {
        if let destinations, !destinations.check(url) { throw Failure.destination }
    }

    private static func run(_ request: URLRequest, session: URLSession, transfer: CloudResponseTransfer,
                            upload: Data? = nil) async throws -> HTTPURLResponse {
        try validate(request.url, destinations: transfer.destinations)
        try Task.checkCancellation()
        let config = session === URLSession.shared ? URLSessionConfiguration.ephemeral : session.configuration
        config.urlCache = nil
        config.timeoutIntervalForResource = transfer.file != nil || upload != nil ? 3_600 : 120
        let connection = URLSession(configuration: config, delegate: transfer, delegateQueue: nil)
        defer { connection.finishTasksAndInvalidate() }
        let task = upload.map { connection.uploadTask(with: request, from: $0) } ?? connection.dataTask(with: request)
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
    let file: FileHandle?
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

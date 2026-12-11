import CoreGraphics
import Darwin
import Foundation
import ImageIO
import OSLog
import UniformTypeIdentifiers

/// Out-of-process worker for Vision OCR (`VNRecognizeTextRequest`, `RecognizeDocumentsRequest`)
/// and Apple Intelligence (`FoundationModels`).
///
/// Running Vision or CoreML even once inside `Sukusho.app` permanently loads
/// `TextRecognition`, `CoreML`, `Espresso`, `Lexicon`, and ~67 MB of ANE weights
/// (~150 MB+ total) that macOS never unloads until the process exits. Hosting those
/// calls in a short-lived `Sukusho --vision-worker` child process keeps batches warm
/// and returns 100% of that memory to the OS once idle for `idleTimeoutSeconds`.
nonisolated enum VisionWorker {
    static let launchFlag = "--vision-worker"
    static let idleTimeoutSeconds: Int32 = 20
    static let responsePrefix = "\u{1E}SUKUSHO_VW:"
    static let logger = Logger(subsystem: "com.tommyent.Sukusho", category: "VisionWorker")

    /// True when this process should route Vision/Intelligence calls through the worker subprocess.
    /// Unit tests run inside `xctest` (not an `.app` bundle), so they fall back to in-process execution.
    static var shouldUseSubprocess: Bool {
        if ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil { return false }
        if CommandLine.arguments.contains(launchFlag) { return false }
        guard Bundle.main.bundleURL.pathExtension == "app",
              let execURL = Bundle.main.executableURL,
              FileManager.default.isExecutableFile(atPath: execURL.path) else {
            return false
        }
        return true
    }

    /// Writes `image` to a disposable PNG file in the temp directory for passing to the worker.
    static func writeTemporaryPNG(_ image: CGImage) -> URL? {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("sukusho-vw-\(UUID().uuidString).png")
        guard let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil) else {
            return nil
        }
        CGImageDestinationAddImage(dest, image, nil)
        guard CGImageDestinationFinalize(dest) else {
            try? FileManager.default.removeItem(at: url)
            return nil
        }
        return url
    }
}

// MARK: - Wire Protocol

nonisolated struct VisionWorkerRect: Codable, Equatable, Sendable {
    let x: Double
    let y: Double
    let width: Double
    let height: Double

    init(_ rect: CGRect) {
        self.x = rect.origin.x
        self.y = rect.origin.y
        self.width = rect.size.width
        self.height = rect.size.height
    }

    var cgRect: CGRect { CGRect(x: x, y: y, width: width, height: height) }
}

nonisolated struct VisionWorkerTextLine: Codable, Equatable, Sendable {
    let text: String
    let box: VisionWorkerRect

    init(_ line: CaptureTextLine) {
        self.text = line.text
        self.box = VisionWorkerRect(line.box)
    }

    var captureTextLine: CaptureTextLine { CaptureTextLine(text: text, box: box.cgRect) }
}

nonisolated struct VisionWorkerRedactionRegion: Codable, Equatable, Sendable {
    let text: String
    let bounds: VisionWorkerRect

    init(_ region: SmartRedactionRegion) {
        self.text = region.text
        self.bounds = VisionWorkerRect(region.bounds)
    }

    var region: SmartRedactionRegion { SmartRedactionRegion(text: text, bounds: bounds.cgRect) }
}

nonisolated enum VisionWorkerDocumentBlock: Codable, Equatable, Sendable {
    case paragraph(String)
    case list([ListItem])
    case table([[String]])

    struct ListItem: Codable, Equatable, Sendable {
        let marker: String
        let text: String
    }

    init(_ block: CapturedTextBlock) {
        switch block {
        case .paragraph(let text):
            self = .paragraph(text)
        case .list(let items):
            self = .list(items.map { ListItem(marker: $0.marker, text: $0.text) })
        case .table(let rows):
            self = .table(rows)
        }
    }

    var capturedTextBlock: CapturedTextBlock {
        switch self {
        case .paragraph(let text): .paragraph(text)
        case .list(let items): .list(items.map { (marker: $0.marker, text: $0.text) })
        case .table(let rows): .table(rows)
        }
    }
}

nonisolated enum VisionWorkerRequest: Codable, Equatable, Sendable {
    /// Recognizes text lines in an image on disk.
    /// When `tiled` is true, decodes at `CaptureTextIndexPlan.readingSize` and tiles tall captures.
    case recognizeLines(filePath: String, maxPixelSize: Int?, tiled: Bool)
    /// Recognizes Capture Text (document blocks when tables/lists are present, else plain text).
    case captureText(filePath: String, area: VisionWorkerRect?)
    /// Recognizes sensitive text regions for Smart Redaction.
    case smartRedaction(filePath: String)
    /// Runs Apple Intelligence (`FoundationModels`) to title/categorize a capture.
    case describe(
        paragraphs: [String],
        transcript: String?,
        source: CaptureSource?,
        isVideo: Bool,
        imagePath: String?,
        maxImageSize: Int
    )
    /// Lightweight health check for tests.
    case ping
}

nonisolated enum VisionWorkerResponse: Codable, Equatable, Sendable {
    case lines([VisionWorkerTextLine]?)
    case captureText(blocks: [VisionWorkerDocumentBlock]?, plainText: String?)
    case redactions([VisionWorkerRedactionRegion])
    case described(insight: CaptureInsight?, retryLater: Bool)
    case pong
    case error(String)
}

// MARK: - Server (Worker Subprocess Entry Point)

nonisolated enum VisionWorkerServer {
    /// Main loop for `Sukusho --vision-worker`. Reads newline-delimited JSON requests from `stdin`,
    /// writes prefixed JSON responses to `stdout`, and exits after `idleTimeoutSeconds` of inactivity
    /// or immediately on `stdin` EOF.
    static func run(idleTimeoutSeconds: Int32 = VisionWorker.idleTimeoutSeconds) {
        // Ignore SIGPIPE so a parent closing stdout mid-write exits quietly without a crash log.
        Darwin.signal(SIGPIPE, SIG_IGN)
        // Never register with AppKit / WindowServer. Just service stdin until EOF or idle timeout.
        let encoder = JSONEncoder()
        let decoder = JSONDecoder()
        var pending = Data()
        var buffer = [UInt8](repeating: 0, count: 65_536)

        while true {
            // Drain any complete line already buffered before waiting in poll().
            if let newline = pending.firstIndex(of: 0x0A) {
                let lineData = pending.prefix(upTo: newline)
                pending.removeSubrange(...newline)
                if !lineData.isEmpty {
                    let response = executeLine(Data(lineData), decoder: decoder)
                    writeResponse(response, encoder: encoder)
                }
                continue
            }

            var pfd = pollfd(fd: STDIN_FILENO, events: Int16(POLLIN), revents: 0)
            let timeoutMs = idleTimeoutSeconds > 0 ? idleTimeoutSeconds * 1000 : -1
            let ready = Darwin.poll(&pfd, 1, timeoutMs)
            if ready == 0 {
                // Idle timeout expired: exit cleanly so macOS reclaims Vision/CoreML/ANE memory.
                return
            }
            if ready < 0 {
                if errno == EINTR { continue }
                return
            }
            if (pfd.revents & Int16(POLLIN)) != 0 {
                let n = Darwin.read(STDIN_FILENO, &buffer, buffer.count)
                if n <= 0 {
                    // Parent closed stdin or exited.
                    return
                }
                pending.append(contentsOf: buffer[0..<n])
            } else if (pfd.revents & Int16(POLLHUP | POLLERR | POLLNVAL)) != 0 {
                return
            }
        }
    }

    private static func executeLine(_ lineData: Data, decoder: JSONDecoder) -> VisionWorkerResponse {
        guard let request = try? decoder.decode(VisionWorkerRequest.self, from: lineData) else {
            return .error("invalid request payload")
        }
        let box = ResponseBox()
        let semaphore = DispatchSemaphore(value: 0)
        Task.detached(priority: .userInitiated) {
            box.response = await handle(request)
            semaphore.signal()
        }
        semaphore.wait()
        return box.response ?? .error("worker produced no response")
    }

    private static func writeResponse(_ response: VisionWorkerResponse, encoder: JSONEncoder) {
        guard let json = try? encoder.encode(response),
              var payload = VisionWorker.responsePrefix.data(using: .utf8) else { return }
        payload.append(json)
        payload.append(0x0A)
        payload.withUnsafeBytes { raw in
            guard var base = raw.baseAddress else { return }
            var remaining = raw.count
            while remaining > 0 {
                let written = Darwin.write(STDOUT_FILENO, base, remaining)
                if written <= 0 {
                    if written < 0 && errno == EINTR { continue }
                    return
                }
                base = base.advanced(by: written)
                remaining -= written
            }
        }
    }

    private final class ResponseBox: @unchecked Sendable {
        var response: VisionWorkerResponse?
    }

    /// Executes one worker request in-process (used inside the worker subprocess and unit tests).
    static func handle(_ request: VisionWorkerRequest) async -> VisionWorkerResponse {
        switch request {
        case .ping:
            return .pong

        case .recognizeLines(let filePath, let maxPixelSize, let tiled):
            let url = URL(fileURLWithPath: filePath)
            let lines: [CaptureTextLine]? = autoreleasepool {
                guard let image = decodeImage(at: url, maxPixelSize: maxPixelSize, useReadingSize: tiled) else {
                    return nil
                }
                if tiled {
                    var pieces: [(tile: CaptureTextTiling.Tile, lines: [CaptureTextLine])] = []
                    for tile in CaptureTextTiling.tiles(width: image.width, height: image.height) {
                        guard let piece = image.cropping(to: tile.rect),
                              let tileLines = try? ImageTextRecognizer.recognizeLinesInProcess(in: piece) else {
                            return nil
                        }
                        pieces.append((tile, tileLines))
                    }
                    return CaptureTextTiling.merge(pieces, width: image.width, height: image.height)
                } else {
                    return try? ImageTextRecognizer.recognizeLinesInProcess(in: image)
                }
            }
            return .lines(lines?.map(VisionWorkerTextLine.init))

        case .captureText(let filePath, let area):
            let url = URL(fileURLWithPath: filePath)
            let readable: CGImage? = autoreleasepool {
                CapturedDocumentText.readableImage(at: url, area: area?.cgRect)
            }
            guard let readable else {
                return .captureText(blocks: nil, plainText: nil)
            }
            if let blocks = await CapturedDocumentText.structuredBlocksInProcess(in: readable) {
                return .captureText(blocks: blocks.map(VisionWorkerDocumentBlock.init), plainText: nil)
            }
            let plain: String? = autoreleasepool {
                guard let lines = try? ImageTextRecognizer.recognizeLinesInProcess(in: readable) else { return nil }
                return lines.map(\.text).joined(separator: "\n")
            }
            return .captureText(blocks: nil, plainText: plain)

        case .smartRedaction(let filePath):
            let url = URL(fileURLWithPath: filePath)
            let regions = autoreleasepool {
                SmartRedactionRecognizer.recognizeSensitiveRegionsInProcess(at: url)
            }
            return .redactions(regions.map(VisionWorkerRedactionRegion.init))

        case .describe(let paragraphs, let transcript, let source, let isVideo, let imagePath, let maxImageSize):
            let image: CGImage? = imagePath.flatMap { path in
                autoreleasepool {
                    decodeImage(at: URL(fileURLWithPath: path), maxPixelSize: maxImageSize, useReadingSize: false)
                }
            }
            let outcome = await CaptureIntelligence.describeInProcess(
                paragraphs: paragraphs,
                transcript: transcript,
                source: source,
                isVideo: isVideo,
                image: image
            )
            switch outcome {
            case .later:
                return .described(insight: nil, retryLater: true)
            case .insight(let insight):
                return .described(insight: insight, retryLater: false)
            }
        }
    }

    private static func decodeImage(at url: URL, maxPixelSize: Int?, useReadingSize: Bool) -> CGImage? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary) else {
            return nil
        }
        let targetMax: Int?
        if useReadingSize {
            let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
            let w = properties?[kCGImagePropertyPixelWidth] as? Int ?? 0
            let h = properties?[kCGImagePropertyPixelHeight] as? Int ?? 0
            let reading = CaptureTextIndexPlan.readingSize(width: w, height: h)
            targetMax = maxPixelSize.map { min($0, reading) } ?? reading
        } else {
            targetMax = maxPixelSize
        }

        if let targetMax {
            return CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceShouldCache: false,
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: max(1, targetMax),
            ] as CFDictionary)
        }
        return ScreenshotImageLoader.uprightImage(at: url)
    }
}

// MARK: - Client (Main App Actor)

/// Manages a single on-demand `Sukusho --vision-worker` subprocess.
/// Serializes requests so at most one worker runs at a time, and lets the worker
/// auto-exit after `VisionWorker.idleTimeoutSeconds` of inactivity.
actor VisionWorkerClient {
    static let shared = VisionWorkerClient()

    private struct Connection {
        let process: Process
        let stdin: FileHandle
        let stdout: FileHandle
        var readBuffer = Data()
    }

    private var connection: Connection?
    private let processLock = NSLock()
    private nonisolated(unsafe) var liveProcess: Process?
    private let executableURLProvider: @Sendable () -> URL?
    private let extraArguments: [String]
    private let ioQueue = DispatchQueue(label: "com.tommyent.Sukusho.VisionWorkerIO", qos: .utility)

    init(
        executableURLProvider: @escaping @Sendable () -> URL? = { Bundle.main.executableURL },
        extraArguments: [String] = [VisionWorker.launchFlag]
    ) {
        self.executableURLProvider = executableURLProvider
        self.extraArguments = extraArguments
    }

    /// Sends one request to the worker subprocess, retrying once if the previous worker just hit its idle exit.
    func send(_ request: VisionWorkerRequest) async -> VisionWorkerResponse? {
        for attempt in 0..<2 {
            guard !Task.isCancelled else { return nil }
            guard let conn = ensureConnection() else { return nil }
            if let response = await perform(request, on: conn) {
                return response
            }
            teardownConnection()
            if attempt == 0 { continue }
        }
        return nil
    }

    /// Terminates any running worker subprocess (called on app termination).
    func shutdown() {
        teardownConnection()
    }

    /// Synchronous best-effort termination for `applicationWillTerminate`.
    nonisolated func terminateImmediately() {
        let proc: Process? = processLock.withLock {
            let p = liveProcess
            liveProcess = nil
            return p
        }
        if let proc, proc.isRunning {
            proc.terminate()
        }
    }

    private func ensureConnection() -> Connection? {
        if let existing = connection, existing.process.isRunning {
            return existing
        }
        teardownConnection()
        guard let execURL = executableURLProvider() else { return nil }
        let process = Process()
        process.executableURL = execURL
        process.arguments = extraArguments
        let stdinPipe = Pipe()
        let stdoutPipe = Pipe()
        process.standardInput = stdinPipe
        process.standardOutput = stdoutPipe
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
        } catch {
            VisionWorker.logger.error("Failed to launch vision worker: \(error.localizedDescription, privacy: .public)")
            return nil
        }
        let conn = Connection(
            process: process,
            stdin: stdinPipe.fileHandleForWriting,
            stdout: stdoutPipe.fileHandleForReading
        )
        _ = Darwin.fcntl(conn.stdin.fileDescriptor, F_SETNOSIGPIPE, 1)
        connection = conn
        processLock.withLock { liveProcess = process }
        return conn
    }

    private func teardownConnection() {
        guard let conn = connection else { return }
        connection = nil
        processLock.withLock {
            if liveProcess === conn.process { liveProcess = nil }
        }
        try? conn.stdin.close()
        try? conn.stdout.close()
        if conn.process.isRunning {
            conn.process.terminate()
        }
    }

    private func perform(_ request: VisionWorkerRequest, on conn: Connection) async -> VisionWorkerResponse? {
        guard var encoded = try? JSONEncoder().encode(request) else { return nil }
        encoded.append(0x0A)
        let writeFD = conn.stdin.fileDescriptor
        let readFD = conn.stdout.fileDescriptor
        let process = conn.process
        let queue = ioQueue
        let prefix = VisionWorker.responsePrefix

        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                queue.async {
                    // Write request line to worker stdin.
                    let wrote = encoded.withUnsafeBytes { raw -> Bool in
                        guard var base = raw.baseAddress else { return false }
                        var remaining = raw.count
                        while remaining > 0 {
                            let n = Darwin.write(writeFD, base, remaining)
                            if n <= 0 {
                                if n < 0 && errno == EINTR { continue }
                                return false
                            }
                            base = base.advanced(by: n)
                            remaining -= n
                        }
                        return true
                    }
                    guard wrote else {
                        continuation.resume(returning: nil)
                        return
                    }

                    // Read lines until we find a prefixed JSON response or EOF.
                    var lineBuffer = Data()
                    var chunk = [UInt8](repeating: 0, count: 65_536)
                    let decoder = JSONDecoder()

                    while true {
                        if let nl = lineBuffer.firstIndex(of: 0x0A) {
                            let rawLine = Data(lineBuffer.prefix(upTo: nl))
                            lineBuffer.removeSubrange(...nl)
                            if let str = String(data: rawLine, encoding: .utf8),
                               str.hasPrefix(prefix),
                               let jsonData = String(str.dropFirst(prefix.count)).data(using: .utf8),
                               let decoded = try? decoder.decode(VisionWorkerResponse.self, from: jsonData) {
                                continuation.resume(returning: decoded)
                                return
                            }
                            // Ignore any non-prefixed line (e.g. framework stdout noise).
                            continue
                        }

                        let n = Darwin.read(readFD, &chunk, chunk.count)
                        if n <= 0 {
                            if n < 0 && errno == EINTR { continue }
                            continuation.resume(returning: nil)
                            return
                        }
                        lineBuffer.append(contentsOf: chunk[0..<n])
                    }
                }
            }
        } onCancel: {
            if process.isRunning {
                process.terminate()
            }
        }
    }
}

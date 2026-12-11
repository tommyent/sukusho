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
/// calls in short-lived `Sukusho --vision-worker` child processes keeps batches warm
/// and returns 100% of that memory to the OS once idle for `idleTimeoutSeconds`.
nonisolated enum VisionWorker {
    static let launchFlag = "--vision-worker"
    static let qosFlag = "--vision-worker-qos"
    static let idleTimeoutFlag = "--vision-worker-idle-seconds"
    static let idleTimeoutSeconds: Int32 = 20
    static let defaultReadTimeoutSeconds: Int32 = 90
    static let responsePrefix = "\u{1E}SUKUSHO_VW:"
    static let logger = Logger(subsystem: "com.tommyent.Sukusho", category: "VisionWorker")

    enum Lane: String, Codable, Sendable {
        case interactive
        case background

        var processQoS: QualityOfService {
            switch self {
            case .interactive: .userInitiated
            case .background: .background
            }
        }

        var taskPriority: TaskPriority {
            switch self {
            case .interactive: .userInitiated
            case .background: .background
            }
        }
    }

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

nonisolated struct VisionWorkerQRCode: Codable, Equatable, Sendable {
    let payload: String
    let box: VisionWorkerRect

    init(_ code: RecognizedQRCode) {
        self.payload = code.payload
        self.box = VisionWorkerRect(code.box)
    }

    var recognizedQRCode: RecognizedQRCode { RecognizedQRCode(payload: payload, box: box.cgRect) }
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
    /// Recognizes text lines in an image on disk, optionally downsampled to `maxPixelSize`
    /// and/or cropped to `cropRect` (in decoded image pixel coordinates) for per-tile reads.
    case recognizeLines(filePath: String, maxPixelSize: Int?, cropRect: VisionWorkerRect?)
    /// Recognizes text lines and QR codes in an image on disk ("Copy Text from Image").
    case recognizeTextAndQR(filePath: String)
    /// Recognizes Capture Text (QR codes plus document blocks when tables/lists are present, else plain text).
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
    /// Pre-warms Vision's text detector inside the worker (e.g. while the user draws a Capture Text box).
    case warmUp
    /// Lightweight health check for tests.
    case ping
}

nonisolated enum VisionWorkerResponse: Codable, Equatable, Sendable {
    case lines([VisionWorkerTextLine]?)
    case textAndQR(lines: [VisionWorkerTextLine]?, qrCodes: [VisionWorkerQRCode])
    case captureText(blocks: [VisionWorkerDocumentBlock]?, plainText: String?, qrCodes: [VisionWorkerQRCode])
    case redactions([VisionWorkerRedactionRegion])
    case described(insight: CaptureInsight?, retryLater: Bool)
    case warmedUp
    case pong
    case error(String)
}

// MARK: - Server (Worker Subprocess Entry Point)

nonisolated enum VisionWorkerServer {
    /// Parses CLI overrides for `--vision-worker-qos` and `--vision-worker-idle-seconds`, then runs the loop.
    static func runFromCommandLine(_ arguments: [String] = CommandLine.arguments) {
        var lane: VisionWorker.Lane = .interactive
        var idleSeconds = VisionWorker.idleTimeoutSeconds
        for idx in arguments.indices {
            if arguments[idx] == VisionWorker.qosFlag, idx + 1 < arguments.count,
               let parsed = VisionWorker.Lane(rawValue: arguments[idx + 1]) {
                lane = parsed
            } else if arguments[idx] == VisionWorker.idleTimeoutFlag, idx + 1 < arguments.count,
                      let parsed = Int32(arguments[idx + 1]), parsed > 0 {
                idleSeconds = parsed
            }
        }
        run(lane: lane, idleTimeoutSeconds: idleSeconds)
    }

    /// Main loop for `Sukusho --vision-worker`. Reads newline-delimited JSON requests from `inputFD`,
    /// writes prefixed JSON responses to `outputFD`, and exits after `idleTimeoutSeconds` of inactivity
    /// or immediately on EOF.
    static func run(
        lane: VisionWorker.Lane = .interactive,
        idleTimeoutSeconds: Int32 = VisionWorker.idleTimeoutSeconds,
        inputFD: Int32 = STDIN_FILENO,
        outputFD: Int32 = STDOUT_FILENO
    ) {
        // Ignore SIGPIPE so a parent closing stdout mid-write exits quietly without a crash log.
        Darwin.signal(SIGPIPE, SIG_IGN)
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
                    let response = executeLine(Data(lineData), priority: lane.taskPriority, decoder: decoder)
                    writeResponse(response, to: outputFD, encoder: encoder)
                }
                continue
            }

            var pfd = pollfd(fd: inputFD, events: Int16(POLLIN), revents: 0)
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
                let n = Darwin.read(inputFD, &buffer, buffer.count)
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

    private static func executeLine(
        _ lineData: Data,
        priority: TaskPriority,
        decoder: JSONDecoder
    ) -> VisionWorkerResponse {
        guard let request = try? decoder.decode(VisionWorkerRequest.self, from: lineData) else {
            return .error("invalid request payload")
        }
        let box = ResponseBox()
        let semaphore = DispatchSemaphore(value: 0)
        Task.detached(priority: priority) {
            box.response = await handle(request)
            semaphore.signal()
        }
        semaphore.wait()
        return box.response ?? .error("worker produced no response")
    }

    private static func writeResponse(_ response: VisionWorkerResponse, to outputFD: Int32, encoder: JSONEncoder) {
        // Leading newline isolates our prefixed JSON frame even if a framework printed stdout noise without '\n'.
        guard let json = try? encoder.encode(response),
              let prefixData = ("\n" + VisionWorker.responsePrefix).data(using: .utf8) else { return }
        var payload = Data(capacity: prefixData.count + json.count + 1)
        payload.append(prefixData)
        payload.append(json)
        payload.append(0x0A)
        payload.withUnsafeBytes { raw in
            guard var base = raw.baseAddress else { return }
            var remaining = raw.count
            while remaining > 0 {
                let written = Darwin.write(outputFD, base, remaining)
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

    private struct TileDecodeCache {
        let filePath: String
        let maxPixelSize: Int?
        let modified: Date?
        let image: CGImage
    }

    private static let tileDecodeLock = NSLock()
    private nonisolated(unsafe) static var lastTileDecode: TileDecodeCache?
    private nonisolated(unsafe) static var tileDecodeCountForTests = 0

    static func clearTileDecodeCache() {
        tileDecodeLock.withLock {
            lastTileDecode = nil
            tileDecodeCountForTests = 0
        }
    }

    static var tileDecodeCount: Int {
        tileDecodeLock.withLock { tileDecodeCountForTests }
    }

    static var hasCachedTileDecode: Bool {
        tileDecodeLock.withLock { lastTileDecode != nil }
    }

    /// Executes one worker request in-process (used inside the worker subprocess and unit tests).
    static func handle(_ request: VisionWorkerRequest) async -> VisionWorkerResponse {
        switch request {
        case .ping:
            return .pong

        case .warmUp:
            await ImageTextWarmUp.recognizeSampleInProcess()
            return .warmedUp

        case .recognizeLines(let filePath, let maxPixelSize, let cropRect):
            let url = URL(fileURLWithPath: filePath)
            let lines: [CaptureTextLine]? = autoreleasepool {
                guard let decoded = resolveDecodedImage(at: url, maxPixelSize: maxPixelSize, cacheForTiles: cropRect != nil) else {
                    return nil
                }
                let target: CGImage
                if let cropRect {
                    let rect = cropRect.cgRect
                    guard let cropped = decoded.cropping(to: rect) else { return nil }
                    // Release the full decoded image once the final tile (reaching both far edges) is cropped.
                    if rect.maxX >= CGFloat(decoded.width) && rect.maxY >= CGFloat(decoded.height) {
                        tileDecodeLock.withLock { lastTileDecode = nil }
                    }
                    target = cropped
                } else {
                    target = decoded
                }
                return try? ImageTextRecognizer.recognizeLinesInProcess(in: target)
            }
            return .lines(lines?.map(VisionWorkerTextLine.init))

        case .recognizeTextAndQR(let filePath):
            let url = URL(fileURLWithPath: filePath)
            let result: (lines: [CaptureTextLine]?, qrCodes: [RecognizedQRCode]) = autoreleasepool {
                guard let decoded = resolveDecodedImage(at: url, maxPixelSize: nil, cacheForTiles: false) else {
                    return (nil, [])
                }
                let qrCodes = (try? ImageTextRecognizer.detectQRCodesInProcess(in: decoded)) ?? []
                let lines = try? ImageTextRecognizer.recognizeLinesInProcess(in: decoded)
                return (lines, qrCodes)
            }
            return .textAndQR(
                lines: result.lines?.map(VisionWorkerTextLine.init),
                qrCodes: result.qrCodes.map(VisionWorkerQRCode.init)
            )

        case .captureText(let filePath, let area):
            let url = URL(fileURLWithPath: filePath)
            let readable: CGImage? = autoreleasepool {
                CapturedDocumentText.readableImage(at: url, area: area?.cgRect)
            }
            guard let readable else {
                return .captureText(blocks: nil, plainText: nil, qrCodes: [])
            }
            let qrCodes: [VisionWorkerQRCode] = autoreleasepool {
                ((try? ImageTextRecognizer.detectQRCodesInProcess(in: readable)) ?? []).map(VisionWorkerQRCode.init)
            }
            if let blocks = await CapturedDocumentText.structuredBlocksInProcess(in: readable) {
                return .captureText(blocks: blocks.map(VisionWorkerDocumentBlock.init), plainText: nil, qrCodes: qrCodes)
            }
            let plain: String? = autoreleasepool {
                guard let lines = try? ImageTextRecognizer.recognizeLinesInProcess(in: readable) else { return nil }
                return lines.map(\.text).joined(separator: "\n")
            }
            return .captureText(blocks: nil, plainText: plain, qrCodes: qrCodes)

        case .smartRedaction(let filePath):
            let url = URL(fileURLWithPath: filePath)
            let regions = autoreleasepool {
                SmartRedactionRecognizer.recognizeSensitiveRegionsInProcess(at: url)
            }
            return .redactions(regions.map(VisionWorkerRedactionRegion.init))

        case .describe(let paragraphs, let transcript, let source, let isVideo, let imagePath, let maxImageSize):
            tileDecodeLock.withLock { lastTileDecode = nil }
            let image: CGImage? = imagePath.flatMap { path in
                autoreleasepool {
                    decodeImage(at: URL(fileURLWithPath: path), maxPixelSize: maxImageSize)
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

    /// Reuses the single decoded image across sequential cropped tiles of the same tall file,
    /// while clearing immediately on non-tiled reads so normal screenshots never linger in RAM.
    private static func resolveDecodedImage(at url: URL, maxPixelSize: Int?, cacheForTiles: Bool) -> CGImage? {
        if !cacheForTiles {
            tileDecodeLock.withLock { lastTileDecode = nil }
            return decodeImage(at: url, maxPixelSize: maxPixelSize)
        }
        let path = url.path
        let modified = (try? FileManager.default.attributesOfItem(atPath: path)[.modificationDate]) as? Date
        if let cached = tileDecodeLock.withLock({ () -> CGImage? in
            guard let entry = lastTileDecode,
                  entry.filePath == path,
                  entry.maxPixelSize == maxPixelSize,
                  entry.modified == modified else { return nil }
            return entry.image
        }) {
            return cached
        }
        // Drop any previous decoded image before decoding a different file so two tall images are never held at once.
        tileDecodeLock.withLock { lastTileDecode = nil }
        guard let decoded = decodeImage(at: url, maxPixelSize: maxPixelSize) else {
            return nil
        }
        tileDecodeLock.withLock {
            tileDecodeCountForTests += 1
            lastTileDecode = TileDecodeCache(filePath: path, maxPixelSize: maxPixelSize, modified: modified, image: decoded)
        }
        return decoded
    }

    private static func decodeImage(at url: URL, maxPixelSize: Int?) -> CGImage? {
        if let maxPixelSize {
            guard let source = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary) else {
                return nil
            }
            return CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceShouldCache: false,
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: max(1, maxPixelSize),
            ] as CFDictionary)
        }
        return ScreenshotImageLoader.uprightImage(at: url)
    }
}

// MARK: - Client (Main App Actor)

/// Manages one on-demand `Sukusho --vision-worker` subprocess for a QoS lane.
///
/// Two shared lanes keep user-facing actions (`interactive`: Capture Text, Copy Text, Smart Redaction,
/// Drop Zone) completely unblocked by background Library/Clipboard indexing (`background`, E-core QoS).
/// Strict FIFO serialization ensures at most one request touches a connection's pipes at any time,
/// preventing stale-FD races or cross-request cancellation kills.
actor VisionWorkerClient {
    /// User-initiated lane (P-cores): Capture Text, Copy Text, Smart Redaction, Drop Zone.
    static let interactive = VisionWorkerClient(lane: .interactive)
    /// Background lane (E-cores): Library OCR/Intelligence and Clipboard image describing.
    static let background = VisionWorkerClient(lane: .background)

    /// Synchronous best-effort termination of all lanes for `applicationWillTerminate`.
    nonisolated static func terminateAllImmediately() {
        interactive.terminateImmediately()
        background.terminateImmediately()
    }

    private struct Connection {
        let id = UUID()
        let process: Process
        let stdin: FileHandle
        let stdout: FileHandle
    }

    private let lane: VisionWorker.Lane
    private let executableURLProvider: @Sendable () -> URL?
    private let extraArguments: [String]
    private let readTimeoutSeconds: Int32
    private let ioQueue: DispatchQueue

    private var connection: Connection?
    private var isBusy = false
    private var waiters: [(id: UUID, continuation: CheckedContinuation<Bool, Never>)] = []
    private let processLock = NSLock()
    private nonisolated(unsafe) var liveProcess: Process?

    init(
        lane: VisionWorker.Lane = .interactive,
        executableURLProvider: @escaping @Sendable () -> URL? = { Bundle.main.executableURL },
        extraArguments: [String]? = nil,
        readTimeoutSeconds: Int32 = VisionWorker.defaultReadTimeoutSeconds
    ) {
        self.lane = lane
        self.executableURLProvider = executableURLProvider
        self.extraArguments = extraArguments ?? [VisionWorker.launchFlag, VisionWorker.qosFlag, lane.rawValue]
        self.readTimeoutSeconds = readTimeoutSeconds
        self.ioQueue = DispatchQueue(
            label: "com.tommyent.Sukusho.VisionWorkerIO.\(lane.rawValue)",
            qos: lane == .interactive ? .userInitiated : .background
        )
    }

    /// Sends one request to this lane's worker subprocess, retrying once if the previous worker just hit its idle exit.
    func send(_ request: VisionWorkerRequest) async -> VisionWorkerResponse? {
        guard await acquireTurn() else { return nil }
        defer { releaseTurn() }

        for attempt in 0..<2 {
            guard !Task.isCancelled else { return nil }
            guard let conn = ensureConnection() else { return nil }
            if let response = await perform(request, on: conn) {
                return response
            }
            teardownConnection(matching: conn.id)
            if attempt == 0 && !Task.isCancelled { continue }
        }
        return nil
    }

    /// Terminates any running worker subprocess for this lane.
    func shutdown() {
        if let id = connection?.id {
            teardownConnection(matching: id)
        }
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

    // MARK: - FIFO Serialization

    private func acquireTurn() async -> Bool {
        guard !Task.isCancelled else { return false }
        if !isBusy {
            isBusy = true
            return true
        }
        let waiterID = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                waiters.append((waiterID, continuation))
            }
        } onCancel: {
            Task { await self.cancelWaiter(waiterID) }
        }
    }

    private func cancelWaiter(_ id: UUID) {
        guard let idx = waiters.firstIndex(where: { $0.id == id }) else { return }
        waiters.remove(at: idx).continuation.resume(returning: false)
    }

    private func releaseTurn() {
        if waiters.isEmpty {
            isBusy = false
        } else {
            waiters.removeFirst().continuation.resume(returning: true)
        }
    }

    // MARK: - Subprocess Management

    private func ensureConnection() -> Connection? {
        if let existing = connection, existing.process.isRunning {
            return existing
        }
        if let id = connection?.id {
            teardownConnection(matching: id)
        }
        guard let execURL = executableURLProvider() else { return nil }
        let process = Process()
        process.executableURL = execURL
        process.arguments = extraArguments
        process.qualityOfService = lane.processQoS
        let stdinPipe = Pipe()
        let stdoutPipe = Pipe()
        process.standardInput = stdinPipe
        process.standardOutput = stdoutPipe
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
        } catch {
            VisionWorker.logger.error("Failed to launch \(self.lane.rawValue, privacy: .public) vision worker: \(error.localizedDescription, privacy: .public)")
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

    private func teardownConnection(matching id: UUID) {
        guard let conn = connection, conn.id == id else { return }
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
        // Retain FileHandles for the full duration of the I/O block so FDs can never close or be reused mid-call.
        let stdinHandle = conn.stdin
        let stdoutHandle = conn.stdout
        let process = conn.process
        let queue = ioQueue
        let prefix = VisionWorker.responsePrefix
        let timeoutSec = readTimeoutSeconds

        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                queue.async {
                    let writeFD = stdinHandle.fileDescriptor
                    let readFD = stdoutHandle.fileDescriptor
                    guard writeFD >= 0, readFD >= 0 else {
                        continuation.resume(returning: nil)
                        return
                    }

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

                    // Read lines with bounded wall-clock timeout via poll() until a prefixed JSON response arrives.
                    let deadline = ContinuousClock.now + .seconds(Int(timeoutSec))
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

                        let remaining = ContinuousClock.now.duration(to: deadline)
                        let remainingMs = Int32(clamping: Int64(remaining.components.seconds) * 1000
                            + remaining.components.attoseconds / 1_000_000_000_000_000)
                        if remainingMs <= 0 {
                            if process.isRunning { process.terminate() }
                            continuation.resume(returning: nil)
                            return
                        }

                        var pfd = pollfd(fd: readFD, events: Int16(POLLIN), revents: 0)
                        let ready = Darwin.poll(&pfd, 1, remainingMs)
                        if ready == 0 {
                            if process.isRunning { process.terminate() }
                            continuation.resume(returning: nil)
                            return
                        }
                        if ready < 0 {
                            if errno == EINTR { continue }
                            continuation.resume(returning: nil)
                            return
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
            // Safe because FIFO serialization guarantees only this caller owns `process` right now.
            if process.isRunning {
                process.terminate()
            }
        }
    }
}

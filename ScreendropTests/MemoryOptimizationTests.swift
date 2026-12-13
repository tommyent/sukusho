import AppKit
import CoreGraphics
import Foundation
import Testing

@Suite(.serialized)
struct MemoryOptimizationTests {
    @Test func visionWorkerSubprocessIsDisabledInUnitTests() {
        #expect(!VisionWorker.shouldUseSubprocess)
    }

    @Test func visionWorkerWireProtocolRoundTripsAllVariants() throws {
        let requests: [VisionWorkerRequest] = [
            .ping,
            .warmUp,
            .recognizeLines(filePath: "/tmp/shot.png", maxPixelSize: 2560, cropRect: VisionWorkerRect(CGRect(x: 0, y: 100, width: 800, height: 1200))),
            .captureText(filePath: "/tmp/shot.png", area: VisionWorkerRect(CGRect(x: 10, y: 20, width: 300, height: 150))),
            .smartRedaction(filePath: "/tmp/shot.png"),
            .describe(
                paragraphs: ["Hello world"],
                transcript: "Spoken text",
                source: CaptureSource(bundleIdentifier: "com.apple.Safari", appName: "Safari", windowTitle: "Docs"),
                isVideo: false,
                imagePath: "/tmp/shot.png",
                maxImageSize: 1280
            ),
            .recognizeTextAndQR(filePath: "/tmp/qr.png"),
        ]
        let encoder = JSONEncoder()
        let decoder = JSONDecoder()
        for req in requests {
            let data = try encoder.encode(req)
            #expect(try decoder.decode(VisionWorkerRequest.self, from: data) == req)
        }

        let responses: [VisionWorkerResponse] = [
            .pong,
            .warmedUp,
            .lines([VisionWorkerTextLine(CaptureTextLine(text: "Line 1", box: CGRect(x: 0.1, y: 0.2, width: 0.5, height: 0.04)))]),
            .textAndQR(
                lines: [VisionWorkerTextLine(CaptureTextLine(text: "Scan me", box: CGRect(x: 0.1, y: 0.8, width: 0.3, height: 0.05)))],
                qrCodes: [VisionWorkerQRCode(RecognizedQRCode(payload: "https://example.com", box: CGRect(x: 0.2, y: 0.1, width: 0.6, height: 0.6)))]
            ),
            .captureText(
                blocks: [
                    .paragraph("Para"),
                    .list([.init(marker: "-", text: "Item")]),
                    .table([["A", "B"], ["1", "2"]]),
                ],
                plainText: nil,
                qrCodes: [VisionWorkerQRCode(RecognizedQRCode(payload: "https://example.com", box: CGRect(x: 0.2, y: 0.1, width: 0.6, height: 0.6)))]
            ),
            .redactions([VisionWorkerRedactionRegion(SmartRedactionRegion(text: "a@b.com", bounds: CGRect(x: 0.1, y: 0.2, width: 0.3, height: 0.05)))]),
            .described(insight: CaptureInsight(title: "Test title", keywords: ["Swift"], category: "Code"), retryLater: false),
            .described(insight: nil, retryLater: true),
            .error("boom"),
        ]
        for res in responses {
            let data = try encoder.encode(res)
            #expect(try decoder.decode(VisionWorkerResponse.self, from: data) == res)
        }
    }

    @Test func visionWorkerServerHandlesPingWarmUpAndCroppedImageLines() async throws {
        #expect(await VisionWorkerServer.handle(.ping) == .pong)
        #expect(await VisionWorkerServer.handle(.warmUp) == .warmedUp)

        let image = try #require(ImageTextWarmUp.sampleImage())
        let url = try #require(VisionWorker.writeTemporaryPNG(image))
        defer { try? FileManager.default.removeItem(at: url) }

        let fullRect = VisionWorkerRect(CGRect(x: 0, y: 0, width: image.width, height: image.height))
        let response = await VisionWorkerServer.handle(.recognizeLines(filePath: url.path, maxPixelSize: nil, cropRect: fullRect))
        guard case .lines(let lines) = response, let lines else {
            Issue.record("Expected .lines response from VisionWorkerServer")
            return
        }
        let joined = lines.map(\.text).joined(separator: " ").lowercased()
        #expect(joined.contains("text"))
    }

    @Test func visionWorkerServerExitsCleanlyAfterIdleTimeout() async throws {
        let inPipe = Pipe()
        let outPipe = Pipe()
        let start = ContinuousClock.now

        let serverTask = Task.detached(priority: .utility) {
            VisionWorkerServer.run(
                lane: .background,
                idleTimeoutSeconds: 1,
                inputFD: inPipe.fileHandleForReading.fileDescriptor,
                outputFD: outPipe.fileHandleForWriting.fileDescriptor
            )
        }

        // Send one ping and verify we get a prefixed pong back, then leave stdin open so idle timeout fires.
        var ping = try JSONEncoder().encode(VisionWorkerRequest.ping)
        ping.append(0x0A)
        try inPipe.fileHandleForWriting.write(contentsOf: ping)

        await serverTask.value
        let elapsed = start.duration(to: .now)
        try? inPipe.fileHandleForWriting.close()
        try? outPipe.fileHandleForWriting.close()

        let output = outPipe.fileHandleForReading.readDataToEndOfFile()
        let text = String(decoding: output, as: UTF8.self)
        #expect(text.contains(VisionWorker.responsePrefix))
        #expect(text.contains("pong"))
        #expect(elapsed >= .milliseconds(900))
        #expect(elapsed < .seconds(5))
    }

    @Test func visionWorkerClientHandlesNoNewlineNoiseConcurrentFIFOAndRespawn() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("vw-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let script = dir.appendingPathComponent("stub-worker.sh")
        let pongJSON = String(decoding: try JSONEncoder().encode(VisionWorkerResponse.pong), as: UTF8.self)
        // Prints noise WITHOUT a trailing newline, then a leading newline + prefixed JSON response,
        // and exits after 1 request so concurrent callers exercise FIFO serialization + clean respawn.
        let body = """
            #!/bin/sh
            IFS= read -r _line || exit 0
            printf 'no-newline-noise'
            printf '\\n\\036SUKUSHO_VW:%s\\n' '\(pongJSON)'
            exit 0
            """
        try body.write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)

        let client = VisionWorkerClient(lane: .interactive, executableURLProvider: { script }, extraArguments: [])
        async let first = client.send(.ping)
        async let second = client.send(.ping)
        async let third = client.send(.ping)
        let results = await [first, second, third]
        #expect(results == [.pong, .pong, .pong])

        await client.shutdown()
    }

    @Test func visionWorkerClientEnforcesReadTimeoutOnHungWorker() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("vw-timeout-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let script = dir.appendingPathComponent("hang-worker.sh")
        let body = """
            #!/bin/sh
            IFS= read -r _line || exit 0
            sleep 30
            """
        try body.write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)

        let client = VisionWorkerClient(
            lane: .background,
            executableURLProvider: { script },
            extraArguments: [],
            readTimeoutSeconds: 1
        )
        let start = ContinuousClock.now
        let response = await client.send(.ping)
        let elapsed = start.duration(to: .now)
        #expect(response == nil)
        // 2 attempts × 1s timeout = ~2s, nowhere near 30s.
        #expect(elapsed < .seconds(6))
        await client.shutdown()
    }

    @Test func rasterizedAppIconFlattensLargeMultiRepImageToSingleSmallBitmap() throws {
        let largeRep = try #require(NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: 512,
            pixelsHigh: 512,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        ))
        let source = NSImage(size: NSSize(width: 512, height: 512))
        source.addRepresentation(largeRep)

        let rasterized = ScreenshotImageLoader.rasterizedIcon(source, pointSize: 32)
        #expect(rasterized.size == NSSize(width: 32, height: 32))
        var proposed = NSRect(x: 0, y: 0, width: 32, height: 32)
        let cg = try #require(rasterized.cgImage(forProposedRect: &proposed, context: nil, hints: nil))
        #expect(cg.width == 64)
        #expect(cg.height == 64)
    }

    @Test func captureLibraryQueryFoldsEntryParagraphsOnDemand() {
        let entry = CaptureTextEntry(id: "id-1", fingerprint: "fp", paragraphs: ["Café — Hello", "World"])
        let folded = CaptureLibraryQuery.fold(entry.displayParagraphs.joined(separator: "\n"))
        #expect(folded.contains("cafe"))
        #expect(folded.contains("hello"))
        #expect(folded.contains("world"))
    }

    @Test func visionWorkerServerReusesSingleDecodeAcrossSequentialTiles() async throws {
        VisionWorkerServer.clearTileDecodeCache()
        defer { VisionWorkerServer.clearTileDecodeCache() }

        let image = try #require(ImageTextWarmUp.sampleImage())
        let url = try #require(VisionWorker.writeTemporaryPNG(image))
        defer { try? FileManager.default.removeItem(at: url) }

        let topHalf = VisionWorkerRect(CGRect(x: 0, y: 0, width: image.width, height: image.height / 2))
        let bottomHalf = VisionWorkerRect(CGRect(x: 0, y: image.height / 2, width: image.width, height: image.height - image.height / 2))

        _ = await VisionWorkerServer.handle(.recognizeLines(filePath: url.path, maxPixelSize: 320, cropRect: topHalf))
        #expect(VisionWorkerServer.tileDecodeCount == 1)
        #expect(VisionWorkerServer.hasCachedTileDecode)

        // Final tile reuses the single decode and immediately releases the cached full image.
        _ = await VisionWorkerServer.handle(.recognizeLines(filePath: url.path, maxPixelSize: 320, cropRect: bottomHalf))
        #expect(VisionWorkerServer.tileDecodeCount == 1)
        #expect(!VisionWorkerServer.hasCachedTileDecode)

        // A new tiled read after release decodes fresh.
        _ = await VisionWorkerServer.handle(.recognizeLines(filePath: url.path, maxPixelSize: 320, cropRect: topHalf))
        #expect(VisionWorkerServer.tileDecodeCount == 2)
    }

    @Test func visionWorkerClientRetriesOnceWhenWorkerDiesMidRequest() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("vw-crash-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let marker = dir.appendingPathComponent("failed-once")
        let script = dir.appendingPathComponent("flaky-worker.sh")
        let pongJSON = String(decoding: try JSONEncoder().encode(VisionWorkerResponse.pong), as: UTF8.self)
        // First spawn reads the request and dies without writing a response; second spawn answers cleanly.
        let body = """
            #!/bin/sh
            IFS= read -r _line || exit 1
            if [ ! -f '\(marker.path)' ]; then
                : > '\(marker.path)'
                exit 1
            fi
            printf '\\n\\036SUKUSHO_VW:%s\\n' '\(pongJSON)'
            exit 0
            """
        try body.write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)

        let client = VisionWorkerClient(lane: .interactive, executableURLProvider: { script }, extraArguments: [])
        let response = await client.send(.ping)
        #expect(response == .pong)
        await client.shutdown()
    }

    @Test func cloudThumbnailDiskStoreForgetsDeletedAndExpiredUploads() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("cloud-thumbs-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = CloudThumbnailDiskStore(directory: dir)
        let img = try #require(ImageTextWarmUp.sampleImage())

        let imgURL = try #require(URL(string: "https://example.ts.net/api/image/up-123"))
        let posterURL = try #require(URL(string: "https://example.ts.net/api/poster/up-123?v=2"))
        let keepURL = try #require(URL(string: "https://example.ts.net/api/image/up-keep"))
        let expiredURL = try #require(URL(string: "https://example.ts.net/api/image/up-expired"))
        let avatarURL = try #require(URL(string: "https://example.ts.net/avatars/user.png"))

        #expect(CloudThumbnailDiskStore.uploadID(from: imgURL) == "up-123")
        #expect(CloudThumbnailDiskStore.uploadID(from: posterURL) == "up-123")
        #expect(CloudThumbnailDiskStore.uploadID(from: avatarURL) == nil)

        store.store(img, for: imgURL, pixels: 640)
        store.store(img, for: posterURL, pixels: 640)
        store.store(img, for: keepURL, pixels: 640)
        store.store(img, for: expiredURL, pixels: 640)
        store.store(img, for: avatarURL, pixels: 128) // non-upload URL must not write to disk

        #expect(store.image(for: imgURL, pixels: 640) != nil)
        #expect(store.image(for: posterURL, pixels: 640) != nil)
        #expect(store.image(for: avatarURL, pixels: 128) == nil)

        // Deleting upload "up-123" forgets both its image and poster thumbnails.
        store.remove(uploadID: "up-123")
        #expect(store.image(for: imgURL, pixels: 640) == nil)
        #expect(store.image(for: posterURL, pixels: 640) == nil)
        #expect(store.image(for: keepURL, pixels: 640) != nil)

        // Pruning to live IDs forgets expired uploads while keeping live ones.
        store.prune(keepingUploadIDs: ["up-keep"])
        #expect(store.image(for: expiredURL, pixels: 640) == nil)
        #expect(store.image(for: keepURL, pixels: 640) != nil)
    }

    @Test func cloudThumbnailDiskStorePreservesAlphaTransparency() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("cloud-alpha-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        // Build a 32x32 RGBA image with fully transparent corners and an opaque center square.
        let ctx = try #require(CGContext(
            data: nil, width: 32, height: 32, bitsPerComponent: 8, bytesPerRow: 32 * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        ctx.clear(CGRect(x: 0, y: 0, width: 32, height: 32))
        ctx.setFillColor(red: 0.2, green: 0.5, blue: 0.9, alpha: 1.0)
        ctx.fill(CGRect(x: 8, y: 8, width: 16, height: 16))
        let transparentImage = try #require(ctx.makeImage())

        let store = CloudThumbnailDiskStore(directory: dir)
        let url = try #require(URL(string: "https://example.ts.net/api/image/up-alpha"))
        store.store(transparentImage, for: url, pixels: 640)

        let reloaded = try #require(store.image(for: url, pixels: 640))
        // Read top-left corner pixel into a 1x1 RGBA buffer; must stay fully transparent (alpha == 0).
        var pixel = [UInt8](repeating: 255, count: 4)
        let probe = try #require(CGContext(
            data: &pixel, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        probe.clear(CGRect(x: 0, y: 0, width: 1, height: 1))
        probe.draw(reloaded, in: CGRect(x: 0, y: 0, width: 32, height: 32))
        #expect(pixel[3] == 0)
    }

    /// macOS keeps freed heap blocks in the allocator's cache, counted in Sukusho's footprint, for minutes to
    /// hours, and `malloc_zone_pressure_relief` doesn't empty it. This setting turns the cache off, so freed
    /// memory goes back at once (sd-c9fm). Launch Services sets it; a binary run directly doesn't get it.
    @Test func infoPlistTurnsOffTheAllocatorsCacheOfFreedBlocks() throws {
        let infoPlistURL = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("Screendrop/Info.plist")
        let plist = try #require(
            PropertyListSerialization.propertyList(from: try Data(contentsOf: infoPlistURL), format: nil) as? [String: Any]
        )
        #expect((plist["LSEnvironment"] as? [String: String])?["MallocLargeCache"] == "0")
    }
}

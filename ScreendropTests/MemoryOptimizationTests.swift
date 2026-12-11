import AppKit
import CoreGraphics
import Foundation
import Testing

struct MemoryOptimizationTests {
    @Test func visionWorkerSubprocessIsDisabledInUnitTests() {
        #expect(!VisionWorker.shouldUseSubprocess)
    }

    @Test func visionWorkerWireProtocolRoundTripsAllVariants() throws {
        let requests: [VisionWorkerRequest] = [
            .ping,
            .recognizeLines(filePath: "/tmp/shot.png", maxPixelSize: 2560, tiled: true),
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
        ]
        let encoder = JSONEncoder()
        let decoder = JSONDecoder()
        for req in requests {
            let data = try encoder.encode(req)
            #expect(try decoder.decode(VisionWorkerRequest.self, from: data) == req)
        }

        let responses: [VisionWorkerResponse] = [
            .pong,
            .lines([VisionWorkerTextLine(CaptureTextLine(text: "Line 1", box: CGRect(x: 0.1, y: 0.2, width: 0.5, height: 0.04)))]),
            .captureText(
                blocks: [
                    .paragraph("Para"),
                    .list([.init(marker: "-", text: "Item")]),
                    .table([["A", "B"], ["1", "2"]]),
                ],
                plainText: nil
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

    @Test func visionWorkerServerHandlesPingAndImageLines() async throws {
        let pong = await VisionWorkerServer.handle(.ping)
        #expect(pong == .pong)

        let image = try #require(ImageTextWarmUp.sampleImage())
        let url = try #require(VisionWorker.writeTemporaryPNG(image))
        defer { try? FileManager.default.removeItem(at: url) }

        let response = await VisionWorkerServer.handle(.recognizeLines(filePath: url.path, maxPixelSize: nil, tiled: false))
        guard case .lines(let lines) = response, let lines else {
            Issue.record("Expected .lines response from VisionWorkerServer")
            return
        }
        let joined = lines.map(\.text).joined(separator: " ").lowercased()
        #expect(joined.contains("text"))
    }

    @Test func visionWorkerClientIgnoresStdoutNoiseAndRecoversAfterWorkerExit() async throws {
        // Stub worker script: prints stray noise before each prefixed JSON response,
        // and exits after answering one request so the second call verifies transparent respawn.
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("vw-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let script = dir.appendingPathComponent("stub-worker.sh")
        let pongJSON = String(decoding: try JSONEncoder().encode(VisionWorkerResponse.pong), as: UTF8.self)
        let body = """
            #!/bin/sh
            IFS= read -r _line || exit 0
            printf 'framework noise line\\n'
            printf '\\036SUKUSHO_VW:%s\\n' '\(pongJSON)'
            exit 0
            """
        try body.write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)

        let client = VisionWorkerClient(executableURLProvider: { script }, extraArguments: [])
        let first = await client.send(.ping)
        #expect(first == .pong)

        // First worker exited immediately after 1 response; second call must transparently respawn.
        let second = await client.send(.ping)
        #expect(second == .pong)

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
}

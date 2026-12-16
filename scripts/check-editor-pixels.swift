// swiftc -parse-as-library -default-isolation MainActor scripts/check-editor-pixels.swift \
//   Screendrop/{PixelInspection,PixelProbe,ScreenshotImageLoader}.swift -o /tmp/check-editor-pixels
import AppKit
import ImageIO

// The probe's only unrelated dependency; no app, defaults or Library services.
nonisolated enum AnnotationCanvasExpansion {
    static func pixelsPerPoint(of source: CGImageSource) -> CGFloat {
        let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
        return max(1, CGFloat((properties?[kCGImagePropertyDPIWidth] as? NSNumber)?.doubleValue ?? 72) / 72)
    }
}

@main struct EditorPixelChecks {
    static func main() async throws {
        for name in [CGColorSpace.sRGB, CGColorSpace.displayP3] {
            let space = CGColorSpace(name: name)!
            let context = CGContext(data: nil, width: 3, height: 2, bitsPerComponent: 8,
                bytesPerRow: 12, space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
            context.setFillColor(CGColor(colorSpace: space, components: [0.8, 0.3, 0.2, 1])!)
            context.fill(CGRect(x: 0, y: 0, width: 3, height: 2))
            let source = context.makeImage()!
            let buffer = PixelBuffer(image: source)!
            precondition(buffer.width == 3 && buffer.height == 2 && CFEqual(buffer.image.colorSpace, space))
            let reference = CGContext(data: nil, width: 3, height: 2, bitsPerComponent: 8,
                bytesPerRow: 12, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
            reference.draw(source, in: CGRect(x: 0, y: 0, width: 3, height: 2))
            let bytes = reference.data!.assumingMemoryBound(to: UInt8.self)
            let color = buffer.color(x: 0, y: 0)!
            precondition(abs(Int(color.red) - Int(bytes[0])) <= 1
                && abs(Int(color.green) - Int(bytes[1])) <= 1 && abs(Int(color.blue) - Int(bytes[2])) <= 1)
            precondition(buffer.color(x: -1, y: 0) == nil && buffer.color(x: 3, y: 0) == nil)
            precondition(buffer.span(x: 1, y: 1)!.horizontal == 0...2)
        }

        // Distinct rows/columns detect a flip or stride mistake in the shared image.
        let bytes = Data([255,0,0,255, 0,255,0,255, 0,0,255,255, 255,255,255,255])
        let source = CGImage(width: 2, height: 2, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: 8,
            space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
            provider: CGDataProvider(data: bytes as CFData)!, decode: nil,
            shouldInterpolate: false, intent: .defaultIntent)!
        let sharedImage = PixelBuffer(image: source)!.image
        let roundTrip = PixelBuffer(image: sharedImage)!
        precondition(roundTrip.color(x: 0, y: 0) == PixelColor(red: 255, green: 0, blue: 0))
        precondition(roundTrip.color(x: 1, y: 1) == PixelColor(red: 255, green: 255, blue: 255))
        precondition(roundTrip.span(x: 0, y: 0)!.vertical == 0...0)

        let url = FileManager.default.temporaryDirectory.appendingPathComponent("pixel-check-\(UUID()).png")
        defer { try? FileManager.default.removeItem(at: url) }
        let destination = CGImageDestinationCreateWithURL(url as CFURL, "public.png" as CFString, 1, nil)!
        CGImageDestinationAddImage(destination, source, [kCGImagePropertyDPIWidth: 144, kCGImagePropertyDPIHeight: 144] as CFDictionary)
        precondition(CGImageDestinationFinalize(destination))
        // A full-resolution preview: the probe shares the editor's buffer and decodes nothing.
        let probe = PixelProbe()
        let shared = PixelBuffer(image: source)!
        probe.load(url, preview: shared.image, pixels: shared, pixelsPerPoint: 2)
        precondition(probe.pixelsPerPoint == 2 && probe.buffer?.image === shared.image)
        precondition(probe.image(for: shared.image) === shared.image && probe.image(for: source) == nil)
        probe.release()
        precondition(probe.buffer == nil && probe.image(for: shared.image) == nil)

        // A downscaled preview: casual hover does NOT decode; Tab / arrow-key ruler / eyedropper do,
        // and the first Tab or ruler click waits for the decode and then acts.
        let frame = CGRect(x: 0, y: 0, width: 2, height: 2)
        probe.load(url, preview: source, pixels: nil, pixelsPerPoint: 2)
        probe.hover(CGPoint(x: 1.5, y: 1.5), imageFrame: frame)
        try await Task.sleep(for: .milliseconds(100))
        precondition(probe.buffer == nil, "casual hover must not trigger lazy full-res decode")

        // Pressing Tab over the image consumes the key, starts the decode, and copies the hex when ready.
        precondition(probe.copyHovered(), "Tab over a downscaled image must trigger lazy decode and consume Tab")
        for _ in 0..<200 where probe.copiedHex == nil { try await Task.sleep(for: .milliseconds(5)) }
        precondition(probe.image(for: source) === probe.buffer?.image && probe.buffer?.width == 2)
        precondition(probe.copiedHex == "#FFFFFF")

        // Arrow-key ruler over a not-yet-decoded downscaled image arms and triggers decode.
        probe.load(url, preview: source, pixels: nil, pixelsPerPoint: 2)
        probe.hover(CGPoint(x: 0.5, y: 0.5), imageFrame: frame)
        precondition(probe.measure(.horizontal), "first arrow key must arm ruler and start lazy decode")
        for _ in 0..<200 where probe.buffer == nil { try await Task.sleep(for: .milliseconds(5)) }
        precondition(probe.measuring == .horizontal && probe.hovered == PixelColor(red: 255, green: 0, blue: 0))

        // Saving can repoint baseImageURL (e.g. moving the clean base to *.base.png); updateLazySource tracks it.
        let movedURL = FileManager.default.temporaryDirectory.appendingPathComponent("pixel-check-moved-\(UUID()).png")
        defer { try? FileManager.default.removeItem(at: movedURL) }
        try FileManager.default.copyItem(at: url, to: movedURL)
        probe.load(FileManager.default.temporaryDirectory.appendingPathComponent("stale-\(UUID()).png"),
                   preview: source, pixels: nil, pixelsPerPoint: 2)
        probe.updateLazySource(movedURL)
        probe.hover(CGPoint(x: 0.5, y: 0.5), imageFrame: frame)
        precondition(probe.copyHovered())
        for _ in 0..<200 where probe.copiedHex == nil { try await Task.sleep(for: .milliseconds(5)) }
        precondition(probe.copiedHex == "#FF0000")

        // Clearing queued ruler points during a lazy decode drops them instead of placing a stray start mark.
        probe.load(url, preview: source, pixels: nil, pixelsPerPoint: 2)
        probe.isMeasuringTool = true
        probe.placeMeasurePoint(at: CGPoint(x: 0.5, y: 0.5), imageFrame: frame)
        precondition(probe.clearMeasurePoints())
        for _ in 0..<200 where probe.buffer == nil { try await Task.sleep(for: .milliseconds(5)) }
        precondition(probe.twoPoint.start == nil)
        probe.isMeasuringTool = false

        // Arming the eyedropper starts it too; a release mid-decode drops the result.
        probe.load(url, preview: source, pixels: nil, pixelsPerPoint: 2)
        probe.isPicking = true
        probe.release()
        probe.isPicking = false
        try await Task.sleep(for: .milliseconds(200))
        precondition(probe.buffer == nil)
        try checkPreviewOrientation()
        print("PASS: sRGB/P3 readout and profile; image lifetime, rows, stride and ruler; probe sharing, lazy load and release; preview EXIF 1–8")
    }

    static func checkPreviewOrientation() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("preview-check-\(UUID())")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let context = CGContext(data: nil, width: 96, height: 64, bitsPerComponent: 8,
            bytesPerRow: 384, space: CGColorSpace(name: CGColorSpace.displayP3)!,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        context.setFillColor(CGColor(srgbRed: 1, green: 0, blue: 0, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: 48, height: 64))
        context.setFillColor(CGColor(srgbRed: 0, green: 0, blue: 1, alpha: 1))
        context.fill(CGRect(x: 48, y: 0, width: 48, height: 64))
        for orientation in 1...8 {
            let url = folder.appendingPathComponent("\(orientation).tiff")
            let writer = CGImageDestinationCreateWithURL(url as CFURL, "public.tiff" as CFString, 1, nil)!
            CGImageDestinationAddImage(writer, context.makeImage()!, [kCGImagePropertyOrientation: orientation] as CFDictionary)
            precondition(CGImageDestinationFinalize(writer))
            let upright = ScreenshotImageLoader.uprightImage(at: url)!
            let original = PixelBuffer(image: upright)!
            let preview = ScreenshotImageLoader.downsampledImage(at: url, maxPixelSize: 48)!
                .cgImage(forProposedRect: nil, context: nil, hints: nil)!
            let pixels = PixelBuffer(image: preview)!
            precondition(preview.width == (orientation >= 5 ? 32 : 48)
                && preview.height == (orientation >= 5 ? 48 : 32) && CFEqual(preview.colorSpace, upright.colorSpace))
            for (x, y) in [(0.2, 0.2), (0.8, 0.2), (0.2, 0.8), (0.8, 0.8)] {
                let a = original.color(x: Int(Double(original.width) * x), y: Int(Double(original.height) * y))!
                let b = pixels.color(x: Int(Double(pixels.width) * x), y: Int(Double(pixels.height) * y))!
                precondition(abs(Int(a.red) - Int(b.red)) <= 1 && abs(Int(a.blue) - Int(b.blue)) <= 1 && a.alpha == b.alpha)
            }
        }
    }
}

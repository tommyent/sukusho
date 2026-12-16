import CoreGraphics
import Foundation
import ImageIO
import Testing

/// The editor's one decode of a screenshot (`ScreenshotImageLoader.editorImage`), whose
/// full-resolution pixels the canvas and the eyedropper share.
struct EditorImageDecodeTests {
    private func writePNG(width: Int, height: Int, orientation: Int = 1, dpi: Int = 144) throws -> URL {
        let context = try #require(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
            bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        // Red left half, blue right half, so a turn shows.
        context.setFillColor(CGColor(srgbRed: 1, green: 0, blue: 0, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width / 2, height: height))
        context.setFillColor(CGColor(srgbRed: 0, green: 0, blue: 1, alpha: 1))
        context.fill(CGRect(x: width / 2, y: 0, width: width - width / 2, height: height))
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("editor-image-\(UUID()).png")
        let writer = try #require(CGImageDestinationCreateWithURL(url as CFURL, "public.png" as CFString, 1, nil))
        CGImageDestinationAddImage(writer, try #require(context.makeImage()), [
            kCGImagePropertyOrientation: orientation,
            kCGImagePropertyDPIWidth: dpi, kCGImagePropertyDPIHeight: dpi
        ] as CFDictionary)
        #expect(CGImageDestinationFinalize(writer))
        return url
    }

    @Test func ordinaryCaptureSharesOneFullResolutionBuffer() throws {
        let url = try writePNG(width: 300, height: 200)
        defer { try? FileManager.default.removeItem(at: url) }
        let image = try #require(ScreenshotImageLoader.editorImage(at: url, downscalesLarge: true))
        let pixels = try #require(image.pixels)
        #expect(image.preview === pixels.image)
        #expect(!image.isDownscaled)
        #expect(image.size == CGSize(width: 300, height: 200))
        #expect(abs(image.pixelsPerPoint - 2) < 0.01)
        #expect(image.orientation == 1)
    }

    @Test func wideCaptureOverThresholdIsCutToPreviewWidthWithoutABuffer() throws {
        let wide = try writePNG(width: 4001, height: 200)
        defer { try? FileManager.default.removeItem(at: wide) }
        let image = try #require(ScreenshotImageLoader.editorImage(at: wide, downscalesLarge: true))
        #expect(image.isDownscaled && image.pixels == nil)
        #expect(image.preview.width == Int(ScreenshotImageLoader.editorPreviewMaxWidth))
        #expect(image.size == CGSize(width: 4001, height: 200))

        // The preference off keeps full resolution and the shared buffer even above 4,000 px.
        let full = try #require(ScreenshotImageLoader.editorImage(at: wide, downscalesLarge: false))
        #expect(full.preview === full.pixels?.image && full.preview.width == 4001)

        // Up to 4,000 px wide (including a 3,420 px tall scrolling capture) stays full-res and shared.
        let atLimit = try writePNG(width: 4000, height: 200)
        defer { try? FileManager.default.removeItem(at: atLimit) }
        let shared = try #require(ScreenshotImageLoader.editorImage(at: atLimit, downscalesLarge: true))
        #expect(!shared.isDownscaled && shared.preview === shared.pixels?.image && shared.preview.width == 4000)
    }

    @Test func rotatedCaptureIsDecodedUpright() throws {
        let url = try writePNG(width: 120, height: 60, orientation: 6, dpi: 72)
        defer { try? FileManager.default.removeItem(at: url) }
        let image = try #require(ScreenshotImageLoader.editorImage(at: url, downscalesLarge: true))
        #expect(image.orientation == 6)
        #expect(image.size == CGSize(width: 60, height: 120))
        #expect(image.size == ScreenshotImageLoader.imageSize(at: url))
        #expect(image.pixelsPerPoint == 1)
        // Orientation 6 turns the image a quarter clockwise: red (left) ends up on top.
        let pixels = try #require(image.pixels)
        #expect(pixels.color(x: 30, y: 10)?.red == 255)
        #expect(pixels.color(x: 30, y: 110)?.blue == 255)
    }

    @Test func unreadableFileGivesNothing() {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("missing-\(UUID()).png")
        #expect(ScreenshotImageLoader.editorImage(at: url, downscalesLarge: true) == nil)
    }
}

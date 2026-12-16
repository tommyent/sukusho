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

    @Test func largeCaptureIsCutToThePreviewWidthWithoutABuffer() throws {
        let url = try writePNG(width: 3000, height: 6000)
        defer { try? FileManager.default.removeItem(at: url) }
        let image = try #require(ScreenshotImageLoader.editorImage(at: url, downscalesLarge: true, pixelLimit: 1_000_000))
        #expect(image.isDownscaled && image.pixels == nil)
        #expect(image.preview.width == Int(ScreenshotImageLoader.editorPreviewMaxWidth))
        #expect(image.size == CGSize(width: 3000, height: 6000))

        // The preference off, or a capture the cap wouldn't shrink, keeps full resolution and the buffer.
        let full = try #require(ScreenshotImageLoader.editorImage(at: url, downscalesLarge: false, pixelLimit: 1_000_000))
        #expect(full.preview === full.pixels?.image && full.preview.width == 3000)
        let narrow = try writePNG(width: 1000, height: 4000)
        defer { try? FileManager.default.removeItem(at: narrow) }
        let tall = try #require(ScreenshotImageLoader.editorImage(at: narrow, downscalesLarge: true, pixelLimit: 1_000_000))
        #expect(tall.preview === tall.pixels?.image && tall.preview.height == 4000)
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

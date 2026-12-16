//
//  ScreenshotImageLoader.swift
//  Screendrop
//
//  Created by Codex on 26/04/26.
//

import AppKit
import ImageIO

enum ScreenshotImageLoader {
    static func imageSize(at url: URL) -> CGSize? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, sourceOptions),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, sourceOptions) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? CGFloat,
              let height = properties[kCGImagePropertyPixelHeight] as? CGFloat else {
            return nil
        }
        
        // Orientations 5-8 turn the image a quarter turn, so upright it's transposed.
        if let orientation = properties[kCGImagePropertyOrientation] as? Int, (5...8).contains(orientation) {
            return CGSize(width: height, height: width)
        }
        return CGSize(width: width, height: height)
    }
    
    static func downsampledImage(at url: URL, maxPixelSize: CGFloat) -> NSImage? {
        // ImageIO's thumbnail resampler also retains RIP buffers across editor closes.
        guard let source = uprightImage(at: url), let pixels = PixelBuffer(image: source),
              let image = pixels.resized(maxPixelSize: maxPixelSize) else { return nil }
        return NSImage(cgImage: image, size: CGSize(width: image.width, height: image.height))
    }

    /// Captures up to this width AND pixel count open at full resolution in the editor,
    /// whose eyedropper, ruler and loupes then read the same bytes the canvas shows.
    /// Above ~4,073 px wide (2,880 × √2), a full-resolution preview + Core Animation copy
    /// uses more memory than a 2,880 px preview + separate probe (so 5K/6K match `main`);
    /// above 32 MP, giant tall captures (e.g. 3,420 × 12,000) keep the 2,880-wide preview
    /// with a lazy probe until a pixel tool is used.
    nonisolated static let editorFullResolutionMaxWidth: CGFloat = 4000
    nonisolated static let editorFullResolutionPixelLimit = 32_000_000
    /// The width a wider or giant capture's editing preview is cut to, when the
    /// low-resolution preview preference is on.
    nonisolated static let editorPreviewMaxWidth: CGFloat = 2880

    /// A screenshot decoded once for the editor, off the main thread.
    nonisolated struct EditorImage: Sendable {
        /// Upright, in pixels.
        let size: CGSize
        let pixelsPerPoint: CGFloat
        let orientation: Int
        /// What the canvas draws.
        let preview: CGImage
        /// Full resolution, sharing `preview`'s bytes; nil when `preview` is downscaled.
        let pixels: PixelBuffer?
        var isDownscaled: Bool { pixels == nil }
    }

    /// Decodes `url` once, upright. A capture wider than `maxFullResolutionWidth` OR over
    /// `pixelLimit` pixels (and wider than `editorPreviewMaxWidth`) is cut to `editorPreviewMaxWidth`
    /// wide when `downscalesLarge` is on; everything else is shown at full resolution and shares
    /// one `PixelBuffer` between the canvas and `PixelProbe`.
    nonisolated static func editorImage(
        at url: URL,
        downscalesLarge: Bool,
        maxFullResolutionWidth: CGFloat = editorFullResolutionMaxWidth,
        pixelLimit: Int = editorFullResolutionPixelLimit
    ) -> EditorImage? {
        autoreleasepool {
            guard let source = CGImageSourceCreateWithURL(url as CFURL, sourceOptions),
                  let upright = UprightImageDecoder.decode(source),
                  let pixels = PixelBuffer(image: upright) else { return nil }
            let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, sourceOptions) as? [CFString: Any]
            let orientation = properties?[kCGImagePropertyOrientation] as? Int ?? 1
            let size = CGSize(width: pixels.width, height: pixels.height)
            var preview = pixels.image
            let exceedsThreshold = CGFloat(pixels.width) > maxFullResolutionWidth
                || pixels.width * pixels.height > pixelLimit
            if downscalesLarge, exceedsThreshold, CGFloat(pixels.width) > editorPreviewMaxWidth {
                // Cap the width, not the longest side, so a tall capture keeps its vertical detail.
                let maxPixelSize = editorPreviewMaxWidth * max(1, size.height / max(size.width, 1))
                preview = pixels.resized(maxPixelSize: maxPixelSize) ?? preview
            }
            return EditorImage(size: size, pixelsPerPoint: AnnotationCanvasExpansion.pixelsPerPoint(of: source),
                               orientation: orientation, preview: preview,
                               pixels: preview === pixels.image ? pixels : nil)
        }
    }

    /// Decodes the image at its native pixel resolution with its EXIF
    /// orientation applied, as `imageSize` and `downsampledImage` see it.
    /// Everything that reads a screenshot's pixels (editor, export, crop, text
    /// recognition, compression) decodes through here so they all agree.
    /// Untagged and orientation-1 images take the plain decode, as before.
    nonisolated static func uprightImage(at url: URL) -> CGImage? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary)
        else { return nil }
        return UprightImageDecoder.decode(source)
    }

    /// Renders an app icon into a single 2× bitmap (`pointSize * 2` px) so raw `.icns` containers don't stay in RAM.
    nonisolated static func rasterizedIcon(_ source: NSImage, pointSize: CGFloat = 32) -> NSImage {
        let pixels = max(1, Int((pointSize * 2).rounded()))
        guard let ctx = CGContext(
            data: nil,
            width: pixels,
            height: pixels,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return source
        }
        ctx.interpolationQuality = .high
        let nsContext = NSGraphicsContext(cgContext: ctx, flipped: false)
        let previous = NSGraphicsContext.current
        NSGraphicsContext.current = nsContext
        source.draw(
            in: NSRect(x: 0, y: 0, width: pixels, height: pixels),
            from: .zero,
            operation: .copy,
            fraction: 1
        )
        NSGraphicsContext.current = previous
        guard let cgImage = ctx.makeImage() else { return source }
        return NSImage(cgImage: cgImage, size: NSSize(width: pointSize, height: pointSize))
    }

    nonisolated private static var sourceOptions: CFDictionary {
        [kCGImageSourceShouldCache: false] as CFDictionary
    }
}

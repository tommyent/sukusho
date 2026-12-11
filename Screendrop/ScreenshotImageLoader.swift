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

    /// Decodes the image at its native pixel resolution. Used when the
    /// low-resolution editing preview preference is disabled.
    static func fullResolutionImage(at url: URL) -> NSImage? {
        guard let cgImage = uprightImage(at: url) else {
            return nil
        }

        return NSImage(cgImage: cgImage, size: CGSize(width: cgImage.width, height: cgImage.height))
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

    /// The image's EXIF orientation, 1 when it has none.
    static func orientation(at url: URL) -> Int {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, sourceOptions),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, sourceOptions) as? [CFString: Any] else {
            return 1
        }
        return properties[kCGImagePropertyOrientation] as? Int ?? 1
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

    private static var sourceOptions: CFDictionary {
        [kCGImageSourceShouldCache: false] as CFDictionary
    }
}

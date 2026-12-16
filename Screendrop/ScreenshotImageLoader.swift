//
//  ScreenshotImageLoader.swift
//  Screendrop
//
//  Created by Codex on 26/04/26.
//

import AppKit
import CoreGraphics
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
        /// What the canvas shows, as its layer's contents.
        let surface: PurgeableIOSurface
        /// Full resolution, sharing `surface`; nil when the preview is downscaled.
        let pixels: PixelBuffer?
        /// `surface`'s bytes, for code that reads pixels.
        var preview: CGImage { surface.image }
        var isDownscaled: Bool { pixels == nil }
    }

    /// Decodes `url` once, upright. A capture wider than `maxFullResolutionWidth` OR over
    /// `pixelLimit` pixels (and wider than `editorPreviewMaxWidth`) is cut to `editorPreviewMaxWidth`
    /// wide when `downscalesLarge` is on; everything else is shown at full resolution and shares
    /// one `PixelBuffer` between the canvas and `PixelProbe`. Either way the pixels land in one
    /// purgeable surface, which the kernel may take back while no window shows them and which is
    /// decoded again in place when it did.
    nonisolated static func editorImage(
        at url: URL,
        downscalesLarge: Bool,
        maxFullResolutionWidth: CGFloat = editorFullResolutionMaxWidth,
        pixelLimit: Int = editorFullResolutionPixelLimit
    ) -> EditorImage? {
        autoreleasepool {
            guard let source = CGImageSourceCreateWithURL(url as CFURL, sourceOptions) else { return nil }
            let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, sourceOptions) as? [CFString: Any]
            let orientation = properties?[kCGImagePropertyOrientation] as? Int ?? 1
            let pixelsPerPoint = AnnotationCanvasExpansion.pixelsPerPoint(of: source)
            // The header first: a giant capture is drawn straight to the preview's size and never
            // held at full resolution by the app (ImageIO's own decode is freed as it returns).
            if downscalesLarge, let size = uprightSize(properties, orientation: orientation),
               size.width > maxFullResolutionWidth || Int(size.width) * Int(size.height) > pixelLimit,
               size.width > editorPreviewMaxWidth {
                // Cap the width, not the longest side, so a tall capture keeps its vertical detail.
                let preview = CGSize(width: editorPreviewMaxWidth,
                                     height: max(1, (size.height * editorPreviewMaxWidth / size.width).rounded()))
                guard let surface = previewSurface(source, size: preview, orientation: orientation) else { return nil }
                installEditorRefill(on: surface, url: url, downscaled: true)
                return EditorImage(size: size, pixelsPerPoint: pixelsPerPoint, orientation: orientation,
                                   surface: surface, pixels: nil)
            }
            guard let upright = UprightImageDecoder.decode(source),
                  let pixels = PixelBuffer(image: upright) else { return nil }
            installEditorRefill(on: pixels.surface, url: url, downscaled: false)
            return EditorImage(size: CGSize(width: pixels.width, height: pixels.height), pixelsPerPoint: pixelsPerPoint,
                               orientation: orientation, surface: pixels.surface, pixels: pixels)
        }
    }

    /// Points a purgeable editor surface's refill callback at the current clean base file on disk
    /// (called on load and whenever `save()` rebases `baseImageURL` to `*.base.png` or restores `sourceURL`).
    nonisolated static func installEditorRefill(on surface: PurgeableIOSurface, url: URL, downscaled: Bool) {
        if downscaled {
            surface.refill = { surface in
                guard let source = CGImageSourceCreateWithURL(url as CFURL, sourceOptions) else { return false }
                let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, sourceOptions) as? [CFString: Any]
                let orientation = properties?[kCGImagePropertyOrientation] as? Int ?? 1
                return drawPreview(source, orientation: orientation, into: surface)
            }
        } else {
            surface.refill = { surface in uprightImage(at: url).map(surface.fill(with:)) ?? false }
        }
    }

    /// Width and height upright, from the header; nil without them.
    nonisolated private static func uprightSize(_ properties: [CFString: Any]?, orientation: Int) -> CGSize? {
        guard let width = properties?[kCGImagePropertyPixelWidth] as? Int,
              let height = properties?[kCGImagePropertyPixelHeight] as? Int, width > 0, height > 0 else { return nil }
        // Orientations 5-8 turn the image a quarter turn, so upright it's transposed.
        return (5...8).contains(orientation) ? CGSize(width: height, height: width) : CGSize(width: width, height: height)
    }

    nonisolated private static func previewSurface(_ source: CGImageSource, size: CGSize,
                                                   orientation: Int) -> PurgeableIOSurface? {
        guard let lazy = CGImageSourceCreateImageAtIndex(source, 0, sourceOptions),
              let surface = PurgeableIOSurface(width: Int(size.width), height: Int(size.height),
                  colorSpace: lazy.colorSpace.flatMap { $0.model == .rgb ? $0 : nil }
                      ?? CGColorSpace(name: CGColorSpace.sRGB)!),
              drawPreview(source, orientation: orientation, into: surface) else { return nil }
        return surface
    }

    /// One scaled draw of the lazy, uncached image into the surface, in the image's own colour
    /// space, so there's no conversion for CoreGraphics to cache (measured: 272–309 MB peak and
    /// nothing left after, against 383 MB for ImageIO's thumbnail copied in). A turned image
    /// goes through ImageIO's thumbnail, which is how it applies the orientation.
    nonisolated private static func drawPreview(_ source: CGImageSource, orientation: Int,
                                                into surface: PurgeableIOSurface) -> Bool {
        let image = orientation == 1
            ? CGImageSourceCreateImageAtIndex(source, 0, sourceOptions)
            : CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceShouldCache: false,
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: max(surface.width, surface.height)
            ] as CFDictionary)
        return image.map(surface.fill(with:)) ?? false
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

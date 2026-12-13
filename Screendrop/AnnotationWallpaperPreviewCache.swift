//
//  AnnotationWallpaperPreviewCache.swift
//  Screendrop
//

import CoreGraphics
import Foundation
import ImageIO

actor AnnotationWallpaperPreviewCache {
    static let shared = AnnotationWallpaperPreviewCache()

    nonisolated private static let imageCache = BoundedCGImageCache(byteLimit: 32 * 1024 * 1024, countLimit: 48)
    private struct PendingImage {
        let id = UUID()
        let task: Task<CGImage?, Never>
    }
    private let decoder = WallpaperDecoder()
    private var inFlightImages: [String: PendingImage] = [:]

    nonisolated static func beginUse() -> BoundedCGImageCache.Lease { imageCache.beginUse() }

    func image(for url: URL, maxPixelSize: CGFloat) async -> CGImage? {
        await keyedImage(for: url, maxPixelSize: maxPixelSize)?.image
    }

    /// For a window's backdrop, which shows one size at a time: the image with a hold on it. Views at the same
    /// size share the decode, and it leaves the cache when the last of them lets its hold go.
    func heldImage(for url: URL, maxPixelSize: CGFloat) async -> (image: CGImage, hold: BoundedCGImageCache.Hold)? {
        guard let found = await keyedImage(for: url, maxPixelSize: maxPixelSize) else { return nil }
        return (found.image, Self.imageCache.hold(found.key))
    }

    private func keyedImage(for url: URL, maxPixelSize: CGFloat) async -> (key: String, image: CGImage)? {
        guard !Task.isCancelled else { return nil }
        let generation = Self.imageCache.generation
        let key = Self.cacheID(for: url, maxPixelSize: maxPixelSize)
        if let cachedImage = Self.imageCache.image(for: key) {
            return (key, cachedImage)
        }

        // Old completions must not remove a newer generation's work.
        let workKey = "\(generation):\(key)"
        let pending: PendingImage
        if let existing = inFlightImages[workKey] {
            pending = existing
        } else {
            let decoder = decoder
            pending = PendingImage(task: Task.detached(priority: .userInitiated) {
                await decoder.image(at: url, maxPixelSize: maxPixelSize, generation: generation)
            })
            inFlightImages[workKey] = pending
        }

        let image = await pending.task.value
        if inFlightImages[workKey]?.id == pending.id { inFlightImages[workKey] = nil }
        guard !Task.isCancelled else { return nil }

        guard let image else { return nil }
        Self.imageCache.insert(image, for: key, generation: generation)
        return (key, image)
    }

    /// Stable identity for a downsampled image. Includes the file signature so
    /// a file replaced in place (same path) is treated as a distinct entry.
    /// Used both as the cache key and as the SwiftUI `.task(id:)` value so the
    /// preview reloads exactly when the cache would produce a different image.
    nonisolated static func cacheID(for url: URL, maxPixelSize: CGFloat) -> String {
        "\(url.standardizedFileURL.path)#\(Int(maxPixelSize.rounded(.up)))#\(fileSignature(for: url))"
    }

    /// The file's number as well as its size and date: a picture replaced by another of the same length and date
    /// is another file. Read from the file system each time (a URL's resource values are cached).
    private static func fileSignature(for url: URL) -> String {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.resolvingSymlinksInPath().path) else {
            return "unknown"
        }

        let modified = (attributes[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
        return "\(attributes[.systemFileNumber] ?? 0)-\(attributes[.size] ?? 0)-\(modified)"
    }

    /// A separate actor bounds thumbnail decoding to one image at a time.
    /// Jobs whose last consumer closed are skipped before allocating pixels.
    private actor WallpaperDecoder {
        func image(at url: URL, maxPixelSize: CGFloat, generation: UInt64) -> CGImage? {
            guard !Task.isCancelled, generation == AnnotationWallpaperPreviewCache.imageCache.generation else { return nil }
            return autoreleasepool {
                AnnotationWallpaperPreviewCache.downsampledCGImage(at: url, maxPixelSize: maxPixelSize)
            }
        }
    }

    nonisolated private static func downsampledCGImage(at url: URL, maxPixelSize: CGFloat) -> CGImage? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, [
            kCGImageSourceShouldCache: false
        ] as CFDictionary) else {
            return nil
        }

        let options: [CFString: Any] = [
            kCGImageSourceShouldCache: false,
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: max(1, Int(maxPixelSize.rounded(.up)))
        ]

        return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
    }
}

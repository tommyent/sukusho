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

    /// For the previews, which hold nothing: kept within the cache's limits.
    func image(for url: URL, maxPixelSize: CGFloat) async -> CGImage? {
        guard !Task.isCancelled else { return nil }
        let generation = Self.imageCache.generation
        let key = Self.cacheID(for: url, maxPixelSize: maxPixelSize)
        if let cachedImage = Self.imageCache.image(for: key) { return cachedImage }
        guard let image = await decoded(key, url: url, maxPixelSize: maxPixelSize, generation: generation) else { return nil }
        Self.imageCache.insert(image, for: key, generation: generation)
        return image
    }

    /// For a window's backdrop: the image with a hold on it. Backdrops of the same photo share the decode, whatever
    /// the cache's limits, and it leaves the cache when the last of them lets its hold go. Their keys are their own,
    /// so a preview at a backdrop's size neither loses its image to a backdrop's last hold nor is taken for one (sd-aoyd).
    /// When `compactMaxPixelSize` is provided (for a small popup), an already-held full decode is shared at zero cost;
    /// otherwise the smaller size is decoded and held so standalone opens stay fast and light.
    /// A backdrop's pixels are in a purgeable surface (`surface`, whose bytes `image` reads), so a window showing it
    /// as a layer's contents leaves Core Animation no copy to make, and it costs nothing while no window shows it.
    func heldImage(
        for url: URL,
        maxPixelSize: CGFloat,
        compactMaxPixelSize: CGFloat? = nil
    ) async -> (image: CGImage, surface: PurgeableIOSurface?, hold: BoundedCGImageCache.Hold)? {
        guard !Task.isCancelled else { return nil }
        let generation = Self.imageCache.generation
        let fullKey = "backdrop:" + Self.cacheID(for: url, maxPixelSize: maxPixelSize)
        if let held = Self.imageCache.heldImage(for: fullKey) { return held }

        let targetSize: CGFloat
        let targetKey: String
        if let compact = compactMaxPixelSize, compact > 0, compact < maxPixelSize {
            targetSize = compact
            targetKey = "backdrop:" + Self.cacheID(for: url, maxPixelSize: compact)
            if let held = Self.imageCache.heldImage(for: targetKey) { return held }
        } else {
            targetSize = maxPixelSize
            targetKey = fullKey
        }

        guard let image = await decoded(targetKey, url: url, maxPixelSize: targetSize, generation: generation) else { return nil }
        // A concurrent caller sharing `inFlightImages` may have already wrapped and cached the surface.
        if let held = Self.imageCache.heldImage(for: targetKey) { return held }
        guard let surface = PurgeableIOSurface(copying: image) else {
            return Self.imageCache.insertHeld(image, for: targetKey, generation: generation)
        }
        surface.standIn = Self.smallCopy(of: surface)
        // A purge while every window was covered: the same decode again, into the same surface.
        surface.refill = { surface in
            Self.downsampledCGImage(at: url, maxPixelSize: targetSize).map(surface.fill(with:)) ?? false
        }
        return Self.imageCache.insertHeld(surface.image, surface: surface, for: targetKey, generation: generation)
    }

    /// The backdrop at a third of its size (about 2 MB for a 17 MB photo), so a window coming back shows it, not the
    /// bare ground, while the photo is decoded again.
    nonisolated private static func smallCopy(of surface: PurgeableIOSurface) -> CGImage? {
        let width = max(1, surface.width / 3), height = max(1, surface.height / 3)
        guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: surface.colorSpace, bitmapInfo: PurgeableIOSurface.bitmapInfo.rawValue) else { return nil }
        context.interpolationQuality = .high
        context.draw(surface.image, in: CGRect(x: 0, y: 0, width: width, height: height))
        return context.makeImage()
    }

    /// One decode per key at a time; nil when it failed or the caller was cancelled.
    private func decoded(_ key: String, url: URL, maxPixelSize: CGFloat, generation: UInt64) async -> CGImage? {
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
        return Task.isCancelled ? nil : image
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

import CryptoKit
import Foundation
import ImageIO

/// Rebuildable thumbnails, separate from the Library's authoritative images.
nonisolated struct CaptureThumbnailDiskCache: Sendable {
    let directory: URL

    static let shared = Self(directory: URL.cachesDirectory
        .appending(path: Bundle.main.bundleIdentifier ?? "Screendrop", directoryHint: .isDirectory)
        .appending(path: "Library Thumbnails", directoryHint: .isDirectory))

    private func digest(_ value: String) -> String {
        SHA256.hash(data: Data(value.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    func sourceKey(for url: URL) -> String { digest(url.standardizedFileURL.path) }

    func url(for key: String, source: URL) -> URL {
        directory.appendingPathComponent(sourceKey(for: source) + "-" + digest(key) + ".thumb")
    }

    func image(for key: String, source: URL) -> CGImage? {
        let file = url(for: key, source: source)
        guard let source = CGImageSourceCreateWithURL(file as CFURL,
                  [kCGImageSourceShouldCache: false] as CFDictionary),
              let image = CGImageSourceCreateImageAtIndex(source, 0,
                  [kCGImageSourceShouldCacheImmediately: true] as CFDictionary) else { return nil }
        try? FileManager.default.setAttributes([.modificationDate: Date.now], ofItemAtPath: file.path)
        return image
    }

    func store(_ image: CGImage, for key: String, source: URL) {
        Self.writeEncoded(image, to: url(for: key, source: source), directory: directory)
    }

    static func writeEncoded(_ image: CGImage, to file: URL, directory: URL) {
        let opaque = isOpaque(image)
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data,
            (opaque ? "public.jpeg" : "public.png") as CFString, 1, nil) else { return }
        CGImageDestinationAddImage(destination, image,
            opaque ? [kCGImageDestinationLossyCompressionQuality: 0.85] as CFDictionary : nil)
        guard CGImageDestinationFinalize(destination) else { return }
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try (data as Data).write(to: file, options: .atomic)
        } catch { /* A missing cache must never prevent showing the capture. */ }
    }

    private static func isOpaque(_ image: CGImage) -> Bool {
        guard !image.isMask else { return false }
        switch image.alphaInfo {
        case .none, .noneSkipFirst, .noneSkipLast: return true
        case .first, .last, .premultipliedFirst, .premultipliedLast: break
        default: return false
        }
        // Inspect known 8-bit layouts; preserve alpha in unfamiliar formats.
        guard image.bitsPerComponent == 8, image.bitsPerPixel == 32,
              image.decode == nil, image.pixelFormatInfo == .packed,
              let data = image.dataProvider?.data, CFDataGetLength(data) >= image.bytesPerRow * image.height,
              let bytes = CFDataGetBytePtr(data) else { return false }
        var alpha = image.alphaInfo == .first || image.alphaInfo == .premultipliedFirst ? 0 : 3
        switch image.byteOrderInfo {
        case .order32Little: alpha = 3 - alpha
        case .orderDefault, .order32Big: break
        default: return false
        }
        for y in 0..<image.height {
            for x in 0..<image.width where bytes[y * image.bytesPerRow + x * 4 + alpha] != 255 { return false }
        }
        return true
    }

    func remove(for sources: [URL]) {
        let sourceKeys = Set(sources.map(sourceKey(for:)))
        let files = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        for file in files where ["png", "thumb"].contains(file.pathExtension) && sourceKeys.contains(String(file.lastPathComponent.prefix(64))) {
            try? FileManager.default.removeItem(at: file)
        }
    }

    // shortcut: up to 32 thumbnails can exceed the budget between batch trims;
    // trim more often if disk pressure justifies the extra directory scans.
    func trim(to limit: Int = 256 * 1024 * 1024) {
        let keys: Set<URLResourceKey> = [.fileSizeKey, .contentModificationDateKey]
        let files = (try? FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: Array(keys), options: .skipsHiddenFiles)) ?? []
        let entries = files.filter { ["png", "thumb"].contains($0.pathExtension) }.compactMap { url -> (URL, Int, Date)? in
            guard let values = try? url.resourceValues(forKeys: keys) else { return nil }
            return (url, values.fileSize ?? 0, values.contentModificationDate ?? .distantPast)
        }
        var total = entries.reduce(0) { $0 + $1.1 }
        for (url, size, _) in entries.sorted(by: { $0.2 < $1.2 }) where total > limit {
            if (try? FileManager.default.removeItem(at: url)) != nil { total -= size }
        }
    }
}

/// On-disk cache for Cloud upload thumbnails (`/api/image/<id>`, `/api/poster/<id>`),
/// keyed by upload ID so deleted, replaced, and expired uploads are forgotten immediately.
nonisolated struct CloudThumbnailDiskStore: Sendable {
    let directory: URL

    static let shared = Self(directory: URL.cachesDirectory
        .appending(path: Bundle.main.bundleIdentifier ?? "Screendrop", directoryHint: .isDirectory)
        .appending(path: "Cloud Thumbnails", directoryHint: .isDirectory))

    /// Extracts the Worker upload ID from `/api/image/<id>` or `/api/poster/<id>`.
    static func uploadID(from url: URL) -> String? {
        let parts = url.pathComponents.filter { $0 != "/" }
        guard parts.count >= 3, parts[0] == "api", (parts[1] == "image" || parts[1] == "poster") else {
            return nil
        }
        let id = parts[2]
        return id.isEmpty ? nil : id
    }

    private static func safePrefix(forUploadID id: String) -> String {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_"))
        let cleaned = id.unicodeScalars.map { allowed.contains($0) ? Character($0) : "_" }
        return "upload-" + String(cleaned) + "-"
    }

    private func digest(_ value: String) -> String {
        SHA256.hash(data: Data(value.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    func fileURL(for url: URL, pixels: Int) -> URL? {
        guard let id = Self.uploadID(from: url) else { return nil }
        let key = "v1:\(pixels):\(url.absoluteString)"
        return directory.appendingPathComponent(Self.safePrefix(forUploadID: id) + digest(key) + ".thumb")
    }

    func image(for url: URL, pixels: Int) -> CGImage? {
        guard let file = fileURL(for: url, pixels: pixels),
              let source = CGImageSourceCreateWithURL(file as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary),
              let image = CGImageSourceCreateImageAtIndex(source, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary) else {
            return nil
        }
        try? FileManager.default.setAttributes([.modificationDate: Date.now], ofItemAtPath: file.path)
        return image
    }

    func store(_ image: CGImage, for url: URL, pixels: Int) {
        guard let file = fileURL(for: url, pixels: pixels) else { return }
        CaptureThumbnailDiskCache.writeEncoded(image, to: file, directory: directory)
    }

    /// Forgets every cached thumbnail belonging to `uploadID` (both image and poster revisions).
    func remove(uploadID id: String) {
        let prefix = Self.safePrefix(forUploadID: id)
        let files = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        for file in files where file.pathExtension == "thumb" && file.lastPathComponent.hasPrefix(prefix) {
            try? FileManager.default.removeItem(at: file)
        }
    }

    /// Removes cached thumbnails whose upload ID is no longer in the Worker's live list.
    func prune(keepingUploadIDs liveIDs: Set<String>) {
        let allowedPrefixes = Set(liveIDs.map(Self.safePrefix(forUploadID:)))
        let files = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        for file in files where file.pathExtension == "thumb" && file.lastPathComponent.hasPrefix("upload-") {
            let name = file.lastPathComponent
            let matchesLive = allowedPrefixes.contains { name.hasPrefix($0) }
            if !matchesLive {
                try? FileManager.default.removeItem(at: file)
            }
        }
    }

    func trim(to limit: Int = 64 * 1024 * 1024) {
        CaptureThumbnailDiskCache(directory: directory).trim(to: limit)
    }
}

/// The Library's decoded thumbnails in memory, readable without waiting for `CaptureLibraryThumbnails`, so a card
/// whose thumbnail is still here draws it in its first frame. Its room follows the thumbnails on screen.
nonisolated final class CaptureThumbnailMemory: @unchecked Sendable {
    /// One thumbnail view on screen, counted until it is let go.
    nonisolated final class Shown: Sendable {
        let bucket: Int
        private let memory: CaptureThumbnailMemory
        fileprivate init(memory: CaptureThumbnailMemory, bucket: Int) {
            self.memory = memory
            self.bucket = bucket
        }
        deinit { memory.count(-1, bucket: bucket) }
    }

    private let cache = NSCache<NSString, CGImage>()
    /// What a view asked for (capture, size, crop) to the key that request last resolved to. The key holds the
    /// file's size and date, which only the actor reads, so a view can't make it itself.
    private let keys = NSCache<NSString, NSString>()
    private let lock = NSLock()
    private var shown = 0
    private var shownBytes = 0

    init() {
        keys.countLimit = 2048
        applyBudget()
    }

    /// The sizes thumbnails are decoded at: a card up to 240 pt wide at 2x takes 480 px, 56% of 640's bytes.
    static func bucket(for pixelSize: CGFloat) -> Int { pixelSize <= 320 ? 320 : pixelSize <= 480 ? 480 : 640 }

    /// Room for about twice the thumbnails on screen, so the screenful just scrolled past comes back without a
    /// reload: at least 8 MB and 24 thumbnails, at most 24 MB. `shownBytes` counts each as a square of its size.
    /// Core Animation keeps a copy of each thumbnail it has drawn, so the real cost is about double.
    static func budget(shown: Int, shownBytes: Int) -> (bytes: Int, count: Int) {
        (min(max(2 * shownBytes, 8 << 20), 24 << 20), max(2 * shown, 24))
    }

    var limits: (bytes: Int, count: Int) { (cache.totalCostLimit, cache.countLimit) }

    func image(for key: NSString) -> CGImage? { cache.object(forKey: key) }

    /// The thumbnail a view's `request` last resolved to, if it is still here.
    func image(request: String) -> CGImage? {
        keys.object(forKey: request as NSString).flatMap { cache.object(forKey: $0) }
    }

    func link(_ request: String, to key: NSString) { keys.setObject(key, forKey: request as NSString) }

    func insert(_ image: CGImage, for key: NSString) {
        cache.setObject(image, forKey: key, cost: image.bytesPerRow * image.height)
    }

    /// Views keep the image they show, so this takes only what is off screen.
    func removeAll() {
        cache.removeAllObjects()
        keys.removeAllObjects()
    }

    /// For a thumbnail view while it is on screen at `bucket` px.
    func show(bucket: Int) -> Shown {
        count(1, bucket: bucket)
        return Shown(memory: self, bucket: bucket)
    }

    private func count(_ change: Int, bucket: Int) {
        lock.withLock {
            shown += change
            shownBytes += change * bucket * bucket * 4
            applyBudget()
        }
    }

    private func applyBudget() {
        let budget = Self.budget(shown: shown, shownBytes: shownBytes)
        cache.totalCostLimit = budget.bytes
        cache.countLimit = budget.count
    }
}

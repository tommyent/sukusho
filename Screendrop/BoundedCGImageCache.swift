import CoreGraphics
import Foundation

/// A byte-bounded LRU shared by active consumers. The last lease releases
/// every image; a generation check rejects work started before that release.
/// A consumer can also hold the one image it shows, which then leaves with its last hold.
/// The byte and count limits are for images nobody holds: a held image is on screen whatever the cache does, so
/// refusing or evicting it frees nothing and only stops the next consumer from sharing it.
nonisolated final class BoundedCGImageCache: @unchecked Sendable {
    nonisolated final class Lease: Sendable {
        private let cache: BoundedCGImageCache
        fileprivate init(cache: BoundedCGImageCache) { self.cache = cache }
        deinit { cache.endUse() }
    }

    /// Keeps one image shareable for as long as a consumer shows it.
    nonisolated final class Hold: Sendable {
        private let cache: BoundedCGImageCache?
        private let key: String
        fileprivate init(cache: BoundedCGImageCache?, key: String) {
            self.cache = cache
            self.key = key
        }
        deinit { cache?.endHold(key) }
    }

    private struct Entry {
        let image: CGImage
        /// Where `image`'s bytes live, for a consumer that shows them as a layer's contents.
        let surface: PurgeableIOSurface?
        let cost: Int
        var access: UInt64
    }

    private let lock = NSLock()
    private let byteLimit: Int
    private let countLimit: Int
    private var entries: [String: Entry] = [:]
    private var holds: [String: Int] = [:]
    private var bytes = 0
    private var users = 0
    private var epoch: UInt64 = 0
    private var access: UInt64 = 0

    init(byteLimit: Int, countLimit: Int) {
        self.byteLimit = byteLimit
        self.countLimit = countLimit
    }

    var generation: UInt64 { lock.withLock { epoch } }
    var retainedBytes: Int { lock.withLock { bytes } }

    func beginUse() -> Lease {
        lock.withLock { users += 1 }
        return Lease(cache: self)
    }

    private func endUse() {
        lock.withLock {
            users -= 1
            if users == 0 { clearLocked() }
        }
    }

    func removeAll() { lock.withLock { clearLocked() } }

    /// For a consumer that shows `key`'s image. When the last hold on a key ends, its image leaves the cache:
    /// nobody shows it any more, and other consumers' leases would otherwise keep it.
    func hold(_ key: String) -> Hold {
        lock.withLock { holds[key, default: 0] += 1 }
        return Hold(cache: self, key: key)
    }

    /// `key`'s image with a hold on it, taken under one lock, so nothing evicts it in between.
    func heldImage(for key: String) -> (image: CGImage, surface: PurgeableIOSurface?, hold: Hold)? {
        let entry: Entry? = lock.withLock {
            guard let entry = touchEntryLocked(key) else { return nil }
            holds[key, default: 0] += 1
            return entry
        }
        return entry.map { ($0.image, $0.surface, Hold(cache: self, key: key)) }
    }

    /// Caches `image` for a consumer that shows it, held from the start. When another consumer cached `key` first,
    /// that image comes back instead, so they share one decode. A stale `generation` is returned uncached and untracked.
    func insertHeld(_ image: CGImage, surface: PurgeableIOSurface? = nil, for key: String,
                    generation: UInt64) -> (image: CGImage, surface: PurgeableIOSurface?, hold: Hold) {
        let (shared, sharedSurface, tracked): (CGImage, PurgeableIOSurface?, Bool) = lock.withLock {
            if let cached = touchEntryLocked(key) {
                holds[key, default: 0] += 1
                return (cached.image, cached.surface, true)
            }
            if users > 0, epoch == generation {
                holds[key, default: 0] += 1
                storeLocked(image, surface: surface, for: key)
                return (image, surface, true)
            }
            return (image, surface, false)
        }
        return (shared, sharedSurface, Hold(cache: tracked ? self : nil, key: key))
    }

    private func endHold(_ key: String) {
        lock.withLock {
            let left = (holds[key] ?? 1) - 1
            holds[key] = left > 0 ? left : nil
            if left == 0, let removed = entries.removeValue(forKey: key) { bytes -= removed.cost }
        }
    }

    private func clearLocked() {
        entries.removeAll()
        bytes = 0
        epoch &+= 1
    }

    func image(for key: String) -> CGImage? { lock.withLock { touchLocked(key) } }

    func insert(_ image: CGImage, for key: String, generation: UInt64) {
        lock.withLock {
            guard users > 0, epoch == generation else { return }
            storeLocked(image, for: key)
        }
    }

    private func touchLocked(_ key: String) -> CGImage? { touchEntryLocked(key)?.image }

    private func touchEntryLocked(_ key: String) -> Entry? {
        guard var entry = entries[key] else { return nil }
        access &+= 1
        entry.access = access
        entries[key] = entry
        return entry
    }

    private func storeLocked(_ image: CGImage, surface: PurgeableIOSurface? = nil, for key: String) {
        let cost = image.bytesPerRow * image.height
        if holds[key] == nil {
            guard cost <= byteLimit, countLimit > 0 else { return }
            // Only what nobody holds counts against the limits, and only that can be evicted.
            var unheld = entries.filter { $0.key != key && holds[$0.key] == nil }
            var unheldBytes = unheld.values.reduce(0) { $0 + $1.cost }
            while unheldBytes + cost > byteLimit || unheld.count >= countLimit {
                guard let oldest = unheld.min(by: { $0.value.access < $1.value.access })?.key,
                      let removed = entries.removeValue(forKey: oldest) else { break }
                unheld[oldest] = nil
                unheldBytes -= removed.cost
                bytes -= removed.cost
            }
        }
        if let previous = entries.removeValue(forKey: key) { bytes -= previous.cost }
        access &+= 1
        entries[key] = Entry(image: image, surface: surface, cost: cost, access: access)
        bytes += cost
    }
}

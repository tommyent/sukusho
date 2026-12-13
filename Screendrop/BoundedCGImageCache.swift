import CoreGraphics
import Foundation

/// A byte-bounded LRU shared by active consumers. The last lease releases
/// every image; a generation check rejects work started before that release.
/// A consumer can also hold the one image it shows, which then leaves with its last hold.
nonisolated final class BoundedCGImageCache: @unchecked Sendable {
    nonisolated final class Lease: Sendable {
        private let cache: BoundedCGImageCache
        fileprivate init(cache: BoundedCGImageCache) { self.cache = cache }
        deinit { cache.endUse() }
    }

    /// Keeps one image shareable for as long as a consumer shows it.
    nonisolated final class Hold: Sendable {
        private let cache: BoundedCGImageCache
        private let key: String
        fileprivate init(cache: BoundedCGImageCache, key: String) {
            self.cache = cache
            self.key = key
        }
        deinit { cache.endHold(key) }
    }

    private struct Entry {
        let image: CGImage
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

    func image(for key: String) -> CGImage? {
        lock.withLock {
            guard var entry = entries[key] else { return nil }
            access &+= 1
            entry.access = access
            entries[key] = entry
            return entry.image
        }
    }

    func insert(_ image: CGImage, for key: String, generation: UInt64) {
        let cost = image.bytesPerRow * image.height
        lock.withLock {
            guard users > 0, epoch == generation, cost <= byteLimit, countLimit > 0 else { return }
            if let previous = entries.removeValue(forKey: key) { bytes -= previous.cost }
            while bytes + cost > byteLimit || entries.count >= countLimit {
                guard let oldest = entries.min(by: { $0.value.access < $1.value.access })?.key,
                      let removed = entries.removeValue(forKey: oldest) else { break }
                bytes -= removed.cost
            }
            access &+= 1
            entries[key] = Entry(image: image, cost: cost, access: access)
            bytes += cost
        }
    }
}

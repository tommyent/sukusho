// The file transaction behind the editor's saves and Convert › Save…: a file is replaced whole or not at all.
import Darwin
import Foundation
import Testing

/// Whether two files share their blocks on disk (an APFS clone), for the tests that keep an edited capture's
/// `.original`, `.base` and session copies from costing their size again (sd-mofy).
nonisolated enum CloneProbe {
    /// The temporary folder is on APFS, where `FileManager.copyItem` clones; elsewhere these tests don't apply.
    static var temporaryFolderIsAPFS: Bool {
        var info = statfs()
        guard statfs(FileManager.default.temporaryDirectory.path, &info) == 0 else { return false }
        return withUnsafeBytes(of: info.f_fstypename) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) } == "apfs"
    }

    /// A file of random bytes, flushed so its blocks are allocated before anything is cloned from it.
    static func writeRandomFile(at url: URL, bytes: Int = 1 << 20) throws {
        var data = Data(count: bytes)
        data.withUnsafeMutableBytes { _ = SecRandomCopyBytes(kSecRandomDefault, $0.count, $0.baseAddress!) }
        try data.write(to: url)
        let handle = try FileHandle(forWritingTo: url)
        try handle.synchronize()
        try handle.close()
    }

    /// The device offset of the file's first byte (`F_LOG2PHYS_EXT`).
    static func firstBlock(of url: URL) -> Int64? {
        let descriptor = open(url.path, O_RDONLY)
        guard descriptor >= 0 else { return nil }
        defer { close(descriptor) }
        var mapping = log2phys()
        mapping.l2p_contigbytes = 1 << 20
        return fcntl(descriptor, F_LOG2PHYS_EXT, &mapping) == -1 ? nil : mapping.l2p_devoffset
    }

    /// Bytes the file holds that no clone shares (`ATTR_CMNEXT_PRIVATESIZE`).
    static func privateBytes(of url: URL) -> Int64? {
        var request = attrlist()
        request.bitmapcount = u_short(ATTR_BIT_MAP_COUNT)
        request.forkattr = attrgroup_t(ATTR_CMNEXT_PRIVATESIZE)
        var buffer = [UInt8](repeating: 0, count: 64)
        guard getattrlist(url.path, &request, &buffer, buffer.count, UInt32(FSOPT_ATTR_CMN_EXTENDED)) == 0 else { return nil }
        // u_int32 length, then the off_t.
        return buffer.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 4, as: Int64.self) }
    }

    static func inode(of url: URL) -> (device: dev_t, inode: ino_t)? {
        var info = stat()
        return stat(url.path, &info) == 0 ? (info.st_dev, info.st_ino) : nil
    }

    /// `copy` is a clone of `source`: a file of its own (not a hard link, whose writes reach both names) on the
    /// same first block, with nothing of its own. A negative offset is a hole, not a block, so it never counts.
    static func isClone(_ copy: URL, of source: URL) -> Bool {
        guard let block = firstBlock(of: source), block >= 0,
              let sourceID = inode(of: source), let copyID = inode(of: copy),
              sourceID.device == copyID.device, sourceID.inode != copyID.inode else { return false }
        return firstBlock(of: copy) == block && privateBytes(of: copy) == 0
    }
}

@Suite struct ScreenshotEditFileTransactionTests {
    private func folder() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appending(path: "SukushoTransaction-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func text(_ url: URL) -> String? { (try? Data(contentsOf: url)).map { String(decoding: $0, as: UTF8.self) } }

    /// Astra OR1: Save… onto a file that exists. The old file is there until the new one has taken its place.
    @Test func aReplacedFileIsNeverDeletedFirst() throws {
        let folder = try folder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let results = folder.appending(path: "results")
        try FileManager.default.createDirectory(at: results, withIntermediateDirectories: true)
        let destination = folder.appending(path: "shot.jpg")
        try Data("the file already there".utf8).write(to: destination)
        let converted = results.appending(path: "shot.jpg")
        try Data("converted".utf8).write(to: converted)

        try ScreenshotEditFileTransaction.apply(replacements: [(converted, destination)])
        #expect(text(destination) == "converted")
        #expect(text(converted) == "converted")   // the result is copied, not moved
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path).sorted() == ["results", "shot.jpg"])

        // A new file that can't be read: the save fails and the old file is untouched, with nothing left beside it.
        try Data("the file already there".utf8).write(to: destination)
        #expect(throws: (any Error).self) {
            try ScreenshotEditFileTransaction.apply(replacements: [(results.appending(path: "gone.jpg"), destination)])
        }
        #expect(text(destination) == "the file already there")
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path).sorted() == ["results", "shot.jpg"])

        // A save that fails part-way puts back what it had already replaced.
        let locked = folder.appending(path: "locked")
        try FileManager.default.createDirectory(at: locked, withIntermediateDirectories: true)
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: locked.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: locked.path) }
        #expect(throws: (any Error).self) {
            try ScreenshotEditFileTransaction.apply(replacements: [(converted, destination), (converted, locked.appending(path: "shot.jpg"))])
        }
        #expect(text(destination) == "the file already there")
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path).sorted() == ["locked", "results", "shot.jpg"])
    }

    /// sd-mofy: a first save keeps `.original.png` and `.base.png` as copies of the capture through this
    /// transaction, which must clone them, so they cost no space of their own. Both installs: a new file
    /// (`moveItem`) and one replacing a file already there (`replaceItemAt`, every later save of `.base.png`).
    @Test(.enabled(if: CloneProbe.temporaryFolderIsAPFS))
    func installedCopiesShareTheSourcesBlocks() throws {
        let folder = try folder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let capture = folder.appending(path: "shot.png")
        try CloneProbe.writeRandomFile(at: capture)
        let original = folder.appending(path: "shot.original.png")
        let base = folder.appending(path: "shot.base.png")
        try CloneProbe.writeRandomFile(at: base, bytes: 1 << 18)

        try ScreenshotEditFileTransaction.apply(replacements: [(capture, original), (capture, base)])

        #expect(FileManager.default.contentsEqual(atPath: capture.path, andPath: original.path))
        #expect(FileManager.default.contentsEqual(atPath: capture.path, andPath: base.path))
        #expect(CloneProbe.isClone(original, of: capture))
        #expect(CloneProbe.isClone(base, of: capture))

        // The probe tells a real copy apart: the same bytes written again are not a clone.
        let written = folder.appending(path: "written.png")
        try Data(contentsOf: capture).write(to: written)
        let handle = try FileHandle(forWritingTo: written)
        try handle.synchronize()
        try handle.close()
        #expect(!CloneProbe.isClone(written, of: capture))

        // Nor does a hard link, though the real clones above leave the capture's blocks with no private bytes
        // at any name: it is the capture's own file, so a write through either name would change both.
        let linked = folder.appending(path: "linked.png")
        try FileManager.default.linkItem(at: capture, to: linked)
        #expect(CloneProbe.privateBytes(of: linked) == 0)
        #expect(CloneProbe.firstBlock(of: linked) == CloneProbe.firstBlock(of: capture))
        #expect(!CloneProbe.isClone(linked, of: capture))

        // Nor two files that are all hole: their offsets match (-1) because neither has a block.
        let sparse = [folder.appending(path: "sparse-a.png"), folder.appending(path: "sparse-b.png")]
        for url in sparse {
            #expect(FileManager.default.createFile(atPath: url.path, contents: nil))
            let handle = try FileHandle(forWritingTo: url)
            try handle.truncate(atOffset: 1 << 20)
            try handle.close()
        }
        #expect(CloneProbe.firstBlock(of: sparse[1]) == CloneProbe.firstBlock(of: sparse[0]))
        #expect(!CloneProbe.isClone(sparse[1], of: sparse[0]))
    }
}

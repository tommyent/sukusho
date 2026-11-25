// The note an optimized capture carries. It must stop counting when the file's contents change under it:
// the editor's saves keep a file's extended attributes, so a fresh render would otherwise pass for optimized.
import Foundation
import Testing

@Suite struct OptimizedMarkTests {
    private func write(_ byte: UInt8, count: Int, to file: URL) throws {
        let handle = try FileHandle(forWritingTo: file)
        try handle.truncate(atOffset: 0)
        try handle.write(contentsOf: Data(repeating: byte, count: count))
        try handle.close()
    }

    @Test func theNoteCountsOnlyWhileTheFileIsAsTheOptimizerLeftIt() throws {
        let file = FileManager.default.temporaryDirectory.appending(path: "SukushoMark-\(UUID().uuidString).png")
        defer { try? FileManager.default.removeItem(at: file) }
        try Data(repeating: 1, count: 600).write(to: file)

        #expect(!OptimizedMark.isCurrent(file))
        #expect(OptimizedMark.saving(of: file) == nil)

        OptimizedMark.set(1_000, on: file, effort: .fast)
        #expect(OptimizedMark.isCurrent(file))
        #expect(OptimizedMark.isCurrent(file, effort: .fast))
        #expect(!OptimizedMark.isCurrent(file, effort: .balanced))
        // A lossless pass never tried a JPEG's re-encode, so its note says nothing about one.
        #expect(OptimizedMark.reencode(of: file) == nil)
        // Optimize's own note: the quality it tried, and what the re-encode the file holds was made from.
        OptimizedMark.set(1_000, on: file, effort: .fast, reencode: .init(quality: 100, source: nil))
        #expect(OptimizedMark.reencode(of: file) == .init(quality: 100, source: nil))
        let source = String(repeating: "ab", count: 32)
        OptimizedMark.set(9_999_999_999, on: file, effort: .balanced, reencode: .init(quality: 100, source: source))
        #expect(OptimizedMark.reencode(of: file) == .init(quality: 100, source: source), "the longest note fits the read buffer")
        OptimizedMark.set(1_000, on: file, effort: .fast, reencode: .init(quality: 75, source: source))
        #expect(OptimizedMark.isCurrent(file, effort: .fast))
        #expect(OptimizedMark.originalBytes(of: file) == 1_000)
        #expect(OptimizedMark.originalBytes(of: file) == 1_000)
        #expect(OptimizedMark.saving(of: file)?.percent == "↓40%")

        // New contents written into the same file, as an edit's save does: the note is still attached
        // but no longer describes the file.
        try write(2, count: 900, to: file)
        #expect(!OptimizedMark.isCurrent(file))
        #expect(OptimizedMark.originalBytes(of: file) == nil)
        #expect(OptimizedMark.saving(of: file) == nil)

        // Nothing smaller came out: remembered as done, with no saving to show.
        OptimizedMark.set(900, on: file, effort: .balanced)
        #expect(OptimizedMark.isCurrent(file))
        #expect(OptimizedMark.saving(of: file) == nil)

        // A save or a revert takes the note off outright.
        OptimizedMark.clear(file)
        #expect(!OptimizedMark.isCurrent(file))
        #expect(OptimizedMark.originalBytes(of: file) == nil)
    }

    /// Astra OR5: other contents of exactly the same length.
    @Test func aRewriteOfTheSameLengthIsNotCurrent() throws {
        let file = FileManager.default.temporaryDirectory.appending(path: "SukushoMark-\(UUID().uuidString).png")
        defer { try? FileManager.default.removeItem(at: file) }
        try Data(repeating: 1, count: 600).write(to: file)
        OptimizedMark.set(1_000, on: file, effort: .balanced)
        let date = try #require(try FileManager.default.attributesOfItem(atPath: file.path)[.modificationDate] as? Date)

        try write(2, count: 600, to: file)
        try FileManager.default.setAttributes([.modificationDate: date.addingTimeInterval(3)], ofItemAtPath: file.path)
        #expect(!OptimizedMark.isCurrent(file))
        #expect(OptimizedMark.saving(of: file) == nil)   // the date moved, so no saving is shown either

        // Even with the old date put back, the contents give it away to the check that decides.
        try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: file.path)
        #expect(!OptimizedMark.isCurrent(file))
    }

    /// Fable 15 #1: an edited capture's size on disk counts its base, original and edit history, so the saving goes on
    /// the image's own row, never beside that total.
    @Test func theSavingSitsWithTheImageNotTheTotal() {
        let edited = OptimizedMark.sizeRows(total: 5_200_000, image: 1_282_848, keepsEdits: true, original: 1_900_000)
        #expect(edited.map(\.label) == ["Image", "Size on disk"])
        #expect(edited[0].value.hasSuffix("↓32%") && edited[0].help.hasPrefix("Optimized from"))
        #expect(!edited[1].value.contains("↓"))

        let plain = OptimizedMark.sizeRows(total: 1_282_848, image: 1_282_848, keepsEdits: false, original: 1_900_000)
        #expect(plain.map(\.label) == ["Size on disk"] && plain[0].value.hasSuffix("↓32%"))

        // Nothing smaller came out, or no note: no saving anywhere.
        #expect(!OptimizedMark.sizeRows(total: 900, image: 900, keepsEdits: false, original: 900)[0].value.contains("↓"))
        #expect(OptimizedMark.sizeRows(total: 900, image: 900, keepsEdits: true, original: nil)[0].help.isEmpty)
    }
}

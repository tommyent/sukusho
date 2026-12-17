import CoreGraphics
import Foundation
import ImageIO
import Testing
import UniformTypeIdentifiers

/// A screenshot put back from the Trash in Finder lands in the History folder with no row, so the Library never
/// listed it again (audit 2026-12-16, findings 5 and 6). These are the rules for which files get a row.
struct RowlessScreenshotTests {
    @Test func onlyAScreenshotsOwnImageFileCounts() {
        for name in ["screenshot_2026-12-16_101500.png", "screenshot_2026-12-16_101500_2.jpeg", "Photo.HEIC", "a.b.png"] {
            #expect(RowlessScreenshots.isScreenshotName(name), "\(name)")
        }
        // The files an edited capture keeps beside its image, a recording's files, and anything hidden or half-written.
        for name in ["shot.base.png", "shot.original.jpeg", "shot.png.sukusho", "shot.png.screendrop", "shot.png.sessions",
                     ".shot.png", ".DS_Store", "shot", "shot.mov", "shot.png.download"] {
            #expect(!RowlessScreenshots.isScreenshotName(name), "\(name)")
        }
    }

    @Test func aFilePutBackWithNoRowIsFoundWithItsDateAndSize() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("Sukusho-RowlessTests-\(UUID())")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let now = Date()
        let taken = now.addingTimeInterval(-86_400)
        func write(_ name: String, width: Int = 3, height: Int = 2, modified: Date = taken) throws {
            let url = folder.appendingPathComponent(name)
            let context = try #require(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                                 space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                                 bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
            let image = try #require(context.makeImage())
            let destination = try #require(CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil))
            CGImageDestinationAddImage(destination, image, nil)
            #expect(CGImageDestinationFinalize(destination))
            try FileManager.default.setAttributes([.creationDate: taken, .modificationDate: modified], ofItemAtPath: url.path)
        }
        try write("putback.png")
        try write("edited.png", width: 5, height: 4)
        try Data("{}".utf8).write(to: folder.appendingPathComponent("edited.png.sukusho"))
        try write("edited.base.png")
        try write("edited.original.png")
        try write("listed.png")
        // Still being written: a capture on its way in gets its row from the capture, not from here.
        try write("arriving.png", modified: now)
        try Data("not an image".utf8).write(to: folder.appendingPathComponent("broken.png"))
        try FileManager.default.setAttributes([.modificationDate: taken], ofItemAtPath: folder.appendingPathComponent("broken.png").path)
        try FileManager.default.createDirectory(at: folder.appendingPathComponent("folder.png"), withIntermediateDirectories: true)

        let found = RowlessScreenshots.find(in: folder, known: ["listed.png"], now: now)
        #expect(found.map(\.fileName) == ["edited.png", "putback.png"])
        let putBack = try #require(found.last)
        #expect(putBack.pixelWidth == 3 && putBack.pixelHeight == 2 && !putBack.hasEdits)
        #expect(abs(putBack.createdAt.timeIntervalSince(taken)) < 2, "it sorts where it was, not at today")
        let edited = try #require(found.first)
        #expect(edited.pixelWidth == 5 && edited.pixelHeight == 4 && edited.hasEdits)

        // Once each has its row, there is nothing left to find.
        #expect(RowlessScreenshots.find(in: folder, known: ["listed.png", "edited.png", "putback.png"], now: now).isEmpty)
        // A folder that isn't there yet (a fresh install) is not an error.
        #expect(RowlessScreenshots.find(in: folder.appendingPathComponent("missing"), known: [], now: now).isEmpty)
    }

    /// Deleted in the Library, put back in Finder (which gives the file a stand-in row), then Undo Move to Trash:
    /// one card, the one with the screenshot's title, not two for the same file.
    @MainActor @Test func undoingADeleteAfterPutBackLeavesOneRowForTheFile() throws {
        let taken = Date(timeIntervalSince1970: 1_800_000_000)
        func row(_ name: String, title: String? = nil, at date: Date) -> ScreenshotHistoryItem {
            var row = ScreenshotHistoryItem(id: UUID(), createdAt: date, updatedAt: date, fileName: name,
                                            pixelWidth: 40, pixelHeight: 30, hasEdits: false)
            row.displayName = title
            return row
        }
        let other = row("other.png", at: taken + 60)
        let original = row("shot.png", title: "Invoice", at: taken)
        let alsoDeleted = row("second.png", at: taken - 60)
        let standIn = row("shot.png", at: taken)

        let after = try #require(TrashedRows.restored([original, alsoDeleted], into: [other, standIn]))
        #expect(after.map(\.fileName) == ["other.png", "shot.png", "second.png"])
        #expect(after.first { $0.fileName == "shot.png" }?.id == original.id)
        #expect(after.first { $0.fileName == "shot.png" }?.displayName == "Invoice")
        // Nothing to do when the rows are all there.
        #expect(TrashedRows.restored([original], into: after) == nil)
    }
}

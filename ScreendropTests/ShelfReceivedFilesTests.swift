// Files another app only promises, as Mail and Safari do. The pasteboards here are the tests' own; asking a promise
// for its files works only inside a real drop, so that part is checked in a test VM.
import AppKit
import Testing
import UniformTypeIdentifiers

@MainActor
@Suite struct ShelfReceivedFilesTests {
    private final class Promiser: NSObject, NSFilePromiseProviderDelegate {
        func filePromiseProvider(_ provider: NSFilePromiseProvider, fileNameForType fileType: String) -> String { "attachment" }
        func filePromiseProvider(_ provider: NSFilePromiseProvider, writePromiseTo url: URL) async throws {}
    }

    /// A promise with a file's path beside it, as a drag from Photos has.
    private final class PhotoPromise: NSFilePromiseProvider {
        var file: URL?
        override func writableTypes(for pasteboard: NSPasteboard) -> [NSPasteboard.PasteboardType] {
            super.writableTypes(for: pasteboard) + [.fileURL]
        }
        override func pasteboardPropertyList(forType type: NSPasteboard.PasteboardType) -> Any? {
            type == .fileURL ? (file as NSURL?)?.pasteboardPropertyList(forType: type) : super.pasteboardPropertyList(forType: type)
        }
    }

    private let promiser = Promiser()

    private func board(_ objects: [NSPasteboardWriting], _ check: (NSPasteboard) throws -> Void) rethrows {
        let board = NSPasteboard(name: .init("SukushoReceivedTest-\(UUID().uuidString)"))
        defer { board.releaseGlobally() }
        board.clearContents()
        #expect(objects.isEmpty || board.writeObjects(objects))
        try check(board)
    }

    private func promise(_ type: UTType) -> NSFilePromiseProvider { NSFilePromiseProvider(fileType: type.identifier, delegate: promiser) }

    @Test func theShelfOpensForFilesAndPromisedFilesButNotTextOrLinks() {
        board([URL(fileURLWithPath: "/tmp/a.png") as NSURL]) { #expect(ShelfDrag.carriesFiles($0.types ?? [])) }
        board([promise(.pdf)]) {
            #expect(ShelfDrag.carriesFiles($0.types ?? []))
            #expect(ShelfDrag($0).isPromised)
            #expect(ShelfDrag($0).files.map(\.lastPathComponent) == ["1 file"])
        }
        board([NSURL(string: "https://example.com/page")!]) { #expect(!ShelfDrag.carriesFiles($0.types ?? [])) }
        board(["some text" as NSString, NSColor.red]) { #expect(!ShelfDrag.carriesFiles($0.types ?? [])) }
        // An older app's way of promising files.
        board([]) {
            let type = NSPasteboard.PasteboardType("Apple files promise pasteboard type")
            $0.declareTypes([type], owner: nil)
            $0.setPropertyList(["txt"], forType: type)
            #expect(ShelfDrag.carriesFiles($0.types ?? []))
            #expect(ShelfDrag($0).isPromised)
        }
    }

    @Test func aFileOnDiskDoesNotHideAnotherItemsPromise() {
        let local = URL(fileURLWithPath: "/tmp/Desk/picture.jpg")
        board([local as NSURL, promise(.png)]) {
            let drag = ShelfDrag($0)
            #expect(drag.isPromised)
            #expect(drag.files.count == 2)
            #expect(ShakeShelfFiles.canShareGallery(drag.files, workerSupportsGalleries: true))
        }
    }

    /// Seen with a real drag on macOS 27: the first item, a file on disk, also carried the drag's older promise types,
    /// and the shelf took the promise in its place.
    @Test func aFileOnDiskIsTakenAsItselfWhateverPromiseTypesItCarries() {
        func item(_ path: String) -> NSPasteboardItem {
            let item = NSPasteboardItem()
            item.setString(URL(fileURLWithPath: path).absoluteString, forType: .fileURL)
            item.setString("public.png", forType: NSPasteboard.PasteboardType("com.apple.pasteboard.promised-file-content-type"))
            for type in NSFilePromiseReceiver.readableDraggedTypes { item.setPropertyList(["png"], forType: .init(type)) }
            return item
        }
        #expect(ShelfDrag.fileOnDisk(item("/tmp/Desk/a picture.jpg")) == URL(fileURLWithPath: "/tmp/Desk/a picture.jpg"))
        #expect(ShelfDrag.fileOnDisk(item("/tmp/Made Up.photoslibrary/originals/F1.jpg")) == nil)
        #expect(ShelfDrag.fileOnDisk(NSPasteboardItem()) == nil)
    }

    @Test func severalPromisedPicturesCouldBeAGallery() {
        board([promise(.jpeg), promise(.png)]) {
            let drag = ShelfDrag($0)
            #expect(drag.files.count == 2)
            #expect(ShakeShelfFiles.canShareGallery(drag.files, workerSupportsGalleries: true))
        }
        board([promise(.jpeg), promise(.pdf)]) {
            #expect(!ShakeShelfFiles.canShareGallery(ShelfDrag($0).files, workerSupportsGalleries: true))
        }
    }

    @Test func aGalleryNeedsTwoImagesEvenAfterStoppingTheDrop() {
        board([promise(.jpeg), promise(.png)]) {
            #expect(ShakeShelfFiles.canShareGallery(ShelfDrag($0).files, workerSupportsGalleries: true))
        }
        let receipt = ShelfReceipt()
        let first = receipt.expect(1), second = receipt.expect(1)
        receipt.record(file("one.jpg"), from: first)
        receipt.finish()
        receipt.record(file("two.png"), from: second)
        #expect(!ShakeShelfFiles.canShareGallery(receipt.files, workerSupportsGalleries: true))
    }

    /// A photo's promised copy is taken, never the library's file; any other file on disk is used as it is.
    @Test func aPhotoComesAsItsPromisedCopy() {
        let photo = PhotoPromise(fileType: UTType.jpeg.identifier, delegate: promiser)
        photo.file = URL(fileURLWithPath: "/tmp/Made Up.photoslibrary/originals/F/F1.jpeg")
        board([photo]) { #expect(ShelfDrag($0).isPromised) }
        let other = PhotoPromise(fileType: UTType.jpeg.identifier, delegate: promiser)
        other.file = URL(fileURLWithPath: "/tmp/Desk/F1.jpeg")
        board([other]) {
            #expect(!ShelfDrag($0).isPromised)
            #expect(ShelfDrag($0).files.map(\.path) == ["/tmp/Desk/F1.jpeg"])
        }
        // Without a promise there is only the path.
        board([URL(fileURLWithPath: "/tmp/Made Up.photoslibrary/originals/F/F1.jpeg") as NSURL]) { #expect(!ShelfDrag($0).isPromised) }
    }

    private func file(_ name: String) -> URL { URL(fileURLWithPath: "/tmp/SukushoReceivedTest/\(name)") }

    /// One promise can bring several files, and its reader runs once for each. The end is told once.
    @Test func aDropIsDoneOnceEveryFileOfEveryPromiseCame() {
        let receipt = ShelfReceipt()
        let first = receipt.expect(1), second = receipt.expect(2)
        var ends = 0
        receipt.whenDone { ends += 1 }
        receipt.record(file("b1"), from: second)
        receipt.record(file("b1"), from: second)
        receipt.record(file("a"), from: first)
        #expect(ends == 0 && !receipt.isComplete)
        #expect((receipt.settled, receipt.total) == (2, 3))
        receipt.record(file("b2"), from: second)
        #expect(ends == 1)
        // In the drag's order, whichever came first; and a file more changes nothing.
        receipt.record(file("b3"), from: second)
        #expect(ends == 1)
        #expect(receipt.files == [file("a"), file("b1"), file("b2")])
    }

    @Test func aPromiseThatFailsLeavesTheOthersToGoOnAndIsNamed() {
        let receipt = ShelfReceipt()
        let good = receipt.expect(1), bad = receipt.expect(1)
        var files: [URL]?
        receipt.whenDone { files = receipt.files }
        receipt.record(file("quote.pdf"), failure: "The network connection was lost.", from: bad)
        #expect(files == nil)
        receipt.record(file("photo.jpg"), from: good)
        #expect(files == [file("photo.jpg")])
        #expect(receipt.failureNote?.title == "Couldn’t Get a File")
        #expect(receipt.failureNote?.detail == "quote.pdf: The network connection was lost.")
    }

    @Test func stopGoesOnWithWhatCameAndClosingGoesOnWithNothing() {
        let stopped = ShelfReceipt()
        let here = stopped.expect(1), slow = stopped.expect(1)
        var ends = 0
        stopped.whenDone { ends += 1 }
        stopped.record(file("here"), from: here)
        stopped.finish()
        stopped.record(file("slow"), from: slow)
        #expect(ends == 1 && stopped.files == [file("here")])

        let closed = ShelfReceipt()
        let only = closed.expect(1)
        closed.whenDone { ends += 1 }
        closed.cancel()
        closed.record(file("late"), from: only)
        #expect(ends == 1 && closed.files.isEmpty)

        // Files on disk are there from the start.
        ShelfReceipt(files: [file("a")]).whenDone { ends += 1 }
        #expect(ends == 2)
    }

    /// Only a drop's own folder is ever deleted.
    @Test func receivedFilesGoWithTheirFolderAndNothingElseDoes() throws {
        // Two folders deep, with the stray file in between: were `discard` ever wrong, it would delete only the test's own.
        let desk = FileManager.default.temporaryDirectory.appending(path: "SukushoReceivedTest-\(UUID().uuidString)/desk", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: desk.deletingLastPathComponent()) }
        let root = desk.appending(path: "received", directoryHint: .isDirectory)
        let kept = try ShelfReceivedFiles.makeFolder(in: root), gone = try ShelfReceivedFiles.makeFolder(in: root)
        let mine = desk.appending(path: "mine.txt")
        for url in [kept.appending(path: "a.txt"), gone.appending(path: "b.txt"), mine] { try Data("x".utf8).write(to: url) }
        ShelfReceivedFiles.discard([gone.appending(path: "b.txt"), mine, root], root: root)
        #expect(!FileManager.default.fileExists(atPath: gone.path))
        #expect(FileManager.default.fileExists(atPath: kept.appending(path: "a.txt").path))
        #expect(FileManager.default.fileExists(atPath: mine.path))
        #expect(!ShelfReceivedFiles.contains(mine, in: root))
    }

    @Test func receivedFilesGoToTheSaveFolder() {
        #expect(ShelfFileSave.goToSaveFolder([ShelfReceivedFiles.root.appending(path: "some drop/quote.pdf")]))
    }
}

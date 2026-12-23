import Foundation
import Testing

@Suite @MainActor
struct StageTrayTests {
    /// A test's own files, two folders deep: were a deletion ever wrong, it would stay inside.
    private struct Desk {
        /// Under its real path, as Finder and a bookmark give it: the temporary folder's own goes through a link.
        let outer = URL(fileURLWithPath: "/private" + FileManager.default.temporaryDirectory.path, isDirectory: true)
            .appending(path: "SukushoTrayTest-\(UUID().uuidString)", directoryHint: .isDirectory)
        var folder: URL { outer.appending(path: "desk/Stage Tray", directoryHint: .isDirectory) }
        var drops: URL { outer.appending(path: "desk/drops", directoryHint: .isDirectory) }
        var received: URL { StageTray.receivedRoot(in: folder) }
        var list: URL { folder.appending(path: "files.json") }

        init() throws {
            for url in [folder, drops, outer.appending(path: "desk/home")] {
                try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
            }
        }

        func file(_ name: String, _ contents: String = "x") throws -> URL {
            let url = outer.appending(path: "desk/home/\(name)", directoryHint: .notDirectory)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(contents.utf8).write(to: url)
            return url
        }

        /// A file as another app's promise leaves it, in a folder of its drop.
        func receivedFile(_ name: String, _ contents: String = "x") throws -> URL {
            let url = try ShelfReceivedFiles.makeFolder(in: drops).appending(path: name, directoryHint: .notDirectory)
            try Data(contents.utf8).write(to: url)
            return url
        }

        @MainActor func tray(look: @escaping StageTray.Look = StageTray.find) -> StageTray {
            StageTray(folder: folder, dropRoot: drops, look: look)
        }

        func remove() { try? FileManager.default.removeItem(at: outer) }
    }

    private func exists(_ url: URL) -> Bool { FileManager.default.fileExists(atPath: url.path) }
    private func names(_ tray: StageTray) -> [String] { tray.entries.map(\.url.lastPathComponent) }

    private func wait(_ what: Comment, for condition: () -> Bool) async {
        let deadline = ContinuousClock.now + .seconds(5)
        while !condition(), ContinuousClock.now < deadline { try? await Task.sleep(for: .milliseconds(5)) }
        #expect(condition(), what)
    }

    /// Adds, and waits until each file has the bookmark that finds it again.
    private func add(_ files: [URL], to tray: StageTray) async {
        #expect(await tray.add(files).isEmpty)
        await wait("bookmarks") { tray.entries.allSatisfy { $0.bookmark != nil } }
    }

    @Test func aTrayKeepsItsFilesOverARelaunchAndTakesEachOnce() async throws {
        let desk = try Desk()
        defer { desk.remove() }
        let a = try desk.file("a.png"), b = try desk.file("b.pdf"), c = try desk.file("c")
        let tray = desk.tray()
        await add([a, b], to: tray)
        await add([b, c, a], to: tray)
        #expect(names(tray) == ["a.png", "b.pdf", "c"])
        #expect(desk.tray().entries == tray.entries)
    }

    @Test func removeAndClearLeaveTheFilesAndTheLastOneCanBeUndone() async throws {
        let desk = try Desk()
        defer { desk.remove() }
        let files = try ["a", "b", "c", "d"].map { try desk.file($0) }
        let tray = desk.tray()
        await add(files, to: tray)
        #expect(!tray.canUndo)

        tray.selection = [tray.entries[1].id, tray.entries[3].id]
        tray.remove(tray.selection)
        #expect(names(tray) == ["a", "c"] && tray.selection.isEmpty)
        #expect(names(desk.tray()) == ["a", "c"])
        tray.undo()
        #expect(names(tray) == ["a", "b", "c", "d"])
        #expect(names(desk.tray()) == ["a", "b", "c", "d"])

        tray.clear()
        #expect(tray.entries.isEmpty && desk.tray().entries.isEmpty)
        // Dropped again before ⌘Z: still one entry.
        await add([files[2]], to: tray)
        tray.undo()
        #expect(names(tray).sorted() == ["a", "b", "c", "d"])
        #expect(!tray.canUndo)
        tray.undo()
        #expect(tray.entries.count == 4)
        #expect(files.allSatisfy(exists))
    }

    @Test func aMovedFileIsFollowedAndAGoneOneStaysAsMissing() async throws {
        let desk = try Desk()
        defer { desk.remove() }
        let moved = try desk.file("moved.png"), trashed = try desk.file("trashed.png"), gone = try desk.file("gone.png"), stays = try desk.file("stays.png")
        await add([moved, trashed, gone, stays], to: desk.tray())

        let home = moved.deletingLastPathComponent()
        let trash = home.appending(path: ".Trash", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: trash, withIntermediateDirectories: true)
        try FileManager.default.moveItem(at: moved, to: home.appending(path: "renamed.png"))
        try FileManager.default.moveItem(at: trashed, to: trash.appending(path: "trashed.png"))
        try FileManager.default.removeItem(at: gone)

        let tray = desk.tray()
        #expect(await tray.filesToRun().map(\.lastPathComponent) == ["renamed.png", "stays.png"])
        #expect(names(tray) == ["renamed.png", "trashed.png", "gone.png", "stays.png"])
        #expect(tray.missing == [tray.entries[1].id, tray.entries[2].id])
        #expect(names(desk.tray())[0] == "renamed.png")

        // Put Back.
        try FileManager.default.moveItem(at: trash.appending(path: "trashed.png"), to: trashed)
        tray.refresh()
        await wait("the file put back is found") { tray.missing.count == 1 }
        #expect(await tray.filesToRun().count == 3)
        // The renamed file dropped again is the entry it has already.
        await add([home.appending(path: "renamed.png")], to: tray)
        #expect(tray.entries.count == 4)
        tray.remove([tray.entries[2].id])
        #expect(names(tray) == ["renamed.png", "trashed.png", "stays.png"])
    }

    @Test func droppingARenamedSelectionKeepsRunLimitedToThatFile() async throws {
        let desk = try Desk()
        defer { desk.remove() }
        let old = try desk.file("old.png"), other = try desk.file("other.png")
        let new = old.deletingLastPathComponent().appending(path: "new.png")
        let tray = desk.tray()
        await add([old, other], to: tray)
        tray.selection = [tray.entries[0].id]
        try FileManager.default.moveItem(at: old, to: new)
        await add([new], to: tray)
        await wait("the renamed file has one entry") { tray.entries.count == 2 }
        #expect(await tray.filesToRun() == [new])
    }

    @Test func runTakesTheSelectedFilesOrAll() async throws {
        let desk = try Desk()
        defer { desk.remove() }
        let files = try ["a", "b", "c"].map { try desk.file($0) }
        let tray = desk.tray()
        await add(files, to: tray)
        #expect(await tray.filesToRun() == files)
        tray.selection = [tray.entries[2].id, tray.entries[0].id]
        #expect(await tray.filesToRun() == [files[0], files[2]])
        // Only a missing one is selected: nothing, not all.
        try FileManager.default.removeItem(at: files[1])
        tray.selection = [tray.entries[1].id]
        #expect(await tray.filesToRun().isEmpty)
    }

    @Test func runSaysHowManyFilesItTakesAndTheMenuHowManyThereAre() async throws {
        let desk = try Desk()
        defer { desk.remove() }
        let files = try ["a", "b", "c"].map { try desk.file($0) }
        let tray = desk.tray()
        #expect(tray.runTitle == "Run" && tray.menuTitle == nil)
        await add(files, to: tray)
        #expect(tray.runTitle == "Run on 3 Files" && tray.menuTitle == "Stage Tray (3 Files)")
        tray.selection = [tray.entries[0].id, tray.entries[2].id]
        #expect(tray.runTitle == "Run on 2 Files" && tray.menuTitle == "Stage Tray (3 Files)")
        // A selected file that is gone isn't one Run takes.
        try FileManager.default.removeItem(at: files[2])
        tray.refresh()
        await wait("the file is missing") { !tray.missing.isEmpty }
        #expect(tray.runTitle == "Run on 1 File")
        #expect(tray.found.isDisjoint(with: tray.missing))
        tray.remove(Set(tray.entries.dropFirst().map(\.id)))
        #expect(tray.menuTitle == "Stage Tray (1 File)")
        #expect(tray.missing.isEmpty)
        #expect(tray.found == [tray.entries[0].id])
        tray.undo()
        #expect(tray.missing == [tray.entries[2].id])
    }

    /// The app it was dragged to may still be copying it, and nothing says when it is done.
    @Test func aReceivedFileDraggedOutStaysUntilTheNextLaunch() async throws {
        let desk = try Desk()
        defer { desk.remove() }
        let tray = desk.tray()
        await add([try desk.receivedFile("dragged.pdf", "one"), try desk.receivedFile("other.pdf", "two")], to: tray)
        let dragged = tray.entries[0].url, other = tray.entries[1].url
        tray.noteDraggedOut([dragged])
        tray.clear()
        // The next removal ends the Undo that held both.
        await add([try desk.file("own.png")], to: tray)
        tray.clear()
        await wait("the other one goes") { !exists(other) }
        #expect(exists(dragged))
        desk.tray().deleteLeftovers()
        await wait("the dragged one goes at the next launch") { !exists(dragged) }
    }

    /// One file on a server that is gone holds up neither the app nor the others.
    @Test func filesAreLookedForOffTheMainActorAndASilentOneIsLeftOut() async throws {
        let desk = try Desk()
        defer { desk.remove() }
        let quick = try desk.file("quick"), silent = try desk.file("silent")
        let gate = DispatchSemaphore(value: 0)
        let tray = desk.tray { entry in
            #expect(!Thread.isMainThread)
            if entry.path.hasSuffix("silent") { gate.wait() }
            return entry
        }
        _ = await tray.add([quick, silent])
        #expect(await tray.filesToRun(within: .milliseconds(200)) == [quick])
        #expect(tray.missing.isEmpty)
        gate.signal()
        gate.signal()
        #expect(await tray.filesToRun() == [quick, silent])
    }

    @Test func makingAnEntryURLDoesNotLookUpThePathOnDisk() throws {
        let desk = try Desk()
        defer { desk.remove() }
        // A directory now at the file's path must only be discovered by the background lookup.
        let entry = StageTray.Entry(id: UUID(), path: desk.folder.path)
        #expect(!entry.url.hasDirectoryPath)
        #expect(StageTray.find(entry) == nil)
    }

    @Test func replaceOriginalsTakesTheEntryAlong() async throws {
        let desk = try Desk()
        defer { desk.remove() }
        let old = try desk.file("shot.png"), other = try desk.file("other.png"), new = try desk.file("shot.webp")
        let tray = desk.tray()
        await add([old, other], to: tray)
        try FileManager.default.removeItem(at: old)
        tray.follow(old, to: new)
        #expect(await tray.filesToRun() == [new, other])
        #expect(names(desk.tray()) == ["shot.webp", "other.png"])
    }

    @Test func undoAfterDroppingTheSameAttachmentAgainKeepsOneCopy() async throws {
        let desk = try Desk()
        defer { desk.remove() }
        let tray = desk.tray()
        await add([try desk.receivedFile("quote.pdf"), try desk.file("other")], to: tray)
        tray.clear()
        await add([try desk.receivedFile("quote.pdf")], to: tray)
        tray.undo()
        #expect(names(tray).sorted() == ["other", "quote.pdf"])
        #expect(try ScreendropStorage.folderContents(at: desk.received).count == 1)

        tray.clear()
        await add([try desk.receivedFile("quote.pdf")], to: tray)
        tray.clear()
        tray.undo()
        // A further drop waits for queued deletions to finish.
        await add([try desk.file("another")], to: tray)
        #expect(await tray.filesToRun().map(\.lastPathComponent) == ["quote.pdf", "another"])
    }

    @Test func receivedFilesLastAsLongAsTheirEntry() async throws {
        let desk = try Desk()
        defer { desk.remove() }
        let own = try desk.file("own.png")
        let sent = try desk.receivedFile("quote.pdf", "one")
        let tray = desk.tray()
        await add([own, sent], to: tray)
        // What the shelf does with a drop once it is handed on.
        ShelfReceivedFiles.discard([own, sent], root: desk.drops)
        let kept = tray.entries[1].url
        #expect(kept.path.hasPrefix(desk.received.path + "/") && kept.lastPathComponent == "quote.pdf")
        #expect(try String(contentsOf: kept, encoding: .utf8) == "one")

        // The same attachment again is the one entry; another of the same name isn't.
        await add([try desk.receivedFile("quote.pdf", "one")], to: tray)
        #expect(tray.entries.count == 2)
        await add([try desk.receivedFile("quote.pdf", "two")], to: tray)
        #expect(tray.entries.count == 3)
        let second = tray.entries[2].url

        // A relaunch keeps them, and deletes what no entry names.
        let stray = try ShelfReceivedFiles.makeFolder(in: desk.received)
        let relaunched = desk.tray()
        relaunched.deleteLeftovers()
        await wait("the stray folder goes") { !exists(stray) }
        #expect(exists(kept) && exists(second))

        // Removed, but ⌘Z can bring it back.
        relaunched.remove([relaunched.entries[1].id])
        relaunched.undo()
        #expect(relaunched.entries[1].url == kept)
        relaunched.remove([relaunched.entries[1].id])
        // Removed for good by the next removal, while a run still reads it.
        relaunched.isInUse = { $0 == kept }
        relaunched.remove([relaunched.entries[1].id])
        try await Task.sleep(for: .milliseconds(100))
        #expect(exists(kept) && exists(second))
        relaunched.isInUse = { _ in false }
        relaunched.deleteLeaving()
        await wait("the received file goes") { !exists(kept.deletingLastPathComponent()) }
        // The last removal can still be undone.
        #expect(exists(second) && exists(own))
        relaunched.clear()
        await wait("the second one goes") { !exists(second) }
        #expect(exists(own))
    }

    /// Moving to a Mac with another account name brings the tray's folder under a new path, with the old ones in its list.
    @Test func receivedFilesComeAlongToAHomeWithAnotherName() async throws {
        let desk = try Desk()
        defer { desk.remove() }
        let own = try desk.file("own.png")
        await add([own, try desk.receivedFile("quote.pdf", "one")], to: desk.tray())
        let newHome = desk.outer.appending(path: "desk/new home", directoryHint: .isDirectory)
        let folder = newHome.appending(path: "Stage Tray", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: newHome, withIntermediateDirectories: true)
        // Copied, not moved: a bookmark would follow a move.
        try FileManager.default.copyItem(at: desk.folder, to: folder)
        try FileManager.default.removeItem(at: desk.folder)

        let tray = StageTray(folder: folder, dropRoot: desk.drops)
        tray.deleteLeftovers()
        // A drop waits for the deletions queued before it.
        #expect(await tray.add([]).isEmpty)
        let kept = tray.entries[1].url
        #expect(kept.path.hasPrefix(StageTray.receivedRoot(in: folder).path + "/"))
        #expect(await tray.filesToRun() == [own, kept])
        #expect(try String(contentsOf: kept, encoding: .utf8) == "one")
    }

    /// As with library-saved.json: what this build can't read may be a newer one's.
    @Test func aListThatCannotBeReadIsNeverOverwritten() async throws {
        let desk = try Desk()
        defer { desk.remove() }
        try Data("{\"version\": 9}".utf8).write(to: desk.list)
        let named = try ShelfReceivedFiles.makeFolder(in: desk.received)
        let tray = desk.tray()
        #expect(tray.isReadOnly)
        tray.deleteLeftovers()
        await add([try desk.file("a")], to: tray)
        #expect(names(tray) == ["a"])
        tray.clear()
        try await Task.sleep(for: .milliseconds(100))
        #expect(try String(contentsOf: desk.list, encoding: .utf8) == "{\"version\": 9}")
        #expect(exists(named))
    }

    /// A run deletes the files a drop brought, never the tray's; both have no place to be saved beside.
    @Test func theTraysReceivedFilesAreReceivedFilesThatARunLeavesAlone() {
        let file = StageTray.receivedRoot().appending(path: "some entry/quote.pdf")
        #expect(ShelfReceivedFiles.contains(file))
        #expect(ShelfFileSave.goToSaveFolder([file]))
        #expect(!ShelfReceivedFiles.contains(file, in: ShelfReceivedFiles.root))
    }

    @Test func whatIsLeftOutOfADropIsNamed() {
        #expect(ShakeShelfFiles.leftOutDetail([URL(fileURLWithPath: "/x/Holiday")]) == "Holiday. Drop the files inside it instead.")
        #expect(ShakeShelfFiles.leftOutDetail([URL(fileURLWithPath: "/x/Holiday"), URL(fileURLWithPath: "/x/Work")])
            == "Holiday, Work. Drop the files inside them instead.")
    }
}

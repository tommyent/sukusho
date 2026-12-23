//
//  StageTray.swift
//  Screendrop
//
//  The files the shelf's Stage Tray holds until the person takes them out:
//  closing the tray, a run and a relaunch keep them. It lists the person's own
//  files where they are and never changes them. Files another app sent have no
//  other place, so the tray keeps those in a folder of its own. Apart from the
//  tray's view, so it can be tested.
//

import Foundation
import Observation

@MainActor
@Observable
final class StageTray {
    nonisolated struct Entry: Identifiable, Codable, Equatable, Sendable {
        let id: UUID
        var path: String
        /// Finds the file again once it was moved or renamed.
        var bookmark: Data?
        /// The file's size when it was last looked at.
        var bytes: Int64?
        var url: URL { URL(fileURLWithPath: path, isDirectory: false) }
        /// The folder a received file has to itself.
        var receivedFolderName: String { url.deletingLastPathComponent().lastPathComponent }
    }

    /// Where an entry's file is now; nil when it is gone or in the Trash.
    typealias Look = @Sendable (Entry) -> Entry?

    nonisolated static let folder = ScreendropStorage.applicationSupportDirectory.appending(path: "Stage Tray", directoryHint: .isDirectory)
    nonisolated static func receivedRoot(in folder: URL = folder) -> URL { folder.appending(path: "Received", directoryHint: .isDirectory) }

    static let shared = StageTray(folder: folder)

    private(set) var entries: [Entry] = []
    /// The entries whose file couldn't be found when it was last looked for.
    private(set) var missing: Set<Entry.ID> = []
    /// The entries whose file answered at the last check. A picture is read only then, so that a file on a server that is
    /// gone doesn't hold up the others'.
    private(set) var found: Set<Entry.ID> = []
    var selection: Set<Entry.ID> = []
    /// What ⌘Z brings back: the last removal, each entry with the place it had.
    private var lastRemoved: [(index: Int, entry: Entry, wasMissing: Bool)] = []
    var canUndo: Bool { !lastRemoved.isEmpty }

    /// Whether a run still reads a received file, which then stays until it is done.
    @ObservationIgnored var isInUse: (URL) -> Bool = { _ in false }
    /// Received files dragged out: the app they went to may still be copying them, and nothing says when it is done.
    /// They stay until the next launch.
    @ObservationIgnored private var draggedOut: Set<String> = []
    /// Received files removed for good, not deleted yet.
    @ObservationIgnored private var leaving: [URL] = []
    /// Entries being looked for now.
    @ObservationIgnored private var looking: Set<Entry.ID> = []
    /// The saved list couldn't be read. It is left as it is, and so is every received file, which it may name.
    @ObservationIgnored private(set) var isReadOnly = false

    @ObservationIgnored private let listURL: URL
    @ObservationIgnored private let receivedRoot: URL
    @ObservationIgnored private let dropRoot: URL
    @ObservationIgnored private let look: Look

    /// The tray's own files: moved in, compared and deleted one after the other.
    private nonisolated static let ownFiles = DispatchQueue(label: "com.tommyent.Sukusho.tray.files", qos: .userInitiated)
    /// The person's files. Each look on its own, because one can wait on a macOS prompt or a server that is gone.
    private nonisolated static let looks = DispatchQueue(label: "com.tommyent.Sukusho.tray.looks", qos: .userInitiated, attributes: .concurrent)

    init(folder: URL, dropRoot: URL = ShelfReceivedFiles.root, look: @escaping Look = StageTray.find) {
        listURL = folder.appending(path: "files.json", directoryHint: .notDirectory)
        receivedRoot = Self.receivedRoot(in: folder)
        self.dropRoot = dropRoot
        self.look = look
        load()
    }

    // MARK: - The list

    private func load() {
        do {
            entries = try JSONDecoder().decode([Entry].self, from: Data(contentsOf: listURL)).map(inThisHome)
        } catch CocoaError.fileReadNoSuchFile {
            return
        } catch {
            isReadOnly = true
            NSLog("[Sukusho] Could not read the Stage Tray's list; leaving it as it is: %@", error.localizedDescription)
        }
    }

    /// The list keeps full paths, and a Mac with another account name has the tray's folder under a new one. A received
    /// file is known by its folder's name, a UUID, and is read from where that folder is now.
    private func inThisHome(_ entry: Entry) -> Entry {
        let folder = receivedRoot.appending(path: entry.receivedFolderName, directoryHint: .isDirectory)
        guard !ShelfReceivedFiles.contains(entry.url, in: receivedRoot), UUID(uuidString: entry.receivedFolderName) != nil,
              FileManager.default.fileExists(atPath: folder.path) else { return entry }
        var entry = entry
        entry.path = folder.appending(path: entry.url.lastPathComponent, directoryHint: .notDirectory).path
        return entry
    }

    private func save() {
        guard !isReadOnly else { return }
        do {
            try FileManager.default.createDirectory(at: listURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONEncoder().encode(entries).write(to: listURL, options: .atomic)
        } catch {
            NSLog("[Sukusho] Could not save the Stage Tray's list: %@", error.localizedDescription)
        }
    }

    /// Adds files at the end; one that is there already stays the one entry it is. Received ones are moved into the
    /// tray's own folder. Returns the names of those that couldn't be.
    func add(_ files: [URL]) async -> [String] {
        let received = (entries + lastRemoved.map(\.entry)).map(\.url).filter { ShelfReceivedFiles.contains($0, in: receivedRoot) }
        let (kept, failed) = await Self.running(on: Self.ownFiles) { [dropRoot, receivedRoot] in
            Self.takeIn(files, from: dropRoot, to: receivedRoot, holding: received)
        }
        for file in kept where !entries.contains(where: { $0.path == file.path }) {
            entries.append(Entry(id: UUID(), path: file.path))
        }
        save()
        refresh()
        return failed
    }

    private nonisolated static func takeIn(_ files: [URL], from dropRoot: URL, to receivedRoot: URL, holding: [URL]) -> (kept: [URL], failed: [String]) {
        var kept: [URL] = [], failed: [String] = []
        var holding = holding
        for file in files {
            guard ShelfReceivedFiles.contains(file, in: dropRoot) else {
                kept.append(file)
                continue
            }
            // The same attachment dropped again is another copy: the name and the contents say it is the same.
            if let existing = holding.first(where: { $0.lastPathComponent == file.lastPathComponent
                && FileManager.default.contentsEqual(atPath: $0.path, andPath: file.path) }) {
                kept.append(existing)
                continue
            }
            do {
                let place = try ShelfReceivedFiles.makeFolder(in: receivedRoot)
                    .appending(path: file.lastPathComponent, directoryHint: .notDirectory)
                do {
                    try FileManager.default.moveItem(at: file, to: place)
                } catch {
                    ShelfReceivedFiles.discard([place], root: receivedRoot)
                    throw error
                }
                holding.append(place)
                kept.append(place)
            } catch {
                failed.append(file.lastPathComponent)
            }
        }
        return (kept, failed)
    }

    /// Takes entries off the list; the files on disk stay.
    func remove(_ ids: Set<Entry.ID>) {
        let removed = entries.enumerated().filter { ids.contains($0.element.id) }.map {
            (index: $0.offset, entry: $0.element, wasMissing: missing.contains($0.element.id))
        }
        guard !removed.isEmpty else { return }
        // A drop can reclaim a received copy that Undo was holding.
        leaving += lastRemoved.map(\.entry.url).filter { file in
            ShelfReceivedFiles.contains(file, in: receivedRoot) && !entries.contains { $0.path == file.path }
        }
        lastRemoved = removed
        entries.removeAll { ids.contains($0.id) }
        missing.subtract(ids)
        found.subtract(ids)
        selection.subtract(ids)
        save()
        deleteLeaving()
    }

    func clear() { remove(Set(entries.map(\.id))) }

    /// Brings back the last removal or Clear.
    func undo() {
        guard canUndo else { return }
        for (index, entry, wasMissing) in lastRemoved where !entries.contains(where: { $0.path == entry.path }) {
            entries.insert(entry, at: min(index, entries.count))
            if wasMissing { missing.insert(entry.id) }
        }
        lastRemoved = []
        save()
        refresh()
    }

    /// Replace Originals put `new` in `old`'s place: the entry goes with it, not to the Trash.
    func follow(_ old: URL, to new: URL) {
        guard let index = entries.firstIndex(where: { $0.path == old.path }) else { return }
        moved(index, to: Entry(id: entries[index].id, path: new.path))
        save()
        refresh()
    }

    /// The entry at `index` is `entry` now. When another one has that file already, this one goes.
    private func moved(_ index: Int, to entry: Entry) {
        missing.remove(entry.id)
        if let existing = entries.first(where: { $0.id != entry.id && $0.path == entry.path }) {
            entries.remove(at: index)
            found.remove(entry.id)
            if selection.remove(entry.id) != nil { selection.insert(existing.id) }
        } else {
            entries[index] = entry
        }
    }

    // MARK: - What Run takes

    static func files(_ count: Int) -> String { count == 1 ? "1 File" : "\(count) Files" }

    /// Run says how many files it takes, the menu how many there are.
    var runTitle: String { chosen.isEmpty ? "Run" : "Run on \(Self.files(chosen.count))" }
    var menuTitle: String? { entries.isEmpty ? nil : "Stage Tray (\(Self.files(entries.count)))" }

    /// The selected files, or all when none is selected, without the missing ones.
    var chosen: [Entry] {
        entries.filter { (selection.isEmpty || selection.contains($0.id)) && !missing.contains($0.id) }
    }

    /// `chosen` as it is on disk now. A file that doesn't answer in time, on a server that is gone, is left out.
    func filesToRun(within limit: Duration = .seconds(2)) async -> [URL] {
        let ids = Set(chosen.map(\.id))
        refresh()
        let deadline = ContinuousClock.now + limit
        while !looking.isDisjoint(with: ids), ContinuousClock.now < deadline { try? await Task.sleep(for: .milliseconds(10)) }
        return entries.filter { ids.contains($0.id) && !missing.contains($0.id) && !looking.contains($0.id) }.map(\.url)
    }

    // MARK: - Files that moved or went

    /// Looks for every file again, off the main actor.
    func refresh() {
        for entry in entries where looking.insert(entry.id).inserted {
            Task {
                let found = await Self.running(on: Self.looks) { [look] in look(entry) }
                looking.remove(entry.id)
                // Meanwhile taken out, or moved by `follow`, which this look knows nothing of.
                guard let index = entries.firstIndex(where: { $0.id == entry.id }) else { return }
                guard entries[index].path == entry.path else { return refresh() }
                guard let found else {
                    self.found.remove(entry.id)
                    missing.insert(entry.id)
                    return
                }
                missing.remove(entry.id)
                self.found.insert(entry.id)
                guard found != entries[index] else { return }
                moved(index, to: found)
                save()
            }
        }
    }

    /// The file at its path if there is one, because many apps save by putting a new file there; else where its bookmark
    /// says it went. Never asks for anything and mounts nothing.
    nonisolated static func find(_ entry: Entry) -> Entry? {
        if isThere(entry.url) {
            var entry = entry
            entry.bookmark = (try? entry.url.bookmarkData()) ?? entry.bookmark
            entry.bytes = ScreendropStorage.fileMetadata(at: entry.url)?.size
            return entry
        }
        var isStale = false
        guard let bookmark = entry.bookmark,
              let url = try? URL(resolvingBookmarkData: bookmark, options: [.withoutUI, .withoutMounting], bookmarkDataIsStale: &isStale),
              isThere(url) else { return nil }
        return Entry(id: entry.id, path: url.path, bookmark: (try? url.bookmarkData()) ?? bookmark,
                     bytes: ScreendropStorage.fileMetadata(at: url)?.size)
    }

    private nonisolated static func isThere(_ url: URL) -> Bool {
        guard !url.pathComponents.contains(where: { $0 == ".Trash" || $0 == ".Trashes" }) else { return false }
        return (try? URL(fileURLWithPath: url.path).resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true
    }

    // MARK: - Received files

    /// Deletes the received files no entry names: what the last session removed. Call it once, at launch.
    func deleteLeftovers() {
        guard !isReadOnly else { return }
        // By name: a path spelled another way must not cost the file.
        let named = Set(entries.map(\.receivedFolderName))
        Self.ownFiles.async { [receivedRoot] in
            for folder in (try? ScreendropStorage.folderContents(at: receivedRoot)) ?? []
            where !named.contains(folder.lastPathComponent) {
                try? FileManager.default.removeItem(at: folder)
            }
        }
    }

    func noteDraggedOut(_ files: [URL]) { draggedOut.formUnion(files.map(\.path)) }

    /// Deletes the received files removed for good, but none that a run or a drag out may still read. Call it again when a run goes.
    func deleteLeaving() {
        let files = leaving.filter { !isInUse($0) && !draggedOut.contains($0.path) }
        guard !files.isEmpty else { return }
        leaving.removeAll(where: files.contains)
        Self.ownFiles.async { [receivedRoot] in ShelfReceivedFiles.discard(files, root: receivedRoot) }
    }

    private nonisolated static func running<Value: Sendable>(on queue: DispatchQueue, _ work: @escaping @Sendable () -> Value) async -> Value {
        await withCheckedContinuation { continuation in
            queue.async { continuation.resume(returning: work()) }
        }
    }
}

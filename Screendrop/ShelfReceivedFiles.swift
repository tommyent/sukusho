//
//  ShelfReceivedFiles.swift
//  Screendrop
//
//  Files another app only promises: a Mail attachment, a picture on a web page,
//  a photo in Photos. The drag holds no file, so the shelf asks for them inside
//  the drop and works on the copies it is sent. Apart from the shelf's views, so
//  it can be tested without a drag.
//

import AppKit
import Observation
import UniformTypeIdentifiers

/// Where received files are kept.
nonisolated enum ShelfReceivedFiles {
    /// Cleared at launch, when no upload can need them any more. A copy on the clipboard is a file of its own (ClipboardFiles).
    static let root = ClipboardFiles.temporaryFolder("Received Files")

    static func makeFolder(in root: URL = root) throws -> URL {
        let folder = root.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        return folder
    }

    /// Those the Stage Tray keeps are in its own folder (`StageTray.add`).
    static func contains(_ file: URL) -> Bool {
        contains(file, in: root) || contains(file, in: StageTray.receivedRoot())
    }

    static func contains(_ file: URL, in root: URL) -> Bool {
        file.path.hasPrefix(root.path + "/")
    }

    /// Deletes the received ones of `files`, each with the folder its drop was given. Any other file is left alone,
    /// the Stage Tray's received ones too.
    static func discard(_ files: [URL], root: URL = root) {
        for folder in Set(files.filter { contains($0, in: root) }.map { $0.deletingLastPathComponent() }) where folder.path != root.path {
            try? FileManager.default.removeItem(at: folder)
        }
    }
}

/// What a drag carries, read while it is still going on.
nonisolated struct ShelfDrag {
    static let types: [NSPasteboard.PasteboardType] = [.fileURL] + promiseTypes
    private static let promiseTypes = NSFilePromiseReceiver.readableDraggedTypes.map { NSPasteboard.PasteboardType($0) }
    private static let promisedContentType = NSPasteboard.PasteboardType("com.apple.pasteboard.promised-file-content-type")

    /// Files on disk or promised ones; text, a link or a colour is neither.
    static func carriesFiles(_ types: [NSPasteboard.PasteboardType]) -> Bool {
        types.contains(.fileURL) || promiseTypes.contains(where: types.contains)
    }

    /// The files, or stand-ins where they are promised: enough to say how many there are and whether they could be a
    /// gallery.
    let files: [URL]
    let isPromised: Bool

    init(_ pasteboard: NSPasteboard) {
        let onDisk = ShakeShelfFiles.fileURLs(on: pasteboard)
        guard Self.usesPromises(pasteboard, onDisk: onDisk) else {
            files = onDisk
            isPromised = false
            return
        }
        isPromised = true
        let items = Self.fileItems(pasteboard)
        files = items.count == 1 ? [URL(fileURLWithPath: "/1 file")] : items.map { item in
            if let file = Self.fileOnDisk(item) { return file }
            let type = item.string(forType: Self.promisedContentType).flatMap { UTType($0) }
            return URL(fileURLWithPath: "/file").appendingPathExtension(type?.preferredFilenameExtension ?? "")
        }
    }

    static func fileItems(_ pasteboard: NSPasteboard) -> [NSPasteboardItem] {
        (pasteboard.pasteboardItems ?? []).filter { carriesFiles($0.types) }
    }

    /// The file an item is taken from; nil when its promise is. macOS puts a drag's older promise types on its first
    /// item, whatever that is, so a file on disk there can look like a promise too.
    static func fileOnDisk(_ item: NSPasteboardItem) -> URL? {
        guard let text = item.string(forType: .fileURL), let file = (NSURL(string: text)?.filePathURL),
              !ShelfFileSave.isInPhotosLibrary(file) else { return nil }
        return file
    }

    /// A file URL can stand in for its own promise, never another item's. Photos' promise carries the name and edits.
    static func usesPromises(_ pasteboard: NSPasteboard, onDisk: [URL]) -> Bool {
        guard promiseTypes.contains(where: (pasteboard.types ?? []).contains) else { return false }
        return onDisk.isEmpty || onDisk.contains(where: ShelfFileSave.isInPhotosLibrary)
            || pasteboard.pasteboardItems?.contains { !$0.types.contains(.fileURL) && carriesFiles($0.types) } == true
    }
}

/// The files of one drop, some of them still on their way. Tells once, by `whenDone`, that none is left to wait for.
@MainActor
@Observable
final class ShelfReceipt {
    private struct Source {
        /// How many files it brings. One promise can bring several.
        var expected: Int
        var names: [String] = []
        var files: [URL] = []
        var failed = 0
        var settled: Int { files.count + failed }
    }

    struct Failure: Equatable {
        let name: String?
        let reason: String
    }

    private var sources: [Source] = []
    private(set) var failures: [Failure] = []
    private var isOver = false
    @ObservationIgnored private(set) var folder: URL?
    @ObservationIgnored private var whenDone: (() -> Void)?

    init(files: [URL] = []) {
        sources = files.map { Source(expected: 1, files: [$0]) }
    }

    /// In the drag's order.
    var files: [URL] {
        var seen: Set<URL> = []
        return sources.flatMap(\.files).filter { seen.insert($0).inserted }
    }
    var total: Int { sources.reduce(0) { $0 + max($1.expected, $1.settled) } }
    var settled: Int { sources.reduce(0) { $0 + $1.settled } }
    var isComplete: Bool { sources.allSatisfy { $0.settled >= $0.expected } }

    /// Reads a drop. Every promise is asked for its files here, so call it inside the drop: asked at any other time,
    /// macOS 27 ends the app. Nil when the drop has no files, or no folder could be made for them.
    static func receive(_ pasteboard: NSPasteboard, root: URL = ShelfReceivedFiles.root) -> ShelfReceipt? {
        let onDisk = ShakeShelfFiles.fileURLs(on: pasteboard)
        if ShelfDrag.usesPromises(pasteboard, onDisk: onDisk) {
            let objects = pasteboard.readObjects(forClasses: [NSFilePromiseReceiver.self, NSURL.self],
                                                 options: [.urlReadingFileURLsOnly: true]) ?? []
            let promises = objects.contains { $0 is NSFilePromiseReceiver }
            if promises, let folder = try? ShelfReceivedFiles.makeFolder(in: root) {
                let receipt = ShelfReceipt()
                receipt.folder = folder
                // One object for each item, in the same order.
                let items = ShelfDrag.fileItems(pasteboard)
                for (index, object) in objects.enumerated() {
                    if items.count == objects.count, let file = ShelfDrag.fileOnDisk(items[index]) {
                        receipt.sources.append(Source(expected: 1, files: [file]))
                    } else if let promise = object as? NSFilePromiseReceiver { receipt.ask(promise, for: folder) }
                    else if let file = object as? URL { receipt.sources.append(Source(expected: 1, files: [file])) }
                }
                return receipt
            }
        }
        return onDisk.isEmpty ? nil : ShelfReceipt(files: onDisk)
    }

    private func ask(_ promise: NSFilePromiseReceiver, for folder: URL) {
        let index = expect(1)
        let queue = OperationQueue()
        // Every promise of a drag has to be given the same folder (Apple). The reader runs once per file.
        promise.receivePromisedFiles(atDestination: folder, options: [:], operationQueue: queue) { @Sendable file, error in
            // Under the folder's own spelling, so a file is known as received whatever path came back.
            let received = folder.appending(path: file.lastPathComponent, directoryHint: .notDirectory)
            let reason = error?.localizedDescription
            Task { @MainActor in self.record(received, failure: reason, from: index) }
        }
        sources[index].names = promise.fileNames
        sources[index].expected = max(1, promise.fileNames.count)
    }

    /// Adds a promise that brings `count` files; returns its place.
    func expect(_ count: Int) -> Int {
        sources.append(Source(expected: count))
        return sources.count - 1
    }

    /// One file came, or failed. Anything that comes after the wait is over is deleted.
    func record(_ file: URL, failure: String? = nil, from index: Int) {
        guard !isOver else {
            if let folder, file.deletingLastPathComponent().path == folder.path { try? FileManager.default.removeItem(at: file) }
            return
        }
        if let failure {
            let source = sources[index]
            let name = source.names.count == 1 ? source.names[0] : file.lastPathComponent
            sources[index].failed += 1
            failures.append(Failure(name: name.isEmpty || name == folder?.lastPathComponent ? nil : name, reason: failure))
        } else if !sources[index].files.contains(file) {
            sources[index].files.append(file)
        }
        if isComplete { finish() }
    }

    /// `action` runs once: when every file has come or failed, or at `finish()`. At once if that is already so.
    func whenDone(_ action: @escaping () -> Void) {
        whenDone = action
        if isComplete || isOver { finish() }
    }

    /// Goes on with what has arrived.
    func finish() {
        isOver = true
        let action = whenDone
        whenDone = nil
        action?()
    }

    /// The shelf was closed: nothing goes on, and what has arrived is deleted.
    func cancel() {
        isOver = true
        whenDone = nil
        if let folder { try? FileManager.default.removeItem(at: folder) }
    }

    /// Says what didn't come; nil when everything did.
    var failureNote: (title: String, detail: String)? {
        guard let first = failures.first else { return nil }
        let title = failures.count == 1 ? "Couldn’t Get a File" : "Couldn’t Get \(failures.count) Files"
        let names = failures.compactMap(\.name)
        let detail = names.isEmpty ? first.reason : "\(names.joined(separator: ", ")): \(first.reason)"
        return (title, detail)
    }
}

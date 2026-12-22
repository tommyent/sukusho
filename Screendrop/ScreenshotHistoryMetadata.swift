import Darwin
import Foundation
import ImageIO

/// Keep an index this build cannot fully read intact, even when later mutations try to save it.
struct ScreenshotHistoryMetadata<Row: Codable> {
    private(set) var isReadOnly = true
    private(set) var unreadableRowIndices: [Int] = []
    /// What the Library says while the index is read-only; nil once it was read whole. The start has to say it all:
    /// the bar shows one line, cut to its width, with the rest in its help tag.
    var problem: String? {
        isReadOnly ? "New screenshots won’t stay in the Library: Sukusho can’t read all of its history file (history.json). "
            + "The screenshots are safe on disk, but no change to the Library is saved until the file can be read." : nil
    }

    mutating func load(from url: URL) -> [Row] {
        isReadOnly = true
        unreadableRowIndices = []
        do {
            let data: Data
            do {
                data = try Data(contentsOf: url)
            } catch {
                let error = error as NSError
                if error.domain == NSCocoaErrorDomain, error.code == NSFileReadNoSuchFileError {
                    isReadOnly = false
                    return []
                }
                throw error
            }
            guard let rows = try JSONSerialization.jsonObject(with: data) as? [Any] else {
                throw CocoaError(.fileReadCorruptFile)
            }
            var items: [Row] = []
            for (index, row) in rows.enumerated() {
                do {
                    let rowData = try JSONSerialization.data(withJSONObject: row, options: .fragmentsAllowed)
                    items.append(try JSONDecoder().decode(Row.self, from: rowData))
                } catch {
                    unreadableRowIndices.append(index)
                    NSLog("[Screendrop] Could not read history row %d; keeping the original index read-only: %@", index, error.localizedDescription)
                }
            }
            isReadOnly = !unreadableRowIndices.isEmpty
            return items
        } catch {
            NSLog("[Screendrop] Could not read history; keeping the original index read-only: %@", error.localizedDescription)
            return []
        }
    }

    func save(_ items: [Row], to url: URL) throws {
        guard !isReadOnly else {
            throw NSError(domain: "Screendrop.History", code: 1, userInfo: [
                NSLocalizedDescriptionKey: "The Library index could not be fully read. The original history.json has been preserved; use a compatible Sukusho build before saving Library changes."
            ])
        }
        let data = try JSONEncoder().encode(items)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url, options: .atomic)
    }
}

/// Undo Move to Trash puts rows back. A file put back in Finder first may already have a stand-in row
/// (`RowlessScreenshots`), under another id and without its title or tags: the row it had takes that one's place.
enum TrashedRows {
    /// `items` with `rows` back in, newest first; nil when every row is already there.
    static func restored(_ rows: [ScreenshotHistoryItem], into items: [ScreenshotHistoryItem]) -> [ScreenshotHistoryItem]? {
        let restored = rows.filter { row in !items.contains { $0.id == row.id } }
        guard !restored.isEmpty else { return nil }
        let names = Set(restored.map(\.fileName))
        return (items.filter { !names.contains($0.fileName) } + restored).sorted { $0.createdAt > $1.createdAt }
    }
}

/// Screenshot files in the History folder that no row names. Deleting a capture moves its files to the Trash and drops
/// its row; putting the image back in Finder returns the file with nothing to list it. A screenshot taken while
/// history.json couldn't be written is left the same way.
nonisolated enum RowlessScreenshots {
    struct Found: Equatable, Sendable {
        let fileName: String
        let createdAt: Date
        let pixelWidth: Int
        let pixelHeight: Int
        let hasEdits: Bool
    }

    static let imageExtensions: Set<String> = ["png", "jpg", "jpeg", "heic", "heif", "tiff", "tif", "gif", "webp", "bmp"]
    /// A file changed more recently than this may still be on its way in; the capture writing it gives it its row.
    static let settleInterval: TimeInterval = 10

    /// A capture's own image: not hidden, and not the base or the original an edited capture keeps beside it.
    static func isScreenshotName(_ name: String) -> Bool {
        guard !name.hasPrefix("."), imageExtensions.contains((name as NSString).pathExtension.lowercased()) else { return false }
        let tag = ((name as NSString).deletingPathExtension as NSString).pathExtension.lowercased()
        return tag != "base" && tag != "original"
    }

    /// The readable images in `directory` that are captures' own files, aren't named in `known` and have been left
    /// alone for `settleInterval`, in name order.
    static func find(in directory: URL, known: Set<String>, now: Date) -> [Found] {
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .creationDateKey, .contentModificationDateKey]
        // No keys asked for up front: only the few files with no row are looked at below.
        guard let files = try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) else {
            return []
        }
        let names = Set(files.map(\.lastPathComponent))
        return files.compactMap { file -> Found? in
            let name = file.lastPathComponent
            guard isScreenshotName(name), !known.contains(name),
                  let values = try? file.resourceValues(forKeys: keys), values.isRegularFile == true,
                  let modified = values.contentModificationDate, modified <= now.addingTimeInterval(-settleInterval),
                  let source = CGImageSourceCreateWithURL(file as CFURL, nil),
                  let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
                  var width = properties[kCGImagePropertyPixelWidth] as? Int,
                  var height = properties[kCGImagePropertyPixelHeight] as? Int, width > 0, height > 0 else { return nil }
            // Orientations 5 to 8 turn the image a quarter turn, as ScreenshotImageLoader.imageSize reads them.
            if let orientation = properties[kCGImagePropertyOrientation] as? Int, (5...8).contains(orientation) { swap(&width, &height) }
            return Found(fileName: name, createdAt: min(values.creationDate ?? modified, modified), pixelWidth: width, pixelHeight: height,
                         hasEdits: names.contains(name + "." + SukushoFileNames.editDocumentExtension)
                             || names.contains(name + "." + SukushoFileNames.legacyEditDocumentExtension))
        }.sorted { $0.fileName < $1.fileName }
    }
}

/// Saved (★) marks for History rows, in their own file beside history.json and keyed by capture ID. Builds from before
/// Saved rewrite history.json with only the keys they know, which dropped a `librarySavedAt` kept in the rows (VM,
/// 2026-11-16); this file is one they never open.
nonisolated enum CaptureSavedMarks {
    /// The file's marks, plus any a row still carries from when they lived in history.json and the file doesn't have.
    static func merged(file: [UUID: Date]?, rows: [(id: UUID, savedAt: Date?)]) -> [UUID: Date] {
        var marks = file ?? [:]
        for row in rows { if let date = row.savedAt, marks[row.id] == nil { marks[row.id] = date } }
        return marks
    }
}

/// A row that can carry a Saved mark: History's, read from the row only when it predates the marks file.
nonisolated protocol SavedMarkRow: Codable {
    var id: UUID { get }
    var librarySavedAt: Date? { get set }
}

/// library-saved.json. A file that can't be fully read is never replaced: like History's read-only guard, it keeps
/// marks this build couldn't read, and says why (Astra M1).
nonisolated struct SavedMarksFile {
    enum State: Equatable { case missing, loaded, unreadable }

    let url: URL
    private(set) var state = State.missing
    /// Why the file is unreadable, for the Library to show.
    private(set) var problem: String?

    init(url: URL) { self.url = url }

    /// The marks that could be read, entry by entry, so one bad value doesn't take the others with it.
    mutating func load() -> [UUID: Date] {
        problem = nil
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch {
            let error = error as NSError
            if error.domain == NSCocoaErrorDomain, error.code == NSFileReadNoSuchFileError {
                state = .missing
                return [:]
            }
            return unreadable("it couldn't be opened (\(error.localizedDescription))")
        }
        guard let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            return unreadable("it isn't a list of marks")
        }
        var marks: [UUID: Date] = [:]
        for (key, value) in object {
            // A date is a number of seconds, as JSONEncoder writes it; true and false aren't.
            guard let id = UUID(uuidString: key), let seconds = value as? NSNumber,
                  CFGetTypeID(seconds) != CFBooleanGetTypeID() else { continue }
            marks[id] = Date(timeIntervalSinceReferenceDate: seconds.doubleValue)
        }
        guard marks.count == object.count else {
            _ = unreadable("\(object.count - marks.count) of its \(object.count) entries couldn't be read")
            return marks
        }
        state = .loaded
        return marks
    }

    private mutating func unreadable(_ reason: String) -> [UUID: Date] {
        state = .unreadable
        problem = "Saved marks in \(url.lastPathComponent) can't be fully read: \(reason). Saved is read-only until it's fixed."
        return [:]
    }

    /// Throws, and leaves the file as it is, while it's unreadable.
    mutating func write(_ marks: [UUID: Date]) throws {
        guard state != .unreadable else {
            throw NSError(domain: "Sukusho.SavedMarks", code: 1, userInfo: [NSLocalizedDescriptionKey: problem ?? "Saved marks can't be read."])
        }
        let data = try JSONEncoder().encode(Dictionary(uniqueKeysWithValues: marks.map { ($0.key.uuidString, $0.value) }))
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url, options: .atomic)
        state = .loaded
    }
}

/// Change only the Saved field. Other Studio metadata, including keys from newer builds, stays in the project.
enum RecordingLibraryMark {
    @discardableResult
    static func change(at url: URL, from expected: Date?, to newDate: Date?, removeWhenEmpty: Bool = false) throws -> Bool {
        var project: [String: Any]
        var original: stat?
        var originalData: Data?
        do {
            let data = try RecordingSidecarQuarantine.readBounded(at: url, limit: RecordingPackageMedia.Sidecar.project.byteLimit)
            originalData = data
            guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                try? RecordingSidecarQuarantine.preserve(data, at: url)
                throw CocoaError(.fileReadCorruptFile)
            }
            project = object
            var attributes = stat()
            guard lstat(url.path, &attributes) == 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
            original = attributes
        } catch RecordingSidecarQuarantine.QuarantineError.missingSourceFile {
            guard newDate != nil else { return false }
            project = [:]
        }
        let formatter = ISO8601DateFormatter()
        // Studio writes whole seconds. An explicitly different project mark belongs to another save.
        if let value = project["librarySavedAt"] {
            guard let stamp = value as? String else {
                if let originalData { try? RecordingSidecarQuarantine.preserve(originalData, at: url) }
                throw CocoaError(.fileReadCorruptFile)
            }
            guard let expected, stamp == formatter.string(from: expected) else { return false }
        } else if expected != nil { return false }
        project["librarySavedAt"] = newDate.map { formatter.string(from: $0) }
        // Quarantine before modifying if the typed RecordingProjectMetadata decoder rejects the file;
        // abort the write if preservation cannot be verified.
        if let originalData {
            do {
                let decoder = JSONDecoder()
                decoder.dateDecodingStrategy = .iso8601
                _ = try decoder.decode(RecordingProjectMetadata.self, from: originalData)
            } catch {
                try RecordingSidecarQuarantine.preserve(originalData, at: url)
            }
        }
        if removeWhenEmpty && project.isEmpty {
            try FileManager.default.removeItem(at: url)
            return true
        }
        let data = try JSONSerialization.data(withJSONObject: project, options: [.prettyPrinted, .sortedKeys])
        try RecordingPackageMedia.Sidecar.project.validateWrite(data)
        // Modified order includes project.json. Saving a card isn't a content edit.
        let temporary = url.deletingLastPathComponent().appendingPathComponent(".\(UUID().uuidString).tmp")
        defer { try? FileManager.default.removeItem(at: temporary) }
        if original != nil { try FileManager.default.copyItem(at: url, to: temporary) }
        try data.write(to: temporary)
        if let original {
            let times = [original.st_atimespec, original.st_mtimespec]
            guard utimensat(AT_FDCWD, temporary.path, times, 0) == 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
        }
        if original != nil {
            guard rename(temporary.path, url.path) == 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
        } else {
            try FileManager.default.moveItem(at: temporary, to: url)
        }
        return true
    }
}

/// History and its Saved marks, read and written together.
struct MarkedHistory<Row: SavedMarkRow> {
    let historyURL: URL
    var history = ScreenshotHistoryMetadata<Row>()
    var marks: SavedMarksFile

    init(historyURL: URL, marksURL: URL) {
        self.historyURL = historyURL
        marks = SavedMarksFile(url: marksURL)
    }

    /// History still holds marks from before the marks file that the file hasn't durably taken yet. Until it has,
    /// History isn't rewritten, since that drops them (Astra M2).
    private(set) var historyHoldsMarks = false
    private var writeProblem: String?

    /// What the Library should show about the files, if anything.
    var problem: String? { marks.problem ?? writeProblem }

    /// The rows with their marks. Marks still in History from before the marks file move into it.
    mutating func load(launchDefaults: UserDefaults? = nil) -> [Row] {
        // Disable beta 1’s automatic marks if it opens this Library after a downgrade.
        launchDefaults?.set(true, forKey: "libraryRetroSave.v1")
        var rows = history.load(from: historyURL)
        let fileMarks = marks.load()
        let merged = CaptureSavedMarks.merged(file: fileMarks, rows: rows.map { ($0.id, $0.librarySavedAt) })
        historyHoldsMarks = rows.contains { $0.librarySavedAt != nil }
        writeProblem = nil
        // A History that couldn't be fully read changes nothing on disk, the marks file included: its unread rows may
        // carry marks the file doesn't, and the move waits for a launch that reads it all (Astra R5). The marks it did
        // read still show.
        if history.isReadOnly {
            for index in rows.indices { rows[index].librarySavedAt = merged[rows[index].id] }
            return rows
        }
        if merged != fileMarks {
            do {
                try marks.write(merged)
                historyHoldsMarks = false
            } catch {
                writeProblem = Self.problem(error)
            }
        } else if marks.state != .unreadable {
            historyHoldsMarks = false
        }
        for index in rows.indices { rows[index].librarySavedAt = merged[rows[index].id] }
        return rows
    }

    /// Writes the marks first, then History. Returns false when History was written but the marks couldn't be, so a
    /// mark just changed isn't kept. Throws, writing nothing, when History couldn't be fully read; and, leaving
    /// History as it is, when the marks couldn't be written while History still holds marks from before.
    @discardableResult
    mutating func save(_ rows: [Row]) throws -> Bool {
        // A History that couldn't be fully read holds rows `rows` doesn't, whose marks must stay: nothing is written.
        guard !history.isReadOnly else {
            try history.save(rows, to: historyURL)
            return false
        }
        var marksKept = true
        do {
            try marks.write(Dictionary(rows.compactMap { row in row.librarySavedAt.map { (row.id, $0) } }, uniquingKeysWith: max))
            historyHoldsMarks = false
            writeProblem = nil
        } catch {
            writeProblem = Self.problem(error)
            if historyHoldsMarks { throw error }
            marksKept = false
        }
        try history.save(rows, to: historyURL)
        return marksKept
    }

    private static func problem(_ error: any Error) -> String {
        "Saved marks couldn't be written (\(error.localizedDescription)). Saved changes aren't kept until that's fixed."
    }
}

struct CaptureSavedTargets {
    var ids: Set<UUID> = []
    var projects: Set<URL> = []
    var createdProjects: Set<URL> = []
    var isEmpty: Bool { ids.isEmpty && projects.isEmpty }
}

extension CaptureSavedTargets {
    /// Saved marks under their own dates, which `changeSaved(from:)` checks before it clears them and Undo puts back:
    /// each History row's, and each recording's project.json mark, which can differ from its rows'.
    static func byDate(rows: [ScreenshotHistoryItem], ids: Set<UUID>, projects: [URL: Date]) -> [Date: Self] {
        var marks: [Date: Self] = [:]
        for row in rows where ids.contains(row.id) {
            if let date = row.librarySavedAt { marks[date, default: Self()].ids.insert(row.id) }
        }
        for (project, date) in projects { marks[date, default: Self()].projects.insert(project) }
        return marks
    }
}

extension UndoManager {
    /// `name`: Add to Saved or Remove from Saved, for Undo and Redo alike. `apply(nextSaved)` runs on Undo.
    @MainActor
    func registerSavedChange(_ name: String, nextSaved: Bool, apply: @escaping @MainActor (Bool) -> Void) {
        registerUndo(withTarget: self) { manager in
            MainActor.assumeIsolated {
                apply(nextSaved)
                manager.registerSavedChange(name, nextSaved: !nextSaved, apply: apply)
            }
        }
        setActionName(name)
    }
}

extension MarkedHistory where Row == ScreenshotHistoryItem {
    func changeSaved(_ targets: CaptureSavedTargets, rows: inout [Row],
                     from expected: Date?, to date: Date?) throws -> CaptureSavedTargets {
        guard !history.isReadOnly, !historyHoldsMarks else { throw CocoaError(.fileReadCorruptFile) }
        var file = marks
        var values = file.load()
        guard file.state != .unreadable else { throw CocoaError(.fileReadCorruptFile) }
        var changed = CaptureSavedTargets()
        for row in rows where targets.ids.contains(row.id) && row.librarySavedAt == expected && values[row.id] == expected {
            values[row.id] = date
            changed.ids.insert(row.id)
        }
        do {
            for project in targets.projects {
                let missing = !FileManager.default.fileExists(atPath: project.path)
                if try RecordingLibraryMark.change(at: project, from: expected, to: date,
                                                   removeWhenEmpty: targets.createdProjects.contains(project)) {
                    changed.projects.insert(project)
                    if missing { changed.createdProjects.insert(project) }
                }
            }
            if !changed.ids.isEmpty { try file.write(values) }
        } catch {
            for project in changed.projects {
                try RecordingLibraryMark.change(at: project, from: date, to: expected,
                                                removeWhenEmpty: changed.createdProjects.contains(project))
            }
            throw error
        }
        for i in rows.indices where changed.ids.contains(rows[i].id) { rows[i].librarySavedAt = date }
        return changed
    }

    /// Run before the first scan. Keep the sidecar marks until both embedded copies are cleared, so a failed
    /// write can retry on the next launch without losing the IDs it still has to process.
    mutating func clearBetaOneUploadMarks(in rows: inout [Row], defaults: UserDefaults) throws {
        let key = "libraryClearedBetaOneUploadMarks.v1"
        guard !defaults.bool(forKey: key), !history.isReadOnly, marks.state != .unreadable, problem == nil else { return }
        let matching = rows.filter { row in
            guard let mark = row.librarySavedAt, let link = row.cloudURL, !link.isEmpty else { return false }
            return abs(mark.timeIntervalSince(row.updatedAt)) <= 1
        }
        if !matching.isEmpty {
            let ids = Set(matching.map(\.id))
            var sidecar = marks.load()
            guard marks.state == .loaded else { throw CocoaError(.fileReadCorruptFile) }
            for row in matching {
                if row.isVideo, let path = row.recordingSessionPath {
                    let project = URL(fileURLWithPath: path).appendingPathComponent("project.json")
                    try RecordingLibraryMark.change(at: project, from: row.librarySavedAt, to: nil)
                }
                sidecar.removeValue(forKey: row.id)
            }
            // A legacy copy of a mark in history.json would otherwise be imported again on the next open.
            let data = try Data(contentsOf: historyURL)
            guard var raw = try JSONSerialization.jsonObject(with: data) as? [[String: Any]] else {
                throw CocoaError(.fileReadCorruptFile)
            }
            var changed = false
            for i in raw.indices {
                if let key = raw[i]["id"] as? String, let id = UUID(uuidString: key), ids.contains(id),
                   raw[i].removeValue(forKey: "librarySavedAt") != nil { changed = true }
            }
            if changed { try JSONSerialization.data(withJSONObject: raw).write(to: historyURL, options: .atomic) }
            try marks.write(sidecar)
            for i in rows.indices where ids.contains(rows[i].id) {
                rows[i].librarySavedAt = nil
                NSLog("[Sukusho] Cleared beta 1 upload-only Saved mark %@", rows[i].id.uuidString)
            }
        }
        defaults.set(true, forKey: key)
    }
}

import AppKit
import ApplicationServices
import ImageIO
import Observation
import OSLog
import SwiftUI

/// Clipboard history as the popup and the Library's Clipboard page show it,
/// and what they do with an entry.
@MainActor
@Observable
final class ClipboardHistoryModel {
    static let shared = ClipboardHistoryModel()

    /// History as loaded, each clip with the Library capture it's a copy of (`ClipboardEntry.capture`).
    private(set) var entries: [ClipboardEntry] = []
    /// ★ Saved's captures (`ClipboardEntry.captureRow`): starred screenshots from History, as soon as they're starred,
    /// and starred recordings from the Library's last scan, which opening the popup starts (`popupWillOpen`).
    private(set) var savedCaptures: [ClipboardEntry] = []
    private(set) var hasLoaded = false
    /// The Library shows its Clipboard page; `showsSnippets` picks Snippets over History.
    var isShown = false
    var showsSnippets = false
    /// The Library page's selected entry.
    var librarySelectionIDs: Set<String> = []
    var librarySelection: String? {
        get { librarySelectionIDs.count == 1 ? librarySelectionIDs.first : nil }
        set { librarySelectionIDs = Set(newValue.map { [$0] } ?? []) }
    }
    private(set) var contentRevision = 0
    private(set) var savedCapturesRevision = 0
    /// A snippet just made with New Snippet, whose editor takes the keyboard so typing goes into it (Astra R3).
    var snippetAwaitingName: String?
    var snippetAwaitingFocus: ClipboardEntry.ID?
    /// The Library page's type filter.
    var libraryFilter: ClipboardFilter = .all
    /// Bumped each time the popup opens, so it starts from a clean search.
    private(set) var popupOpenings = 0
    let feedback = ActionFeedback(duration: ActionFeedback.textDuration)

    @ObservationIgnored private var captures: [LinkedCapture] = []
    @ObservationIgnored private var watchesCaptures = false
    @ObservationIgnored private var appNames: [String: String] = [:]
    @ObservationIgnored private var appIcons: [String: NSImage] = [:]
    @ObservationIgnored private var appIconLightness: [String: Bool] = [:]
    @ObservationIgnored private var loading: Task<Void, Never>?
    /// What `entries` was last read from: the store, its `revision` then, and the setting `presented` applied.
    private nonisolated struct LoadedFrom: Equatable {
        let store: ObjectIdentifier
        let revision: Int
        let usesModel: Bool
    }
    @ObservationIgnored private var loadedFrom: LoadedFrom?
    @ObservationIgnored private var sectionsCache = ClipboardSectionsCache()
    @ObservationIgnored private var savedChange: Task<Void, Never>?
    @ObservationIgnored private let logger = Logger(subsystem: "com.tommyent.Sukusho", category: "Clipboard")

    private init() {}

    private var store: ClipboardHistoryStore? { ClipboardMonitor.shared.store }

    func refresh() {
        CaptureIntelligence.warmModelAvailability()
        if !watchesCaptures {
            watchesCaptures = true
            watchCaptures()
        }
        guard let store else {
            if !entries.isEmpty {
                entries = []
                contentRevision &+= 1
            }
            SnippetExpander.shared.update([])
            loadedFrom = nil
            hasLoaded = true
            return
        }
        loading?.cancel()
        loading = Task {
            do {
                let source = LoadedFrom(store: ObjectIdentifier(store), revision: await store.revision,
                                        usesModel: ScreendropPreferences.libraryUsesIntelligence)
                guard !Task.isCancelled else { return }
                // Nothing was written since the last read: its 3,000 rows needn't be read and compared again.
                guard source != loadedFrom else {
                    // Still asked, as after every read: it works through the images one refresh at a time.
                    ClipboardDescriber.shared.update(entries, store: store)
                    hasLoaded = true
                    return
                }
                let fetched = try await store.entries(limit: 3000, includeArchive: true)
                guard !Task.isCancelled else { return }
                let linked = ClipboardList.linked(presented(fetched), to: captures)
                if linked != entries {
                    entries = linked
                    contentRevision &+= 1
                }
                SnippetExpander.shared.update(linked)
                // The revision from before the read: a write during it is read again next time.
                loadedFrom = source
                // Linked, so it leaves copies of Library captures alone.
                ClipboardDescriber.shared.update(linked, store: store)
            } catch {
                logger.error("Clipboard history can't be read: \(String(describing: error), privacy: .public)")
            }
            hasLoaded = true
        }
    }

    /// Drops cached rasterized app icons once no window or popup is open, while keeping
    /// clipboard entries resident so ⌃⌘V opens instantly with no loading flash.
    func trimWhenIdle() {
        guard AppActivationPolicy.isIdle && !ClipboardPopupPresenter.shared.isVisible else { return }
        appIcons = [:]
    }

    /// Apply the intelligence preference without changing stored descriptions.
    private func presented(_ loaded: [ClipboardEntry]) -> [ClipboardEntry] {
        let usesModel = ScreendropPreferences.libraryUsesIntelligence
        return loaded.map { entry in
            var entry = entry
            if !usesModel {
                entry.modelTitle = nil
                entry.keywords = []
                entry.category = nil
            }
            return entry
        }
    }

    /// The Library's screenshots, as their clips link to them. Read from History, which changes as soon as one is taken,
    /// starred, renamed or trashed, so a clip shows its capture's star at once, without waiting for a Library scan.
    private func libraryCaptures() -> [LinkedCapture] {
        ScreenshotHistoryStore.shared.items.compactMap { row in
            guard row.recordingSessionPath == nil, !row.isVideo else { return nil }
            // Only a name the user gave it: a copy keeps its own title otherwise (bug 13).
            let name = row.displayName?.trimmingCharacters(in: .whitespacesAndNewlines)
            return LinkedCapture(id: row.id.uuidString, path: row.url.standardizedFileURL.path, savedAt: row.librarySavedAt,
                                 name: name?.isEmpty == false ? name : nil, cloudURL: row.cloudURL)
        }
    }

    /// What ★ Saved lists of the Library: what Library › Saved lists of it (`LibrarySavedCard.cards`), each called as
    /// the Library calls it.
    private func savedCaptureRows() -> [ClipboardEntry] {
        let library = CaptureLibraryModel.shared.items.filter(\.isSaved)
        let titles = Dictionary(library.map { ($0.id, $0.title) }, uniquingKeysWith: { first, _ in first })
        var seen: Set<UUID> = []
        let shots = ScreenshotHistoryStore.shared.items.compactMap { row -> ClipboardEntry? in
            // As the Library's scan lists them: once, and only while the file is there.
            guard row.recordingSessionPath == nil, let saved = row.librarySavedAt, seen.insert(row.id).inserted,
                  ScreendropStorage.fileMetadata(at: row.url, requireTarget: true) != nil else { return nil }
            let id = row.id.uuidString
            let name = titles[id] ?? row.displayName ?? CaptureInsightRules.title(
                customName: nil, modelTitle: nil,
                sourceTitle: CaptureInsightRules.sourceTitle(appName: row.source?.appName, windowTitle: row.source?.windowTitle),
                dateTitle: CaptureLibraryItem.dateTitle(row.createdAt))
            return .captureRow(LinkedCapture(id: id, path: row.url.standardizedFileURL.path, savedAt: saved, name: name, isVideo: row.isVideo),
                               createdAt: row.createdAt, pixelWidth: row.pixelWidth, pixelHeight: row.pixelHeight,
                               sourceBundleID: row.source?.bundleIdentifier)
        }
        let recordings = library.filter { $0.session != nil }.map { item in
            ClipboardEntry.captureRow(LinkedCapture(id: item.id, path: item.fileURL.standardizedFileURL.path, savedAt: item.savedAt,
                                                    name: item.title, isVideo: true),
                                      createdAt: item.createdAt, pixelWidth: item.pixelWidth, pixelHeight: item.pixelHeight,
                                      sourceBundleID: item.source?.bundleIdentifier)
        }
        return shots + recordings
    }

    /// Reads the captures, and again each time they change; one watch at a time.
    private func watchCaptures() {
        let (links, saved) = withObservationTracking { (libraryCaptures(), savedCaptureRows()) } onChange: {
            Task { @MainActor in ClipboardHistoryModel.shared.watchCaptures() }
        }
        captures = links
        if saved != savedCaptures {
            savedCaptures = saved
            savedCapturesRevision &+= 1
        }
        relink()
    }

    private func relink() {
        guard !entries.isEmpty else { return }
        let updated = ClipboardList.linked(entries, to: captures)
        if updated != entries {
            entries = updated
            contentRevision &+= 1
        }
    }

    func popupWillOpen() {
        popupOpenings += 1
        refresh()
        // ★ Saved's starred recordings come from the Library's scan: one starts now unless one is under way or the
        // last one still stands, and the list fills in when it returns. Nothing waits for it.
        CaptureLibraryModel.shared.refreshIfStale()
    }

    func sections(filter: ClipboardFilter, query: String, includesSnippets: Bool = false,
                  includesSaved: Bool = false) -> [ClipboardList.Section] {
        let readsText = CaptureLibraryIndex.shared.readsText
        let generation = ClipboardSectionsCache.Generation(
            contentRevision: contentRevision,
            savedCapturesRevision: savedCapturesRevision,
            readsText: readsText,
            dayStart: Calendar.current.startOfDay(for: Date())
        )
        let key = ClipboardSectionsCache.QueryKey(
            filter: filter,
            query: query,
            includesSnippets: includesSnippets,
            includesSaved: includesSaved,
            isPopup: false
        )
        return sectionsCache.sections(generation: generation, key: key) {
            ClipboardList.sections(entries, filter: filter, query: CaptureLibraryQuery(query), includesSnippets: includesSnippets,
                                   includesSaved: includesSaved, readsText: readsText, appName: appName)
        }
    }

    /// The ⌃⌘V popup's list (`ClipboardList.popupSections`).
    func popupSections(filter: ClipboardFilter, query: String) -> [ClipboardList.Section] {
        let readsText = CaptureLibraryIndex.shared.readsText
        let generation = ClipboardSectionsCache.Generation(
            contentRevision: contentRevision,
            savedCapturesRevision: savedCapturesRevision,
            readsText: readsText,
            dayStart: Calendar.current.startOfDay(for: Date())
        )
        let key = ClipboardSectionsCache.QueryKey(
            filter: filter,
            query: query,
            includesSnippets: !query.isEmpty,
            includesSaved: query.isEmpty,
            isPopup: true
        )
        return sectionsCache.sections(generation: generation, key: key) {
            ClipboardList.popupSections(entries, filter: filter, query: CaptureLibraryQuery(query), savedCaptures: savedCaptures,
                                        readsText: readsText, appName: appName)
        }
    }

    /// What the Library's Clipboard page shows, saved clips included; the status bar counts the same.
    func librarySections(query: String) -> [ClipboardList.Section] {
        sections(filter: showsSnippets ? .snippets : libraryFilter, query: query, includesSaved: true)
    }

    /// The Clipboard page's sidebar count.
    var historyCount: Int { ClipboardList.onClipboardPage(entries.filter { $0.kind != .snippet }).count }
    var snippetCount: Int { entries.count { $0.kind == .snippet } }
    var savedCount: Int { entries.count { $0.isArchived } }

    func entry(_ id: ClipboardEntry.ID?) -> ClipboardEntry? {
        id.flatMap { id in entries.first { $0.id == id } }
    }

    // MARK: - Apps

    /// Nil when the app isn't on this Mac; the Information block then leaves Source out.
    func appName(_ bundleID: String?) -> String? {
        guard let bundleID else { return nil }
        if let name = appNames[bundleID] { return name.isEmpty ? nil : name }
        let name = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID)
            .map { FileManager.default.displayName(atPath: $0.path).replacingOccurrences(of: ".app", with: "") } ?? ""
        appNames[bundleID] = name
        return name.isEmpty ? nil : name
    }

    func appIcon(_ bundleID: String?) -> NSImage? {
        guard let bundleID else { return nil }
        // Cached first: every Library card asks, as it scrolls in.
        if let icon = appIcons[bundleID] { return icon }
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) else { return nil }
        // Rasterize once at 64x64 px (32pt @2x) inside an autoreleasepool so the multi-resolution
        // .icns NSImage, CGImageSource, and PNGReadPlugin are freed immediately instead of staying resident.
        let icon: NSImage = autoreleasepool {
            let bundle = Bundle(url: url)
            let file = bundle?.object(forInfoDictionaryKey: "CFBundleIconFile") as? String
            let resource = file.flatMap { bundle?.url(forResource: ($0 as NSString).deletingPathExtension, withExtension: "icns") }
            let raw = resource.flatMap(NSImage.init(contentsOf:))
                ?? NSWorkspace.shared.icon(forFile: url.path)
            return ScreenshotImageLoader.rasterizedIcon(raw, pointSize: 32)
        }
        appIcons[bundleID] = icon
        return icon
    }

    func libraryCardIcon(_ bundleID: String?) -> (image: NSImage, ringed: Bool)? {
        appIcon(bundleID).map { ($0, appIconIsLight(bundleID)) }
    }

    /// Whether an app's icon is light enough to need its ring on a Library card (`IconLightness`), measured once.
    func appIconIsLight(_ bundleID: String?) -> Bool {
        guard let bundleID else { return false }
        if let known = appIconLightness[bundleID] { return known }
        var rect = NSRect(x: 0, y: 0, width: 32, height: 32)
        guard let image = appIcon(bundleID)?.cgImage(forProposedRect: &rect, context: nil, hints: nil) else { return false }
        let light = IconLightness.isLight(image)
        appIconLightness[bundleID] = light
        return light
    }

    // MARK: - Actions

    enum Delivery {
        /// Into the app that was in front, or onto the clipboard when Sukusho may not type ⌘V.
        case paste
        case copy
        /// Text only, no formatting.
        case pastePlain
        /// Text only, onto the clipboard.
        case copyPlain

        var isPlain: Bool { self == .pastePlain || self == .copyPlain }
        var isCopy: Bool { self == .copy || self == .copyPlain }
    }

    /// Puts `entry` on the clipboard and, for a paste, types ⌘V into `target`.
    /// `beforePaste` hides the popup first, so the target gets the keystroke.
    /// `isWanted` is false once the popup that asked was dismissed: a recording can take a render to copy, and its
    /// paste then stays on the clipboard rather than land in an app the user has moved on from.
    func deliver(_ entry: ClipboardEntry, as delivery: Delivery, to target: NSRunningApplication?,
                 isWanted: @escaping () -> Bool = { true }, beforePaste: @escaping () -> Void = {}) {
        Task {
            let copied = if let capture = ClipboardList.captureToCopy(entry) { await copyCapture(capture) }
                         else { await restore(entry, plain: delivery.isPlain) }
            guard copied else {
                feedback.show("This entry's file is gone")
                return
            }
            guard !delivery.isCopy, isWanted() else {
                feedback.show("Copied")
                return
            }
            await pasteClipboard(into: target, beforePaste: beforePaste)
        }
    }

    /// ⌘V into `target`, for what is already on the clipboard.
    func pasteClipboard(into target: NSRunningApplication?, beforePaste: () -> Void) async {
        guard AXIsProcessTrusted() else {
            // Without Accessibility a paste can't be typed; the entry waits on the clipboard.
            feedback.show("Copied. To paste directly, allow Sukusho in Accessibility.")
            return
        }
        beforePaste()
        if let target, target != NSRunningApplication.current { target.activate() }
        // shortcut: a fixed 0.15 s lets the target take focus before ⌘V; wait for its activation if pastes go astray.
        try? await Task.sleep(for: .milliseconds(150))
        ClipboardWriter.typeCommandV()
    }

    /// The popup's paste up to ⌘V, for it and for agents: the clip back on the clipboard with its formats, and one
    /// more copy in history. False when its image file is gone or the pasteboard refused it.
    func restore(_ entry: ClipboardEntry, plain: Bool = false, shouldWrite: () -> Bool = { true }) async -> Bool {
        guard await ClipboardWriter.restore(entry, plain: plain, store: store,
                                            historyDirectory: ScreenshotHistoryStore.historyDirectory,
                                            shouldWrite: shouldWrite) else { return false }
        refresh()
        return true
    }

    /// A ★ Saved capture onto the clipboard as the Library's Copy puts it there, which history files as it files the
    /// Library's. False when its file is gone, or something newer was copied meanwhile.
    private func copyCapture(_ capture: LinkedCapture) async -> Bool {
        let turn = OptimizedImageCopy.shared.takeTurn()
        defer { OptimizedImageCopy.shared.finish(turn) }
        do {
            if !capture.isVideo {
                return try await ScreenshotFileActions.copyImageToClipboard(from: URL(fileURLWithPath: capture.path), turn: turn)
            }
            guard let item = CaptureLibraryModel.shared.items.first(where: { $0.id == capture.id }) else { return false }
            return try await CaptureLibraryModel.shared.copy([.capture(item)], turn: turn)
        } catch {
            logger.error("A saved capture can't be copied: \(String(describing: error), privacy: .public)")
            return false
        }
    }

    /// The whole kept history for the agent tools, read afresh rather than from `entries`, which loads only when shown
    /// and only the newest 3,000; nil while history is off.
    func loadEntries() async throws -> [ClipboardEntry]? {
        guard let store else { return nil }
        return presented(try await store.agentEntries())
    }

    /// Files an image copy Sukusho just wrote (`OptimizedImageCopy.copyNow`'s original) as a poll would, and returns
    /// its card, for the optimized image to go on later. Filed here, when it is written, rather than by the monitor:
    /// a swap that came before the next poll would otherwise leave history with no entry for the copy. The item
    /// carries `ownType`, so the poll leaves it alone. Nil while history is off or when a poll would skip it.
    func recordOwnCopy(_ item: NSPasteboardItem) async -> String? {
        guard let store,
              let capture = ClipboardPasteboardReader.ownCopy([item], ignoredApps: Set(ScreendropPreferences.clipboardIgnoredApps),
                                                              historyDirectory: ScreenshotHistoryStore.historyDirectory) else { return nil }
        do {
            let outcome = try await store.record(capture, ownCopy: true)
            refresh()
            switch outcome {
            case .inserted(let id), .bumped(let id), .stacked(let id): return id
            }
        } catch {
            logger.error("Clipboard history can't save a copy: \(String(describing: error), privacy: .public)")
            return nil
        }
    }

    /// The optimized image that took a copy's place on the clipboard a moment later becomes the newest version of
    /// the card that copy was filed on (`recordOwnCopy`), as Optimize does, so one copy keeps one entry. History
    /// doesn't record that second write itself, since it carries AutoGeneratedType.
    func stackOptimizedCopy(on card: String, data: Data, fileExtension: String) async {
        guard let store else { return }
        var capture = ClipboardCapture(kind: .image, hash: ClipboardPasteboardReader.digest(data))
        capture.image = data
        capture.imageExtension = fileExtension
        capture.byteSize = data.count
        do {
            try await store.stack(capture, on: card)
            refresh()
        } catch {
            logger.error("Clipboard history can't keep an optimized copy: \(String(describing: error), privacy: .public)")
        }
    }

    /// Makes an image clip smaller, as Optimize does everywhere: the same pixels, or a JPEG re-encoded at the JPEG
    /// quality. The smaller file becomes the card's newest version and the original stays behind it, so history
    /// gains no entry.
    func optimize(_ entry: ClipboardEntry) {
        guard entry.kind == .image, let url = entry.imageURL else { return }
        Task {
            guard let result = try? await ImageOptimizer.shared.optimize(url, to: OptimizePreferences.optimize,
                                                                         effort: OptimizePreferences.effort) else { return }
            defer { result.discard() }
            switch result.outcome {
            case .optimized:
                guard let data = try? Data(contentsOf: result.url) else { return say("Couldn’t optimize this image.") }
                var capture = ClipboardCapture(kind: .image, hash: ClipboardPasteboardReader.digest(data))
                capture.image = data
                capture.imageExtension = result.url.pathExtension
                capture.pixelWidth = entry.pixelWidth
                capture.pixelHeight = entry.pixelHeight
                capture.byteSize = data.count
                capture.sourceBundleID = entry.sourceBundleID
                do {
                    guard try await store?.stack(capture, on: entry.id) != false else {
                        return say("An optimized copy of this image is already in the history.")
                    }
                    refresh()
                    say("Optimized · \(result.sizeSummary)")
                } catch {
                    say("Couldn’t optimize this image.")
                }
            case .failed(let reason):
                say("Couldn’t optimize. \(reason)")
            case .alreadyOptimized, .converted, .timedOut:
                say("Already Optimized")
            }
        }
    }

    /// Says it where it is seen: the Clipboard page shows its own messages only in the inspector, which is
    /// empty when a clip is optimized from its right-click menu, so the Library's status bar says it too.
    private func say(_ message: String) {
        feedback.show(message)
        CaptureLibraryModel.shared.actionFeedback.show(message)
    }

    /// Convert to WebP… and Convert to JPEG…: the Library's sheet, on this clip's image as the card shows it.
    func convert(_ entry: ClipboardEntry, to format: ImageConversion.Format) {
        guard entry.kind == .image, let url = entry.imageURL else { return }
        let name = ClipboardList.fileTitle(of: entry)
        CaptureLibraryModel.shared.pendingConversion = ImageConversion(
            format: format, files: [(url, name)], subtitle: "\(entry.pixelWidth) × \(entry.pixelHeight) image")
    }

    /// The clip as it was first copied: its oldest version, when it was optimized or rewritten since.
    func original(_ entry: ClipboardEntry) -> ClipboardEntry {
        entry.earlierVersions.last.map { self.entry(entry, at: $0) } ?? entry
    }

    /// The card as it was at an earlier version: that version's image and Library link, for Copy and Quick Look.
    func entry(_ entry: ClipboardEntry, at version: ClipboardEntryVersion) -> ClipboardEntry {
        var earlier = entry
        earlier.imageURL = version.imageURL
        earlier.libraryPath = version.libraryPath
        earlier.byteSize = version.byteSize
        earlier.hash = version.hash
        earlier.earlierVersions = []
        return earlier
    }

    /// Save (★) keeps a copy in Library › Saved, never aged out or swept, and out of Delete History. It's the
    /// store's pinned flag, so clips pinned before option A are saved (sd-ogtp.1.1). A clip that's a copy of a Library
    /// capture stars the capture instead, never itself (`ClipboardList.starChange`). One Undo for all of it.
    func moveToSaved(_ entries: [ClipboardEntry], captures: [LinkedCapture] = []) {
        let change = ClipboardList.starChange(entries, captures: captures, saving: true)
        guard libraryTakesStars(change) else { return }
        let targets = Self.libraryTargets(change.captures)
        let captureUndo = CaptureLibraryModel.shared.saveCaptures(targets.items, screenshots: targets.screenshots)
        let ids = change.clips.map(\.id)
        guard !ids.isEmpty, let store else { return registerSavedUndo([captureUndo], saved: true) }
        let date = Date()
        enqueueSavedChange { [weak self] in
            guard let self else { return }
            var clipUndo: (@MainActor (Bool) -> Void)?
            do {
                let changed = try await store.moveToSaved(ids: ids, at: date)
                if !changed.isEmpty {
                    clipUndo = { [weak self] saved in
                        self?.enqueueSavedChange {
                            do {
                                if saved { try await store.moveToSaved(ids: changed, at: date) }
                                else { try await store.removeFromSaved(ids: changed, savedAt: date) }
                            } catch { self?.feedback.show(error.localizedDescription) }
                            self?.refresh()
                        }
                    }
                }
            } catch { self.feedback.show(error.localizedDescription) }
            self.registerSavedUndo([captureUndo, clipUndo], saved: true)
            self.refresh()
        }
    }

    /// Each clip from the date it was saved, which Undo saves it at again; a copy of a capture takes the capture's star
    /// off, and its own too where it has one from before.
    func removeFromSaved(_ entries: [ClipboardEntry], captures: [LinkedCapture] = []) {
        let change = ClipboardList.starChange(entries, captures: captures, saving: false)
        guard libraryTakesStars(change) else { return }
        let targets = Self.libraryTargets(change.captures)
        let captureUndo = CaptureLibraryModel.shared.unsaveCaptures(targets.items, screenshots: targets.screenshots)
        let marks = Dictionary(grouping: change.clips) { $0.pinnedAt! }.mapValues { $0.map(\.id) }
        guard !marks.isEmpty, let store else { return registerSavedUndo([captureUndo], saved: false) }
        enqueueSavedChange { [weak self] in
            guard let self else { return }
            var changed: [Date: [String]] = [:]
            do {
                for (date, ids) in marks { changed[date] = try await store.removeFromSaved(ids: ids, savedAt: date) }
            } catch { self.feedback.show(error.localizedDescription) }
            // It leaves the Saved page.
            if LibrarySavedModel.shared.isShown { self.librarySelectionIDs.subtract(changed.values.joined()) }
            var clipUndo: (@MainActor (Bool) -> Void)?
            if changed.values.contains(where: { !$0.isEmpty }) {
                clipUndo = { [weak self] saved in
                    self?.enqueueSavedChange {
                        do {
                            for (date, ids) in changed {
                                if saved { try await store.moveToSaved(ids: ids, at: date) }
                                else { try await store.removeFromSaved(ids: ids, savedAt: date) }
                            }
                        } catch { self?.feedback.show(error.localizedDescription) }
                        self?.refresh()
                    }
                }
            }
            self.registerSavedUndo([captureUndo, clipUndo], saved: false)
            self.refresh()
        }
    }

    /// The star on a clip's card, row or inspector.
    /// The Library refuses star changes during an export or upload, as its own menu greys them: say so, rather than
    /// change only the clips of a change that reaches captures.
    private func libraryTakesStars(_ change: ClipboardList.StarChange) -> Bool {
        guard !change.captures.isEmpty, CaptureLibraryModel.shared.isBusy else { return true }
        feedback.show("Wait for the Library to finish, then try again.")
        return false
    }

    func toggleSaved(_ entry: ClipboardEntry) {
        switch ClipboardList.starToggle(of: entry) {
        case true?: moveToSaved([entry])
        case false?: removeFromSaved([entry])
        case nil: break
        }
    }

    /// The Library's own form of these captures: a screenshot by its History row, a recording as the Library lists it.
    private static func libraryTargets(_ captures: [LinkedCapture]) -> (items: [CaptureLibraryItem], screenshots: Set<UUID>) {
        let screenshots = Set(captures.compactMap { UUID(uuidString: $0.id) })
        let others = Set(captures.map(\.id)).subtracting(screenshots.map(\.uuidString))
        return (CaptureLibraryModel.shared.items.filter { others.contains($0.id) }, screenshots)
    }

    /// One Undo step for every part a star change reached, registered once the last part is done.
    private func registerSavedUndo(_ parts: [(@MainActor (Bool) -> Void)?], saved: Bool) {
        let parts = parts.compactMap { $0 }
        guard !parts.isEmpty else { return }
        CaptureLibraryModel.shared.registerSavedUndo(saved: saved) { state in parts.forEach { $0(state) } }
    }

    /// Keep rapid Undo/Redo commands in menu order across the store actor hop.
    private func enqueueSavedChange(_ operation: @escaping @MainActor () async -> Void) {
        let previous = savedChange
        savedChange = Task {
            await previous?.value
            await operation()
        }
    }

    func delete(_ entry: ClipboardEntry) {
        delete([entry])
    }

    func delete(_ entries: [ClipboardEntry]) {
        guard !entries.isEmpty, let store else { return }
        Self.clearQuickLookFiles()
        Self.clearEditCopies()
        Task {
            do {
                let ids = entries.map(\.id)
                try await store.delete(ids)
                librarySelectionIDs.subtract(ids)
            } catch { CaptureLibraryModel.shared.errorMessage = error.localizedDescription }
            refresh()
        }
    }

    func deleteHistory() {
        Self.clearQuickLookFiles()
        Self.clearEditCopies()
        Task {
            do {
                guard let store else { throw ClipboardHistoryStore.StoreError(description: "Clipboard history is unavailable.") }
                try await store.deleteHistory()
            } catch {
                FailureAlert.present(message: "Couldn't finish deleting clipboard history", error: error)
            }
            librarySelection = nil
            refresh()
        }
    }

    @discardableResult
    func addSnippet(title: String = "", text: String = "") async -> String? {
        guard let store else { return nil }
        let id = try? await store.addSnippet(title: title, text: text)
        refresh()
        return id
    }

    /// New Snippet, from the bar or the empty page: makes one, selects it and puts the keyboard in its text.
    func newSnippet() async {
        guard let id = await addSnippet() else { return }
        snippetAwaitingFocus = id
        librarySelection = id
    }

    func saveAsSnippet(_ entry: ClipboardEntry) {
        guard let text = entry.text else { return }
        Task {
            let id = await addSnippet(title: ClipboardList.title(of: entry), text: text)
            feedback.show(id == nil ? "Couldn't save the snippet" : "Saved as a snippet")
        }
    }

    func updateSnippet(_ id: String, title: String, text: String, keyword: String) {
        Task {
            try? await store?.updateSnippet(id, title: title, text: text, keyword: keyword)
            refresh()
        }
    }

    // MARK: - Quick Look

    /// What Quick Look shows for an entry. It previews files only: an image or copied files are shown as
    /// they are; text and colors are written out for it, in a folder per entry so titles never collide.
    func quickLookURLs(for entry: ClipboardEntry) -> [URL] {
        // Per version too: a link made for the original must not show again for the newer version stacked on it.
        let folder = Self.quickLookFolder.appendingPathComponent(entry.id, isDirectory: true)
            .appendingPathComponent(String(entry.hash.prefix(16)), isDirectory: true)
        let name = ClipboardList.fileTitle(of: entry)
        switch entry.kind {
        case .image:
            guard let image = entry.imageURL else { return [] }
            return (try? [ClipboardFiles.snapshot(of: image, in: folder, name: entry.snapshotName(for: image))]) ?? []
        case .files:
            return entry.filePaths.map { URL(fileURLWithPath: $0) }.filter { FileManager.default.fileExists(atPath: $0.path) }
        case .text, .snippet:
            try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            switch ClipboardList.textForm(of: entry) {
            case .color(let hex):
                if let png = Self.swatch([hex], labeled: false) {
                    let url = folder.appendingPathComponent("\(hex.dropFirst()).png")
                    return (try? png.write(to: url, options: .atomic)).map { [url] } ?? []
                }
            case .palette(let hexes):
                if let png = Self.swatch(hexes, labeled: true) {
                    let url = folder.appendingPathComponent(hexes.map { $0.dropFirst() }.joined(separator: "-") + ".png")
                    return (try? png.write(to: url, options: .atomic)).map { [url] } ?? []
                }
            case .plain, .link, nil: break
            }
            let url = folder.appendingPathComponent((name.isEmpty ? "Text" : name) + ".txt")
            return (try? Data((entry.text ?? "").utf8).write(to: url, options: .atomic)).map { [url] } ?? []
        }
    }

    /// Opens Quick Look on an entry, or closes it when it already shows that entry, as Space does in Finder.
    func quickLook(_ entry: ClipboardEntry) {
        // Only the entry being looked at keeps files here, so a deleted copy doesn't linger in them.
        if !QuickLookPreviewPresenter.isShown { Self.clearQuickLookFiles() }
        let urls = quickLookURLs(for: entry)
        QuickLookPreviewPresenter.toggleLibrarySelection(urls)
    }

    private static let quickLookFolder = ClipboardFiles.temporaryFolder("Clipboard Quick Look")

    /// The files written for Quick Look hold copies' contents; they go with the copies, deleted by the user or
    /// dropped by the retention sweep.
    static func clearQuickLookFiles() {
        try? FileManager.default.removeItem(at: quickLookFolder)
    }

    /// The colours side by side as 512 px tall stripes, 512 px wide for one and 160 px each for a palette, labelled
    /// with their hex as the preview is, as an sRGB PNG: a profile-less bitmap shifted them on a P3 display.
    private static func swatch(_ hexes: [String], labeled: Bool) -> Data? {
        let stripe = hexes.count == 1 ? 512 : 160, height = 512
        guard let sRGB = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: nil, width: stripe * hexes.count, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: sRGB, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        let font = NSFont.monospacedSystemFont(ofSize: 22, weight: .semibold)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
        for (index, hex) in hexes.enumerated() {
            guard let parts = ClipboardCapturePolicy.components(ofHex: hex) else { continue }
            let rect = CGRect(x: index * stripe, y: 0, width: stripe, height: height)
            context.setFillColor(CGColor(srgbRed: parts.red, green: parts.green, blue: parts.blue, alpha: parts.alpha))
            context.fill(rect)
            guard labeled else { continue }
            let ink = PaletteColorContrast.labelIsDark(hex: hex) ? NSColor.black.withAlphaComponent(0.85) : .white
            let label = hex as NSString
            let size = label.size(withAttributes: [.font: font])
            label.draw(at: CGPoint(x: rect.midX - size.width / 2, y: 28), withAttributes: [.font: font, .foregroundColor: ink])
        }
        NSGraphicsContext.restoreGraphicsState()
        guard let image = context.makeImage() else { return nil }
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, "public.png" as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(destination, image, nil)
        return CGImageDestinationFinalize(destination) ? data as Data : nil
    }

    /// Opens an image entry in the editor. A copy that's a capture opens as that capture. Any other opens as a copy
    /// outside the Library, which becomes a capture only on its first saved edit, dated when it was copied and
    /// credited to its app, and the clip is linked to it then (Fable #5: opening alone added it to the Library, dated
    /// the moment Edit was clicked).
    func openInEditor(_ entry: ClipboardEntry, willOpen: @escaping () -> Void = {}) {
        guard entry.canEditImage else { return }
        guard let capture = entry.libraryPath.map({ URL(fileURLWithPath: $0) }),
              FileManager.default.fileExists(atPath: capture.path) else { return openCopy(entry, willOpen: willOpen) }
        // A copy with no picture of its own is the capture. One made before the capture was edited opens as the
        // picture it shows, not the capture as it is now (bug 15); an optimiser's re-encode is still the same picture.
        let file = entry.referencedImage
        guard let own = file ?? entry.imageURL else { willOpen(); return open(capture) }
        Task {
            let same = await Task.detached(priority: .userInitiated) {
                // Finder reuses a clip for the same path. Compare the untouched file, not the annotated render.
                if let file {
                    guard (try? file.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true else { return true }
                    let original = ScreenshotHistoryStore.originalImageURL(for: capture)
                    return FileManager.default.contentsEqual(atPath: file.path, andPath: original.path)
                }
                guard let image = ClipboardImageMatch.image(at: own) else { return true }
                return ClipboardImageMatch.image(at: capture).map { ClipboardImageMatch.isSamePicture(image, $0) } ?? false
            }.value
            if same { willOpen(); open(capture) } else { openCopy(entry, willOpen: willOpen) }
        }
    }

    private func openCopy(_ entry: ClipboardEntry, willOpen: () -> Void) {
        // Only a copy that was nothing but a link to a capture since deleted has nothing left to open.
        let file = entry.referencedImage
        guard let image = file ?? entry.imageURL else { return feedback.show("This image's capture is no longer in the Library.") }
        if let file {
            guard (try? file.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true,
                  let size = ScreenshotImageLoader.imageSize(at: file), size.width > 0, size.height > 0,
                  size.width * size.height <= CGFloat(ClipboardCapturePolicy.maxImagePixels) else {
                return feedback.show("Can’t open \(file.lastPathComponent). Check that the image is still available.")
            }
        }
        guard let copy = editableCopy(of: entry, from: image) else { return feedback.show("The copy couldn't be opened.") }
        let source = appName(entry.sourceBundleID).map { CaptureSource(bundleIdentifier: entry.sourceBundleID, appName: $0) }
        let entryID = entry.id
        let title = file?.deletingPathExtension().lastPathComponent
        ScreenshotHistoryStore.shared.registerPendingImport(.init(createdAt: entry.firstCopiedAt, source: source, title: title) { [weak self] capture in
            Task {
                try? await self?.store?.linkToLibrary(entryID, path: capture.path)
                self?.refresh()
            }
        }, for: copy)
        if !CaptureLibraryOpenEditors.isEditing(copy) { Self.openingEditCopies.insert(copy) }
        willOpen()
        open(copy)
    }

    private func open(_ image: URL) {
        QuickLookPreviewPresenter.dismiss()
        PreviewPanelPresenter.shared.onAnnotate?(image)
    }

    private static let editCopies = ClipboardEditCopies(folder: ClipboardFiles.temporaryFolder("Clipboard Edits"))
    /// Copies handed to an editor that hasn't registered them yet: opening its window takes a moment.
    private static var openingEditCopies: Set<URL> = []

    private static func editCopyInUse(_ folder: URL) -> Bool {
        CaptureLibraryOpenEditors.contains(folder) || openingEditCopies.contains { $0.path.hasPrefix(folder.path + "/") }
    }

    /// An editor registered `url`: it's no longer on its way.
    static func editorOpened(_ url: URL) {
        openingEditCopies.remove(url)
    }

    /// Deletes the copies no editor has open: after an editor closes or moves to its capture, and with clips.
    static func clearEditCopies() {
        editCopies.clear(inUse: editCopyInUse)
    }

    /// A copy of a clip's image to edit, named as the clip is so the editor's title says what it is. History's own
    /// blob is never edited in place.
    private func editableCopy(of entry: ClipboardEntry, from image: URL) -> URL? {
        if entry.referencedImage != nil {
            return Self.editCopies.copy(of: image, named: image.lastPathComponent, entryID: entry.id, inUse: Self.editCopyInUse)
        }
        let name = ClipboardList.fileTitle(of: entry)
        return Self.editCopies.copy(of: image, named: (name.isEmpty ? "Clipboard image" : name) + "." + image.pathExtension,
                                    entryID: entry.id, inUse: Self.editCopyInUse)
    }
}

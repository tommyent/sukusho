import AppKit
import Observation

nonisolated enum CaptureLibrarySort: String, CaseIterable, Identifiable {
    case newest, oldest, name, modified
    var id: Self { self }
    var title: String {
        switch self {
        case .newest: "Newest First"
        case .oldest: "Oldest First"
        case .name: "Name"
        case .modified: "Recently Modified"
        }
    }
}

/// Captures and uploads show as cards; Comments and Likes as rows.
nonisolated enum CaptureLibraryLayout {
    case grid, list
}

/// A running Library export of an Agent Prompt. Its progress is its own
/// observable, so a tick redraws only the card and status bar that show it.
@Observable
final class AgentPromptExportProgress {
    let id: String
    var progress = 0.0

    init(id: String) { self.id = id }
}

/// Immutable, inexpensive row data. Resolving packages and reading file metadata
/// happens in the scanner, never in a cell's body or a selection update.
nonisolated struct CaptureLibraryItem: Identifiable, Equatable, Sendable {
    let id: String
    let historyIDs: Set<UUID>
    /// The custom name, else the file's: what exports, drags and uploads are
    /// named. Cards and the inspector show `title`.
    let name: String
    /// What the user renamed it to, if they did.
    let customName: String?
    let fileURL: URL
    let session: RecordingSession?
    let createdAt: Date
    let modifiedAt: Date
    let pixelWidth: Int
    let pixelHeight: Int
    let duration: Double?
    let isVideo: Bool
    let hasEdits: Bool
    let hasDraft: Bool
    let cloudURL: String?
    let tags: [String]
    let thumbnailKey: String
    /// The app and window it was taken from, when known.
    var source: CaptureSource? = nil
    /// Apple Intelligence's title, shown while the user hasn't named it.
    var modelTitle: String? = nil
    /// A recording's last saved or draft edit, for its Agent Prompt circle.
    var editedAt: Date? = nil
    /// When it was saved (★) to Library › Saved.
    var savedAt: Date? = nil
    var isSaved: Bool { savedAt != nil }

    var ownedURL: URL { session?.directoryURL ?? fileURL }
    /// Everything the capture keeps on disk: a recording's package, or a
    /// screenshot and the files its edits keep beside it.
    var ownedFileURLs: [URL] {
        session == nil && !isVideo ? [fileURL] + ScreenshotHistoryStore.companionURLs(for: fileURL) : [ownedURL]
    }
    var isTall: Bool { !isVideo && TallCapture.isTall(width: pixelWidth, height: pixelHeight) }
    var dimensions: String {
        pixelWidth > 0 && pixelHeight > 0 ? "\(pixelWidth) × \(pixelHeight)" : "Unknown"
    }
    var kindTitle: String { session != nil ? "Recording Project" : isVideo ? "Video" : "Screenshot" }
    /// The custom name, else the model's title, else the app and window, else when it was taken (sd-8oa, Fable #2).
    var title: String { customName ?? automaticTitle }
    /// What an unnamed capture is called, and what clearing a name brings back.
    var automaticTitle: String {
        CaptureInsightRules.title(customName: nil, modelTitle: modelTitle,
                                  sourceTitle: CaptureInsightRules.sourceTitle(appName: source?.appName, windowTitle: source?.windowTitle),
                                  dateTitle: dateTitle)
    }
    var gridTitle: String {
        CaptureInsightRules.gridTitle(name: customName, model: modelTitle, app: source?.appName,
                                      window: source?.windowTitle, fallback: isVideo ? "Recording" : "Screenshot")
    }

    var dateTitle: String { Self.dateTitle(createdAt) }
    /// Under the title: the date once a name or model title has taken its
    /// place, else the dimensions. A video's pill shows its length.
    var subtitle: String { title == dateTitle ? dimensions : dateTitle }

    /// "Oct 13, 8:13 AM", with the year when it isn't this year's.
    static func dateTitle(_ date: Date) -> String {
        let day = Date.FormatStyle.dateTime.month(.abbreviated).day()
        let thisYear = Calendar.current.isDate(date, equalTo: .now, toGranularity: .year)
        return date.formatted(thisYear ? day : day.year()) + ", " + date.formatted(date: .omitted, time: .shortened)
    }
    var durationText: String { duration.map(LibraryCardMarks.duration) ?? "—" }
}

nonisolated struct CaptureLibraryHistorySnapshot: Sendable {
    let id: UUID
    let name: String
    let customName: String?
    let fileName: String
    let sessionPath: String?
    let createdAt: Date
    let modifiedAt: Date
    let width: Int
    let height: Int
    let duration: Double?
    let isVideo: Bool
    let hasEdits: Bool
    let cloudURL: String?
    let tags: [String]
    let source: CaptureSource?
    let librarySavedAt: Date?

    @MainActor init(_ item: ScreenshotHistoryItem) {
        id = item.id
        name = item.displayName ?? item.fileName
        customName = item.displayName
        fileName = item.fileName
        sessionPath = item.recordingSessionPath
        createdAt = item.createdAt
        modifiedAt = item.updatedAt
        width = item.pixelWidth
        height = item.pixelHeight
        duration = item.duration
        isVideo = item.isVideo
        hasEdits = item.hasEdits
        cloudURL = item.cloudURL
        tags = item.tags
        source = item.source
        librarySavedAt = item.librarySavedAt
    }
}

@MainActor
@Observable
final class CaptureLibraryModel {
    static let shared = CaptureLibraryModel()
    var filter: CaptureLibraryFilter? = .all { didSet { updateVisibleItems() } }
    /// A tag chosen in the sidebar; shows only captures carrying it.
    var tagFilter: String? { didSet { updateVisibleItems() } }
    /// Every tag in the Library, sorted, with how many captures carry it.
    private(set) var tags: [String] = []
    private(set) var tagCounts: [String: Int] = [:]
    var searchText = "" { didSet { scheduleSearch() } }
    var sortOrder: CaptureLibrarySort = .newest { didSet { updateVisibleItems() } }
    var selection: Set<String> = []
    private(set) var items: [CaptureLibraryItem] = []
    private(set) var visibleItems: [CaptureLibraryItem] = []
    private(set) var searchHits: [String: CaptureSearchHit] = [:]
    @ObservationIgnored private var itemsByID: [String: CaptureLibraryItem] = [:]
    private(set) var contentRevision = 0
    private(set) var allCount = 0
    private(set) var screenshotCount = 0
    private(set) var isLoading = false
    /// The first scan has finished; later refreshes show only the status bar's spinner.
    private(set) var hasLoaded = false
    /// Ends a Library operation however it was held (`run`, or a Bug report's export), which lets the Undos and Redos of
    /// Move to Trash waiting on it go on.
    var operationTitle: String? {
        didSet { if operationTitle == nil { runTrashSteps() } }
    }
    /// Undos and Redos of Move to Trash waiting for what they need (CaptureLibraryActions.swift).
    @ObservationIgnored var trashSteps: [(ready: () -> Bool, step: () -> Void)] = []
    /// The right-click menu's Send to Rex message, kept until a send succeeds.
    var rexMessage = ""
    /// The History ID of a single Library capture currently uploading, for status bar progress.
    var uploadingItemID: UUID?
    /// The status bar's done mark for an Agent Prompt export, which no longer opens Finder.
    var savedAgentPrompt: URL?
    /// The status bar's done mark for a gallery whose link was just copied.
    var copiedLink: String?
    /// The status bar's brief done mark for menu and keyboard actions on every page, such as Copy.
    let actionFeedback = ActionFeedback(duration: ActionFeedback.textDuration)
    /// The capture an Agent Prompt export is working on, for its card's ring.
    var agentPromptExport: AgentPromptExportProgress?
    var errorMessage: String?
    /// The capture whose name is being edited in place, and where.
    var renameSession: CaptureRenameSession?
    /// Names saved since the last scan, which `items` doesn't show yet.
    /// Every save starts a scan, and the one that lands replaces these with
    /// the current names, so a failed save can't linger here.
    @ObservationIgnored var savedNames: [String: String] = [:]
    /// A capture waiting on the Share to Cloud options sheet.
    var pendingClipUpload: LibraryClipUpload?
    var pendingCloudUpload: CaptureLibraryItem?
    /// The captures behind an open Convert to WebP… or Convert to JPEG… sheet.
    var pendingConversion: ImageConversion?
    /// Images waiting on the Share to Cloud options sheet, to share as one gallery.
    var pendingGallery: [CaptureLibraryItem] = []
    /// A shared capture waiting on the Delete from Cloud confirmation.
    var pendingCloudDelete: CaptureLibraryItem?
    /// An edited capture waiting on the Revert to Original confirmation.
    var pendingRevert: CaptureLibraryItem?
    @ObservationIgnored private var refreshTask: Task<Void, Never>?
    @ObservationIgnored private var searchTask: Task<Void, Never>?
    @ObservationIgnored private var visibleIndices: [String: Int] = [:]
    @ObservationIgnored weak var savedUndoManager: UndoManager? {
        didSet {
            guard let savedUndoManager else { return }
            for register in pendingSavedUndo { register(savedUndoManager) }
            pendingSavedUndo.removeAll()
        }
    }
    // The popup can save a clip before the Library window first opens.
    @ObservationIgnored private var pendingSavedUndo: [@MainActor (UndoManager) -> Void] = []

    /// `saved`: what the change just did, added to Saved or removed. `action(saved)` sets that state again.
    func registerSavedUndo(saved: Bool = true, _ action: @escaping @MainActor (Bool) -> Void) {
        let register: @MainActor (UndoManager) -> Void = {
            $0.registerSavedChange(LibrarySaveStar.title(isSaved: !saved), nextSaved: !saved, apply: action)
        }
        if let savedUndoManager { register(savedUndoManager) } else { pendingSavedUndo.append(register) }
    }

    @ObservationIgnored var openWindow: (() -> Void)?
    @ObservationIgnored private var pendingOpen = false

    private init() {}

    var selectedItems: [CaptureLibraryItem] {
        let _ = contentRevision
        return selection.compactMap { visibleIndices[$0] }.sorted().map { visibleItems[$0] }
    }
    var isBusy: Bool { operationTitle != nil }
    var isDraggingCards = false
    var cardViewportWidth: CGFloat = 0

    func show(filter: CaptureLibraryFilter? = nil) {
        if let filter {
            // As a click on its sidebar row: off every other page, Clipboard and Snippets too, which stayed in front
            // of the captures they were asked for (Sol, sd-458l).
            CaptureLibrarySidebarSelection.show(.kind(filter))
            tagFilter = nil
            searchText = ""
        }
        guard let openWindow else { pendingOpen = true; return }
        openWindow()
        NSApp.activate(ignoringOtherApps: true)
    }

    func installOpener(_ opener: @escaping () -> Void) {
        openWindow = opener
        if pendingOpen {
            pendingOpen = false
            DispatchQueue.main.async { self.show() }
        }
    }

    func count(for filter: CaptureLibraryFilter) -> Int {
        switch filter {
        case .all: allCount
        case .screenshots: screenshotCount
        case .recordings: allCount - screenshotCount
        }
    }

    /// What the last scan was started with: History, the recording projects and the recording under way.
    private struct ScanInputs: Equatable {
        let history: [ScreenshotHistoryItem]
        let projects: [RecordingProjectSummary]
        let activeSessionPath: String?
    }
    @ObservationIgnored private var scanned: ScanInputs?

    /// For a caller that only wants `items` up to date, such as the ⌃⌘V popup: starts a scan unless one is under
    /// way, or the last one was given History and the projects as they are now. Files changed behind both, such as
    /// in Finder, wait for the Library's own refreshes, as they do while its window is open.
    func refreshIfStale() {
        guard !isLoading else { return }
        let current = ScanInputs(history: ScreenshotHistoryStore.shared.items, projects: RecordingProjectStore.shared.projects,
                                 activeSessionPath: ScreenRecordingManager.shared.activeSessionDirectoryURL?.standardizedFileURL.path)
        if !hasLoaded || scanned != current { refresh() }
    }

    func refresh() {
        let current = ScanInputs(history: ScreenshotHistoryStore.shared.items, projects: RecordingProjectStore.shared.projects,
                                 activeSessionPath: ScreenRecordingManager.shared.activeSessionDirectoryURL?.standardizedFileURL.path)
        // onAppear and didBecomeKey both fire on first open while hasLoaded is still false; skip the duplicate
        // while that initial scan is already in flight with the same inputs. Once loaded, refresh always runs
        // so edits made outside Sukusho (e.g. Finder) are still picked up.
        if !hasLoaded && isLoading && scanned == current { return }
        refreshTask?.cancel()
        let history = ScreenshotHistoryStore.shared.items.map(CaptureLibraryHistorySnapshot.init)
        let directory = ScreenshotHistoryStore.historyDirectory
        let activeSessionPath = current.activeSessionPath
        let historyLoaded = ScreenshotHistoryStore.shared.isFullyLoaded
        scanned = current
        isLoading = true
        // The first scan starts at once: the window is waiting on it with nothing to show.
        let coalesces = hasLoaded
        refreshTask = Task {
            // Coalesce capture completion, project saves and window activation.
            if coalesces { try? await Task.sleep(for: .milliseconds(100)) }
            guard !Task.isCancelled else { return }
            let scan = Task.detached(priority: .userInitiated) {
                CaptureLibraryScanner.scan(history: history, historyDirectory: directory, excludingSessionPath: activeSessionPath)
            }
            let scanned = await withTaskCancellationHandler {
                await scan.value
            } onCancel: { scan.cancel() }
            guard !Task.isCancelled else { return }
            let (result, recordingsListed) = scanned
            AgentPromptIndex.shared.reload(recordings: result.compactMap(\.session))
            items = Self.titled(result)
            savedNames.removeAll()
            // Saved captures count too: they stay in view (`LibraryArchive`).
            allCount = result.count
            screenshotCount = result.lazy.filter { !$0.isVideo }.count
            tagCounts = result.reduce(into: [:]) { counts, item in
                for tag in item.tags { counts[tag, default: 0] += 1 }
            }
            tags = tagCounts.keys.sorted { $0.localizedStandardCompare($1) == .orderedAscending }
            if let tagFilter, tagCounts[tagFilter] == nil { self.tagFilter = nil }
            isLoading = false
            hasLoaded = true
            CaptureLibraryIndex.shared.sync(result, isComplete: historyLoaded && recordingsListed)
            refreshSearchIndex()
        }
    }

    /// New text arrived; a search may now match more captures.
    func textIndexDidChange(item: CaptureLibraryItem? = nil) {
        if let item, let current = itemsByID[item.id] {
            CaptureLibraryIndex.shared.indexForSearch([current], complete: false)
        } else {
            searchHits = [:]
            CaptureLibraryIndex.shared.indexForSearch(items, complete: true)
        }
        if !searchText.isEmpty { updateVisibleItems() }
    }

    private func refreshSearchIndex() {
        itemsByID = Dictionary(items.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        CaptureLibraryIndex.shared.indexForSearch(items, complete: true)
        updateVisibleItems()
    }

    /// A model title arrived, or titles were switched on or off.
    func insightsDidChange() {
        items = Self.titled(items)
        searchHits = [:]
        refreshSearchIndex()
    }

    private static func titled(_ items: [CaptureLibraryItem]) -> [CaptureLibraryItem] {
        let index = CaptureLibraryIndex.shared
        return items.map { item in
            var item = item
            item.modelTitle = index.visibleInsight(for: item)?.title
            return item
        }
    }

    private func scheduleSearch() {
        searchTask?.cancel()
        if searchText.isEmpty {
            updateVisibleItems()
            return
        }
        searchTask = Task {
            try? await Task.sleep(for: .milliseconds(150))
            guard !Task.isCancelled else { return }
            updateVisibleItems()
        }
    }

    private func updateVisibleItems() {
        let query = CaptureLibraryQuery(searchText)
        let filter = filter ?? .all
        searchTask?.cancel()
        let saved = LibrarySavedModel.shared.isShown
        let tag = tagFilter
        let includes: @Sendable (CaptureLibraryItem) -> Bool = { item in
            LibraryArchive.includes(isSaved: item.isSaved, inSavedPage: saved)
                && (filter == .all || (filter == .recordings ? item.isVideo : !item.isVideo))
                && (tag.map(item.tags.contains) ?? true)
        }
        if !query.isEmpty {
            let byID = itemsByID, index = CaptureLibraryIndex.shared.searchIndex
            searchTask = Task {
                let hits = await index.search(query)
                guard !Task.isCancelled else { return }
                let result = await Task.detached(priority: .userInitiated) {
                    var snippets: [String: CaptureSearchHit] = [:]
                    let visible = hits.compactMap { hit -> CaptureLibraryItem? in
                        guard let item = byID[hit.id], includes(item),
                              query.matchesMetadata(source: item.source, tags: item.tags, createdAt: item.createdAt) else { return nil }
                        if hit.snippet.isEmpty {
                            let tag = item.tags.first { query.tags.contains(CaptureLibraryQuery.fold($0)) }
                            let reason = !query.dates.isEmpty ? item.dateTitle : tag ?? item.source?.appName ?? ""
                            snippets[item.id] = CaptureSearchHit(id: item.id, snippet: "\(CaptureSearchHit.start)\(reason)\(CaptureSearchHit.end)")
                        } else {
                            snippets[item.id] = hit
                        }
                        return item
                    }
                    return (visible, snippets)
                }.value
                guard !Task.isCancelled else { return }
                searchHits = result.1
                publish(result.0)
            }
            return
        }
        searchHits = [:]
        let visible = items.filter(includes).sorted { lhs, rhs in
            switch sortOrder {
            case .newest where lhs.createdAt != rhs.createdAt: return lhs.createdAt > rhs.createdAt
            case .oldest where lhs.createdAt != rhs.createdAt: return lhs.createdAt < rhs.createdAt
            case .modified where lhs.modifiedAt != rhs.modifiedAt: return lhs.modifiedAt > rhs.modifiedAt
            // Named captures A to Z, then the rest newest first (sd-8oa).
            case .name where lhs.customName != rhs.customName:
                guard let left = lhs.customName else { return false }
                guard let right = rhs.customName else { return true }
                return left.localizedStandardCompare(right) == .orderedAscending
            case .name where lhs.createdAt != rhs.createdAt: return lhs.createdAt > rhs.createdAt
            default: return lhs.id < rhs.id
            }
        }
        publish(visible)
    }

    private func publish(_ visible: [CaptureLibraryItem]) {
        if visible != visibleItems {
            visibleItems = visible
            visibleIndices = Dictionary(visible.enumerated().map { ($0.element.id, $0.offset) }, uniquingKeysWith: { first, _ in first })
            contentRevision &+= 1
        }
        selection.formIntersection(Set(visibleIndices.keys))
    }
}

nonisolated enum CaptureLibraryScanner {
    /// Trailing redaction fingerprint tag for an in-memory redaction list (`""`, `":r=<16hex>"`, or `":r=unreadable"`).
    static func redactionTag(for redactions: [RecordingRedaction]) -> String {
        do {
            for redaction in redactions { try redaction.validate() }
            let digest = try RecordingRedaction.contentFingerprint(redactions)
            return digest.isEmpty ? "" : ":r=\(digest)"
        } catch {
            return CaptureTextIndexPlan.unreadableRedactionTag
        }
    }

    /// Trailing redaction fingerprint tag for a recording session (`""`, `":r=<16hex>"`, or `":r=unreadable"`).
    static func redactionTag(for session: RecordingSession) -> String {
        do {
            let redactions = try session.editDocumentForRendering()?.redactions ?? []
            return redactionTag(for: redactions)
        } catch {
            return CaptureTextIndexPlan.unreadableRedactionTag
        }
    }

    /// The captures, and whether every recording package could be listed.
    static func scan(history: [CaptureLibraryHistorySnapshot], historyDirectory: URL,
                     excludingSessionPath: String?) -> (items: [CaptureLibraryItem], recordingsListed: Bool) {
        let grouped = Dictionary(grouping: history.filter { $0.sessionPath != nil }) {
            URL(fileURLWithPath: $0.sessionPath!, isDirectory: true).standardizedFileURL.path
        }
        let listed = try? RecordingSessionStore.listSessions()
        var sessions = Dictionary((listed ?? []).map {
            ($0.directoryURL.standardizedFileURL.path, $0)
        }, uniquingKeysWith: { first, _ in first })
        for path in grouped.keys {
            let session = RecordingSession(directoryURL: URL(fileURLWithPath: path, isDirectory: true))
            if RecordingSession.isSessionDirectory(session.directoryURL) { sessions[path] = session }
        }
        var entries: [CaptureLibraryItem] = []
        for (path, session) in sessions {
            guard !Task.isCancelled else { return ([], false) }
            guard path != excludingSessionPath else { continue }
            let manifest = session.loadCaptureManifest()
            let metadata = session.loadProjectMetadata()
            // `displayName` falls back to the folder's name; only a stored one is custom.
            let storedName = metadata?.displayName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let rows = grouped[path] ?? []
            let row = rows.first
            let createdAt = manifest?.createdAt ?? row?.createdAt
                ?? (try? session.directoryURL.resourceValues(forKeys: [.creationDateKey]).creationDate) ?? .distantPast
            let fileURL = session.deliverableURL
            let modificationDate: (URL) -> Date? = { ScreendropStorage.fileMetadata(at: $0)?.modified }
            // What the recording shows: a rename, a tag or opening Studio (all
            // in project.json) changes neither its thumbnail nor its text.
            let edited = [session.editDocumentURL, session.draftDocumentURL].compactMap(modificationDate).max()
            let content = [edited, modificationDate(fileURL)].compactMap { $0 }.max()
            let modified = [content, modificationDate(session.projectMetadataURL)].compactMap { $0 }.max()
                ?? row?.modifiedAt ?? createdAt
            let redactionTag = Self.redactionTag(for: session)
            entries.append(CaptureLibraryItem(
                id: "recording:\(path)", historyIDs: Set(rows.map(\.id)), name: session.displayName,
                customName: storedName.isEmpty ? nil : storedName,
                fileURL: fileURL, session: session, createdAt: createdAt, modifiedAt: modified,
                pixelWidth: manifest?.pixelWidth ?? row?.width ?? 0, pixelHeight: manifest?.pixelHeight ?? row?.height ?? 0,
                duration: manifest?.duration ?? row?.duration,
                isVideo: true, hasEdits: session.hasSavedProject, hasDraft: session.hasUnsavedDraft,
                cloudURL: rows.compactMap(\.cloudURL).first,
                tags: metadata?.tags ?? [],
                thumbnailKey: "\(fileURL.path):\((content ?? modified).timeIntervalSince1970)\(redactionTag)",
                source: metadata?.source, editedAt: edited,
                savedAt: metadata?.librarySavedAt ?? rows.compactMap(\.librarySavedAt).max()
            ))
        }
        var seenIDs: Set<UUID> = []
        for row in history where row.sessionPath == nil {
            guard !Task.isCancelled else { return ([], false) }
            let url = historyDirectory.appendingPathComponent(row.fileName)
            guard !seenIDs.contains(row.id),
                  let modified = ScreendropStorage.fileMetadata(at: url, requireTarget: true)?.modified else { continue }
            seenIDs.insert(row.id)
            entries.append(CaptureLibraryItem(
                id: row.id.uuidString, historyIDs: [row.id], name: row.name, customName: row.customName, fileURL: url, session: nil,
                createdAt: row.createdAt, modifiedAt: max(modified, row.modifiedAt), pixelWidth: row.width,
                pixelHeight: row.height, duration: row.duration, isVideo: row.isVideo,
                hasEdits: row.hasEdits, hasDraft: false, cloudURL: row.cloudURL, tags: row.tags,
                // Edited images need a fresh read even if an older build reindexed their pixels
                // while retaining a title it wrote before the edit.
                thumbnailKey: "\(url.path):\(modified.timeIntervalSince1970)\(row.hasEdits && !row.isVideo ? ":edited-image" : "")",
                source: row.source,
                savedAt: row.librarySavedAt
            ))
        }
        return (entries, listed != nil)
    }

    static func sizeOnDisk(of url: URL) -> Int64 {
        let keys: Set<URLResourceKey> = [.isDirectoryKey, .totalFileAllocatedSizeKey, .fileAllocatedSizeKey]
        guard let values = try? url.resourceValues(forKeys: keys) else { return 0 }
        if values.isDirectory != true { return Int64(values.totalFileAllocatedSize ?? values.fileAllocatedSize ?? 0) }
        guard let enumerator = FileManager.default.enumerator(at: url, includingPropertiesForKeys: Array(keys)) else { return 0 }
        var total: Int64 = 0
        for case let child as URL in enumerator {
            guard !Task.isCancelled else { return total }
            let values = try? child.resourceValues(forKeys: keys)
            total += Int64(values?.totalFileAllocatedSize ?? values?.fileAllocatedSize ?? 0)
        }
        return total
    }
}

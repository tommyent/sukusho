import AppKit
import CoreServices
import Observation
import OSLog
import UniformTypeIdentifiers

/// Runtime state for the launcher side of the clipboard popup: apps, `z ` folders, and what's opened most. Nothing runs at launch or
/// while the popup is closed: the directory watcher, background scans, zoxide reads, and icon loads
/// all stop and invalidate on close or when the setting is turned off.
@MainActor
@Observable
final class ClipboardLauncherModel {
    static let shared = ClipboardLauncherModel()

    enum ZoxideStatus: Equatable {
        case idle, loading, ready, notInstalled, failed
        case needsApproval(Zoxide.Identity)
    }

    private(set) var catalog = LauncherCatalog.empty
    private(set) var folderCatalog = LauncherCatalog.empty
    private(set) var hasLoadedApps = false
    private(set) var zoxideStatus: ZoxideStatus = .idle
    private(set) var favorites = LauncherFavorites()
    private(set) var usage = LauncherUsage()
    let feedback = ActionFeedback(duration: ActionFeedback.textDuration)

    @ObservationIgnored private let session = LauncherSession()
    @ObservationIgnored private var appsDirty = true
    @ObservationIgnored private var scanningApps = false
    @ObservationIgnored private var loadingZoxide = false
    @ObservationIgnored private var favoritesLoaded = false
    @ObservationIgnored private var snippetsCache: (revision: Int, catalog: LauncherCatalog)?
    @ObservationIgnored private var popupVisible = false
    @ObservationIgnored private var activeMode: ClipboardPopupMode = .clipboard
    @ObservationIgnored private var watcher: AppDirectoryWatcher?
    @ObservationIgnored private var scanTask: Task<Void, Never>?
    @ObservationIgnored private var zoxideTask: Task<Void, Never>?
    @ObservationIgnored private let zoxideApproval = AgentAuthorizationStorage.appContainer.map {
        Zoxide.Approval(storage: .protectedFile(in: $0, named: "Zoxide Approval.json"))
    }
    @ObservationIgnored private let iconCache: NSCache<NSString, NSImage> = {
        let cache = NSCache<NSString, NSImage>()
        cache.countLimit = 128
        return cache
    }()
    @ObservationIgnored private var pendingIcons: [String: (token: UInt64, task: Task<NSImage?, Never>)] = [:]
    @ObservationIgnored private var cachedFolderIcon: NSImage?
    @ObservationIgnored private let logger = Logger(subsystem: "com.tommyent.Sukusho", category: "Launcher")

    private init() {}

    static var favoritesURL: URL {
        ScreendropStorage.applicationSupportDirectory.appendingPathComponent("Launcher/favorites.json")
    }

    static var usageURL: URL {
        ScreendropStorage.applicationSupportDirectory.appendingPathComponent("Launcher/usage.json")
    }

    static var appCacheURL: URL? {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first?
            .appendingPathComponent("\(ScreendropStorage.directoryName)/launcher-apps.json")
    }

    var folderIcon: NSImage {
        if let cachedFolderIcon { return cachedFolderIcon }
        let icon = NSWorkspace.shared.icon(for: .folder)
        icon.size = NSSize(width: 28, height: 28)
        cachedFolderIcon = icon
        return icon
    }

    // MARK: - Lifecycle

    func modeDidActivate(_ mode: ClipboardPopupMode) {
        popupVisible = true
        activeMode = mode
        switch mode {
        case .apps:
            let token = session.begin()
            activateApps(token: token)
            refreshZoxide(token: token)
        case .clipboard:
            endAppsSession()
        }
    }

    func popupClosed() {
        popupVisible = false
        activeMode = .clipboard
        endAppsSession()
        iconCache.removeAllObjects()
    }

    /// Stops watching app folders, cancels in-flight work, and releases cached data when the setting is turned off.
    func stopAndClear() -> Bool {
        popupClosed()
        catalog = .empty
        folderCatalog = .empty
        hasLoadedApps = false
        zoxideStatus = .idle
        favoritesLoaded = false
        return clearZoxideApproval()
    }

    func clearZoxideApproval() -> Bool {
        do {
            try zoxideApproval?.save(nil)
            return true
        } catch {
            logger.error("Couldn't clear zoxide approval: \(error.localizedDescription, privacy: .public)")
            return false
        }
    }

    private func endAppsSession() {
        session.invalidate()
        watcher?.stop()
        watcher = nil
        appsDirty = true
        scanTask?.cancel()
        scanTask = nil
        zoxideTask?.cancel()
        zoxideTask = nil
        scanningApps = false
        loadingZoxide = false
        for entry in pendingIcons.values { entry.task.cancel() }
        pendingIcons.removeAll()
    }

    // MARK: - Querying

    func sections(query: String, includeWindowCommands: Bool) -> [LauncherSection] {
        LauncherList.sections(
            query: query,
            apps: catalog,
            folders: folderCatalog,
            favorites: favorites,
            usage: usage,
            commands: ScreendropPreferences.clipboardHistoryEnabled ? LauncherCommand.allCases : [],
            snippets: snippetCatalog,
            includeWindowCommands: includeWindowCommands,
            activeWindowShortcutLabel: { HotkeyManager.shared.activeWindowShortcutLabel(for: $0) }
        )
    }

    /// The snippets by name, each with its keyword as its version; rebuilt when history changes.
    private var snippetCatalog: LauncherCatalog {
        let history = ClipboardHistoryModel.shared
        if let snippetsCache, snippetsCache.revision == history.contentRevision { return snippetsCache.catalog }
        let catalog = LauncherCatalog(history.entries.filter { $0.kind == .snippet }.map {
            LauncherAppEntry(path: $0.id, name: ClipboardList.title(of: $0), version: $0.keyword.flatMap { $0.isEmpty ? nil : $0 })
        })
        snippetsCache = (history.contentRevision, catalog)
        return catalog
    }

    // MARK: - Scanning & FSEvents

    private func loadFavoritesAndUsage() {
        guard !favoritesLoaded else { return }
        favorites = LauncherFavorites.load(Self.favoritesURL)
        usage = LauncherUsage.load(Self.usageURL)
        favoritesLoaded = true
    }

    private func activateApps(token: UInt64) {
        loadFavoritesAndUsage()
        if !hasLoadedApps, let cacheURL = Self.appCacheURL, let cached = LauncherStore.loadApps(cacheURL), !cached.isEmpty {
            catalog = LauncherCatalog(cached)
        }
        startWatcherIfNeeded(token: token)
        if !hasLoadedApps || appsDirty {
            scanApps(token: token)
        }
    }

    private func startWatcherIfNeeded(token: UInt64) {
        guard watcher == nil else { return }
        let paths = LauncherAppScanner.defaultRoots().map(\.path)
        watcher = AppDirectoryWatcher(paths: paths) { [weak self] in
            guard let self, self.session.isCurrent(token), self.popupVisible, self.activeMode == .apps else { return }
            self.appsDirty = true
            self.scanApps(token: token)
        }
    }

    private func scanApps(token: UInt64) {
        guard !scanningApps, session.isCurrent(token) else { return }
        scanningApps = true
        appsDirty = false
        let current = catalog.apps
        let cacheURL = Self.appCacheURL
        let session = self.session
        let logger = self.logger
        scanTask?.cancel()
        scanTask = Task.detached(priority: .userInitiated) {
            let cancelled = { !session.isCurrent(token) || Task.isCancelled }
            guard !cancelled() else { return }
            let scanned = LauncherAppScanner.scan(isCancelled: cancelled)
            guard !cancelled() else { return }
            let fresh = LauncherCatalog(scanned)
            guard !cancelled() else { return }
            let changed = fresh.apps != current
            let encodedCache: Data?
            if changed, cacheURL != nil {
                do { encodedCache = try LauncherStore.encode(fresh.apps) } catch {
                    logger.error("Couldn't encode launcher app cache: \(String(describing: error), privacy: .public)")
                    encodedCache = nil
                }
            } else {
                encodedCache = nil
            }
            await MainActor.run {
                let model = ClipboardLauncherModel.shared
                // Serialized with close/disable/reopen on MainActor: stale sessions never publish or write cache.
                guard model.session.isCurrent(token) else { return }
                model.scanningApps = false
                model.scanTask = nil
                if changed {
                    model.catalog = fresh
                    if let encodedCache, let cacheURL {
                        do { try LauncherStore.writeData(encodedCache, to: cacheURL) } catch {
                            model.logger.error("Couldn't save launcher app cache: \(String(describing: error), privacy: .public)")
                        }
                    }
                }
                model.hasLoadedApps = true
                if model.appsDirty, model.popupVisible, model.activeMode == .apps {
                    model.scanApps(token: token)
                }
            }
        }
    }

    func approveZoxide(_ identity: Zoxide.Identity) {
        guard ScreendropPreferences.clipboardLauncherEnabled, zoxideStatus == .needsApproval(identity),
              let token = session.currentToken else { return }
        do {
            guard let zoxideApproval else { throw CocoaError(.fileWriteNoPermission) }
            try zoxideApproval.save(identity)
        } catch {
            feedback.show("Couldn’t save zoxide approval")
            return
        }
        refreshZoxide(token: token)
    }

    private func refreshZoxide(token: UInt64) {
        guard !loadingZoxide, session.isCurrent(token), ScreendropPreferences.clipboardLauncherEnabled else { return }
        if zoxideStatus != .ready { zoxideStatus = .loading }
        loadingZoxide = true
        let session = self.session
        let approval = zoxideApproval?.load()
        zoxideTask?.cancel()
        zoxideTask = Task.detached(priority: .userInitiated) {
            let result = Zoxide.binary(in: Zoxide.defaultCandidates()).map { binary in
                Zoxide.fetch(binary: binary, approved: approval,
                             isCancelled: { !session.isCurrent(token) || Task.isCancelled })
            }
            await MainActor.run {
                let model = ClipboardLauncherModel.shared
                guard model.session.isCurrent(token) else { return }
                model.loadingZoxide = false
                model.zoxideTask = nil
                switch result {
                case .success(let folders):
                    model.zoxideStatus = .ready
                    let fresh = Zoxide.catalog(folders)
                    if fresh.apps != model.folderCatalog.apps {
                        model.folderCatalog = fresh
                    }
                case .failed:
                    model.zoxideStatus = .failed
                    model.folderCatalog = .empty
                case .needsApproval(let identity):
                    model.zoxideStatus = .needsApproval(identity)
                    model.folderCatalog = .empty
                case .cancelled:
                    break
                case nil:
                    model.zoxideStatus = .notInstalled
                    model.folderCatalog = .empty
                }
            }
        }
    }

    // MARK: - Lazy Icons

    func cachedIcon(for path: String) -> NSImage? {
        iconCache.object(forKey: path as NSString)
    }

    func loadIcon(for path: String) async -> NSImage? {
        if let cached = iconCache.object(forKey: path as NSString) { return cached }
        guard let token = session.currentToken else { return nil }
        if let existing = pendingIcons[path], existing.token == token { return await existing.task.value }
        let session = self.session
        let decodeTask = Task.detached(priority: .userInitiated) { () -> CGImage? in
            guard session.isCurrent(token), !Task.isCancelled else { return nil }
            let resolved = (path as NSString).resolvingSymlinksInPath
            let icon = NSWorkspace.shared.icon(forFile: resolved)
            var rect = NSRect(x: 0, y: 0, width: 64, height: 64)
            return icon.cgImage(forProposedRect: &rect, context: nil, hints: nil)
        }
        let mainTask = Task<NSImage?, Never> {
            let bitmap = await withTaskCancellationHandler {
                await decodeTask.value
            } onCancel: {
                decodeTask.cancel()
            }
            guard session.isCurrent(token), !Task.isCancelled, let bitmap else { return nil }
            let image = NSImage(cgImage: bitmap, size: NSSize(width: 28, height: 28))
            iconCache.setObject(image, forKey: path as NSString)
            return image
        }
        pendingIcons[path] = (token: token, task: mainTask)
        let result = await mainTask.value
        if pendingIcons[path]?.token == token {
            pendingIcons[path] = nil
        }
        return result
    }

    // MARK: - Actions

    @discardableResult
    func toggleFavorite(_ path: String) -> Bool {
        loadFavoritesAndUsage()
        let pinned = favorites.toggle(path)
        do {
            try favorites.save(Self.favoritesURL)
        } catch {
            logger.error("Couldn't save launcher favorites: \(String(describing: error), privacy: .public)")
        }
        return pinned
    }

    /// Counts one opening of a row, for the order of the list.
    func recordUse(of id: String) {
        loadFavoritesAndUsage()
        usage.record(id)
        do {
            try LauncherStore.write(usage, to: Self.usageURL)
        } catch {
            logger.error("Couldn't save launcher usage: \(String(describing: error), privacy: .public)")
        }
    }

    func openApp(at path: String, revealInFinder: Bool) {
        let url = URL(fileURLWithPath: path)
        if revealInFinder {
            NSWorkspace.shared.activateFileViewerSelecting([url])
            return
        }
        if let bundleID = Bundle(url: url)?.bundleIdentifier {
            NSApp.yieldActivation(toApplicationWithBundleIdentifier: bundleID)
        }
        let config = NSWorkspace.OpenConfiguration()
        config.activates = true
        NSWorkspace.shared.openApplication(at: url, configuration: config) { app, error in
            if let error {
                Task { @MainActor in
                    ClipboardLauncherModel.shared.logger.error("Couldn't open \(path, privacy: .public): \(error.localizedDescription, privacy: .public)")
                }
                return
            }
            guard let app, !app.isActive else { return }
            app.activate(from: .current, options: [])
        }
    }

    func openFolder(at path: String) {
        let url = URL(fileURLWithPath: path, isDirectory: true)
        let finderID = "com.apple.finder"
        guard let finderURL = NSWorkspace.shared.urlForApplication(withBundleIdentifier: finderID) else {
            NSWorkspace.shared.open(url)
            return
        }
        NSApp.yieldActivation(toApplicationWithBundleIdentifier: finderID)
        let config = NSWorkspace.OpenConfiguration()
        config.activates = true
        NSWorkspace.shared.open([url], withApplicationAt: finderURL, configuration: config) { _, error in
            if let error {
                Task { @MainActor in
                    ClipboardLauncherModel.shared.logger.error("Couldn't open folder in Finder: \(error.localizedDescription, privacy: .public)")
                }
            }
        }
    }

    func copyPath(_ path: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(path, forType: .string)
        feedback.show("Copied path")
    }
}

/// Coalesced directory-level FSEvents watcher for `/Applications`, `/System/Applications`, and `~/Applications`.
@MainActor
private final class AppDirectoryWatcher {
    private nonisolated(unsafe) var stream: FSEventStreamRef?
    private let onChange: @MainActor () -> Void

    init(paths: [String], onChange: @escaping @MainActor () -> Void) {
        self.onChange = onChange
        var context = FSEventStreamContext(
            version: 0,
            info: Unmanaged.passUnretained(self).toOpaque(),
            retain: nil,
            release: nil,
            copyDescription: nil
        )
        let callback: FSEventStreamCallback = { _, info, _, _, _, _ in
            guard let info else { return }
            let watcher = Unmanaged<AppDirectoryWatcher>.fromOpaque(info).takeUnretainedValue()
            MainActor.assumeIsolated { watcher.onChange() }
        }
        guard let stream = FSEventStreamCreate(
            nil,
            callback,
            &context,
            paths as CFArray,
            FSEventStreamEventId(kFSEventStreamEventIdSinceNow),
            2.0,
            FSEventStreamCreateFlags(kFSEventStreamCreateFlagNone)
        ) else { return }
        FSEventStreamSetDispatchQueue(stream, DispatchQueue.main)
        if FSEventStreamStart(stream) {
            self.stream = stream
        } else {
            FSEventStreamInvalidate(stream)
            FSEventStreamRelease(stream)
        }
    }

    func stop() {
        guard let stream else { return }
        self.stream = nil
        FSEventStreamStop(stream)
        FSEventStreamInvalidate(stream)
        FSEventStreamRelease(stream)
    }

    deinit {
        if let stream {
            FSEventStreamStop(stream)
            FSEventStreamInvalidate(stream)
            FSEventStreamRelease(stream)
        }
    }
}

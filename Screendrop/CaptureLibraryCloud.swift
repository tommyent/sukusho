import AppKit
import ImageIO
import QuickLookThumbnailing
import SwiftUI
import UniformTypeIdentifiers

/// The Library's Cloud page: every upload on the Worker, including those
/// whose local capture has gone to the Trash, with their links and a way to
/// delete them. A Worker without GET /api/uploads gets the uploads History
/// still knows about instead.
@MainActor
@Observable
final class CloudLibraryModel {
    static let shared = CloudLibraryModel()
    /// The Cloud page shows in place of the captures.
    var isShown = false
    /// The Files page: files shared from the Library rather than captures.
    var showsFiles = false {
        didSet { if showsFiles != oldValue { selection = [] } }
    }
    /// The Received page: files clients sent through file requests.
    var showsReceived = false {
        didSet { if showsReceived != oldValue { selection = [] } }
    }
    /// Files waiting for Share Options.
    var pendingFiles: [URL] = []
    /// The files going up from the Files page, one at a time.
    private(set) var fileUploads: FileUploads?
    private var fileUploadTask: Task<Void, Never>?
    var selection: Set<String> = []

    func followPreviewSelection() {
        let following = QuickLookPreviewPresenter.followsLibrary
        if following || previewTask != nil { quickLook(toggling: false, following: following) }
    }
    /// Waiting for the Delete from Cloud confirmation.
    var pendingDelete: [CloudUpload] = []
    private(set) var uploads: [CloudUpload] = [] {
        didSet { uploadsByLink = Dictionary(uploads.map { ($0.url, $0) }, uniquingKeysWith: { first, _ in first }) }
    }
    private var uploadsByLink: [String: CloudUpload] = [:]

    func upload(for link: String?) -> CloudUpload? {
        guard let link else { return nil }
        return uploadsByLink[String(link.prefix { $0 != "#" })]
    }

    /// Listed from History because the Worker can't list uploads.
    private(set) var isHistoryFallback = false
    private(set) var hasLoaded = false
    private(set) var isLoading = false
    @ObservationIgnored private var refreshesAgain = false
    private(set) var loadError: String?
    /// The bucket's stored bytes for the storage bar; nil until known, or
    /// when the Worker predates GET /api/usage.
    private(set) var usage: CloudUsage?
    private(set) var deletingIDs: Set<String> = []
    /// GET /api/version's answer at the last refresh, and the Worker that gave it.
    private var workerVersion: (worker: String, version: String?)?
    /// Uploads whose share settings are being changed.
    private(set) var savingIDs: Set<String> = []
    /// Quick Look's download, while it runs.
    private(set) var previewFetch: PreviewFetch?
    /// Goes up when Quick Look or a download leaves full files on this Mac, so cards
    /// without a Worker thumbnail draw one from them.
    var previewRevision = 0
    private var previewTask: Task<Void, Never>?
    /// Esc stops the download while it runs.
    private var escapeMonitor: Any?

    struct PreviewFetch {
        let id = UUID()
        /// The uploads being fetched, in the order Quick Look will show them.
        let uploadIDs: [String]
        var index = 0
        var fraction = 0.0
        var count: Int { uploadIDs.count }
        var title: String { count == 1 ? "Downloading for Quick Look…" : "Downloading \(index + 1) of \(count) for Quick Look…" }
        var total: Double { (Double(index) + fraction) / Double(count) }
    }

    struct FileUploads {
        let total: Int
        var done = 0
        var current: UUID?
        var title: String { total == 1 ? "Uploading file…" : "Uploading \(min(done + 1, total)) of \(total) files…" }
        var fraction: Double {
            let part = current.flatMap { CloudUploader.shared.uploadProgress[$0] } ?? 0
            return (Double(done) + part) / Double(total)
        }
    }

    private init() {}

    /// The captures' or the files' uploads, as the sidebar counts them.
    func count(files: Bool) -> Int { uploads.count { CloudUploadList.isListed($0, files: files, received: false) } }
    var receivedCount: Int { uploads.count(where: \.isReceived) }

    /// The selection in display order.
    var selectedUploads: [CloudUpload] { visibleUploads.filter { selection.contains($0.id) } }
    var isBusy: Bool { !deletingIDs.isEmpty }

    /// Uploads matching the Library's search, in its sort order.
    var visibleUploads: [CloudUpload] {
        let library = CaptureLibraryModel.shared
        let query = CaptureLibraryQuery(library.searchText)
        let local = localItems
        let shown = uploads.filter { CloudUploadList.isListed($0, files: showsFiles, received: showsReceived) }
        let matching = query.isEmpty ? shown : shown.filter {
            let capture = local[$0.id]
            return query.matches(fields: [$0.name, $0.filename, CloudUploadText.title($0, local: capture)],
                                 source: capture?.source, tags: capture?.tags ?? [], createdAt: $0.createdAt)
        }
        switch library.sortOrder {
        case .oldest: return matching.sorted { $0.createdAt < $1.createdAt }
        case .name:
            // As the Library sorts: named ones A to Z, then the rest newest first.
            return matching.sorted { lhs, rhs in
                switch (CloudUploadText.customTitle(lhs, local: local[lhs.id]), CloudUploadText.customTitle(rhs, local: local[rhs.id])) {
                case let (left?, right?) where left != right: left.localizedStandardCompare(right) == .orderedAscending
                case (_?, nil): true
                case (nil, _?): false
                default: lhs.createdAt > rhs.createdAt
                }
            }
        case .newest, .modified: return matching.sorted { $0.createdAt > $1.createdAt }
        }
    }

    /// The configured Worker shares galleries, as it said at the last refresh.
    var supportsGalleries: Bool {
        guard let workerVersion, workerVersion.worker == CloudUploader.shared.ownerAccess?.workerBase else { return false }
        return CloudGalleryAPI.supportsGalleries(version: workerVersion.version)
    }

    /// Asks the Worker's version when no refresh has for this Worker, so the shake shelf
    /// can offer a gallery without the Library having opened.
    func checkWorkerVersion() {
        guard let owner = CloudUploader.shared.ownerAccess, workerVersion?.worker != owner.workerBase else { return }
        Task { workerVersion = (owner.workerBase, await CloudGalleryAPI.workerVersion(workerBase: owner.workerBase)) }
    }

    /// Delete from Cloud… on a Library card: what happens to the image's gallery, if it has one.
    func galleryNote(forLink link: String?) -> String? {
        // A Worker that said it predates galleries has none; one that hasn't said yet may.
        let possible = workerVersion.map { $0.worker != CloudUploader.shared.ownerAccess?.workerBase || supportsGalleries } ?? true
        return CloudGalleryAPI.deleteNote(uploadID: CloudUploadList.uploadID(of: link), uploads: uploads, galleriesPossible: possible)
    }

    /// Library captures by the upload ID in their cloud link.
    var localItems: [String: CaptureLibraryItem] {
        CaptureLibraryModel.shared.items.reduce(into: [:]) { result, item in
            if let id = CloudUploadList.uploadID(of: item.cloudURL) { result[id] = item }
        }
    }

    func refresh() {
        // The list out now may predate what this refresh was asked for, such as an upload: another follows it.
        guard !isLoading else { refreshesAgain = true; return }
        guard CloudUploader.shared.isConfigured else {
            uploads = []
            hasLoaded = true
            return
        }
        isLoading = true
        Task {
            defer {
                isLoading = false
                hasLoaded = true
                if refreshesAgain {
                    refreshesAgain = false
                    refresh()
                }
            }
            do {
                // First, so a Worker before galleries never gets asked for them.
                if let owner = CloudUploader.shared.ownerAccess {
                    workerVersion = (owner.workerBase, await CloudGalleryAPI.workerVersion(workerBase: owner.workerBase))
                }
                // Held before the list is asked for, so a link an upload adds while it's in flight is never taken for gone.
                let held = await Self.heldLinks()
                let worker = CloudUploader.shared.workerBase
                let listedSince = Date.now
                var listed = try await CloudUploader.shared.listUploads()
                // Only a complete list may say an upload is gone, and with it its key and the cards' links (bug 10).
                let listedIDs = Set(listed.map(\.id))
                CloudShareLinks.prune(keeping: listedIDs, worker: worker, listedSince: listedSince)
                await Self.dropLinks(CloudUploadList.goneLinks(held, listed: listedIDs, workerBase: worker))
                if supportsGalleries, let owner = CloudUploader.shared.ownerAccess {
                    listed += try await CloudGalleryAPI.list(workerBase: owner.workerBase, token: owner.token).map(\.upload)
                }
                uploads = listed
                isHistoryFallback = false
                loadError = nil
                FileRequestsModel.shared.notice(uploads)
                let liveThumbnailIDs = Set(listed.map(\.id)).union(
                    listed.compactMap(\.thumbnailUrl).compactMap(URL.init(string:)).compactMap(CloudThumbnailDiskStore.uploadID(from:))
                )
                CloudThumbnails.pruneDisk(keepingUploadIDs: liveThumbnailIDs)
            } catch CloudUploadError.listUnavailable {
                uploads = Self.historyUploads()
                isHistoryFallback = true
                loadError = nil
            } catch {
                loadError = error.localizedDescription
            }
            selection.formIntersection(uploads.map(\.id))
        }
        refreshUsage()
    }

    /// One list of the bucket (a Class A operation per 1,000 objects), so
    /// only when the Library opens or the page reloads, and after an upload
    /// or a delete. A failure keeps the last reading.
    func refreshUsage() {
        guard CloudUploader.shared.isConfigured else {
            usage = nil
            return
        }
        Task {
            if let usage = try? await CloudUploader.shared.usage() {
                self.usage = usage
            }
        }
    }

    /// The captures' and clips' cloud links.
    private static func heldLinks() async -> Set<String> {
        let clips = (try? await ClipboardMonitor.shared.store?.cloudLinkURLs()) ?? nil
        return Set(ScreenshotHistoryStore.shared.items.compactMap(\.cloudURL)).union(clips ?? [])
    }

    /// Takes links whose upload is gone off the captures' and clips' cards; a clip's that fails goes at a later refresh.
    private static func dropLinks(_ gone: Set<String>) async {
        guard !gone.isEmpty else { return }
        ScreenshotHistoryStore.shared.clearCloudURLs(gone)
        guard let store = ClipboardMonitor.shared.store else { return }
        for link in gone { try? await store.removeCloudLink(link) }
        ClipboardHistoryModel.shared.refresh()
    }

    /// Uploads whose capture is still in History, newest first.
    private static func historyUploads() -> [CloudUpload] {
        var seen: Set<String> = []
        return ScreenshotHistoryStore.shared.items.compactMap { item in
            guard let link = item.cloudURL, let id = CloudUploadList.uploadID(of: link),
                  seen.insert(id).inserted else { return nil }
            return CloudUpload(
                id: id, url: link, title: item.displayName, filename: item.fileName,
                mediaType: item.isVideo ? "video" : "image", size: nil, duration: item.duration,
                createdAt: item.createdAt, views: nil, thumbnailUrl: nil
            )
        }
        .sorted { $0.createdAt > $1.createdAt }
    }

    func open(_ upload: CloudUpload) {
        CloudShareLinks.open(upload.url, uploadID: upload.id, encrypted: upload.encrypted == true)
    }

    func copyLinks(_ uploads: [CloudUpload]) {
        guard !uploads.isEmpty else { return }
        CloudShareLinks.copy(uploads.map(CloudShareLinks.item), feedback: CaptureLibraryModel.shared.actionFeedback)
    }

    /// Whether the Worker says this upload is sealed, so a link without its key needs a warning.
    func isEncrypted(_ id: CloudShareID) -> Bool {
        uploads.contains {
            $0.id == id.uploadID && $0.encrypted == true
                && CloudShareTarget($0.url, worker: id.origin, uploadID: $0.id) != nil
        }
    }

    /// The collection's keys and clicks. Uploads are final, so they have no
    /// editor: a double click (`.edit`) opens the share page, with its
    /// comments, as the Library's link does.
    func perform(_ action: CaptureLibraryAction) {
        // Received files are private: no link to open, copy or share; a double click downloads.
        let received = selectedUploads.filter(\.isReceived)
        let shared = selectedUploads.filter { !$0.isReceived }
        switch action {
        case .preview: quickLook()
        case .edit:
            if let upload = shared.first { open(upload) }
            FileRequestsModel.shared.download(received)
        case .copy, .copyOriginal: copyLinks(shared)
        case .trash: pendingDelete = selectedUploads
        case .share: LibrarySharing.show(CloudShareLinks.links(shared.map { ($0.url, $0.id, $0.encrypted == true) }).compactMap(URL.init(string:)))
        case .rename, .export, .reveal: break
        }
    }

    /// The selection's context menu, also the toolbar's Actions menu.
    func menuItems() -> [LibraryMenuItem] {
        let selected = selectedUploads
        let single = selected.count == 1 ? selected.first : nil
        let local = single.flatMap { localItems[$0.id] }
        if showsReceived {
            return [
                LibraryMenuItem(title: "Quick Look", isEnabled: !selected.isEmpty) { self.quickLook(toggling: false) },
                LibraryMenuItem(title: "Download", isEnabled: !selected.isEmpty) { FileRequestsModel.shared.download(selected) },
                LibraryMenuItem(title: "Delete from Cloud…", isEnabled: !selected.isEmpty && !isBusy, startsGroup: true) {
                    self.pendingDelete = selected
                },
            ]
        }
        if !selected.isEmpty, selected.allSatisfy(\.isGallery) {
            return [
                LibraryMenuItem(title: "Open Link", isEnabled: single != nil) { if let single { self.open(single) } },
                LibraryMenuItem(title: selected.count > 1 ? "Copy Links" : "Copy Link") { self.copyLinks(selected) },
                LibraryMenuItem(title: "Delete from Cloud…", isEnabled: !isBusy, startsGroup: true) { self.pendingDelete = selected },
            ]
        }
        return [
            LibraryMenuItem(title: "Quick Look", isEnabled: !selected.isEmpty) { self.quickLook(toggling: false) },
            LibraryMenuItem(title: "Open Link", isEnabled: single != nil) { if let single { self.open(single) } },
            LibraryMenuItem(title: selected.count > 1 ? "Copy Links" : "Copy Link", isEnabled: !selected.isEmpty) {
                self.copyLinks(selected)
            },
            LibraryMenuItem(title: "Share…", isEnabled: !selected.isEmpty) {
                LibrarySharing.show(CloudShareLinks.links(selected.map { ($0.url, $0.id, $0.encrypted == true) }).compactMap(URL.init(string:)))
            },
            LibraryMenuItem(title: "Show in Library", isEnabled: local != nil) { if let local { self.showInLibrary(local) } },
            LibraryMenuItem(title: "Delete from Cloud…", isEnabled: !selected.isEmpty && !isBusy, startsGroup: true) {
                self.pendingDelete = selected
            },
        ]
    }

    /// Downloads the selected uploads' full files from the Worker's public
    /// routes, then opens Quick Look on them in display order. Asked again
    /// while it downloads or shows, it stops, like Space in Finder.
    /// `following` is a selection change under the open panel: the panel
    /// keeps its keys (Esc still closes it) and isn't reopened if it closed.
    func quickLook(toggling: Bool = true, following: Bool = false) {
        if toggling, previewTask != nil { cancelPreview(); return }
        if toggling, QuickLookPreviewPresenter.isShown { QuickLookPreviewPresenter.dismiss(); return }
        // A gallery has no file of its own; Open Link shows it.
        let targets = selectedUploads.filter { !$0.isGallery }
        cancelPreview()
        guard !targets.isEmpty else {
            if following { QuickLookPreviewPresenter.dismiss() }
            return
        }
        let fetch = PreviewFetch(uploadIDs: targets.map(\.id))
        let fetchID = fetch.id
        previewFetch = fetch
        let window = NSApp.keyWindow
        if !following { escapeMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self, weak window] event in
            guard event.keyCode == 53, event.window === window else { return event }
            self?.cancelPreview()
            return nil
        } }
        let kept = Set(fetch.uploadIDs)
        let owner = CloudUploader.shared.ownerAccess
        previewTask = Task {
            defer { if previewFetch?.id == fetchID { cancelPreview() } }
            var files: [URL] = []
            var failures: [String] = []
            for (index, upload) in targets.enumerated() {
                updatePreview(fetchID, index: index, fraction: 0)
                do {
                    let shareKey: String?
                    if upload.encrypted == true {
                        guard let target = CloudShareTarget(upload.url, worker: owner?.workerBase, uploadID: upload.id) else {
                            throw CloudPreviewError.badLink
                        }
                        shareKey = CloudShareLinks.key(for: target)
                    } else {
                        shareKey = nil
                    }
                    files.append(try await CloudPreviewCache.shared.file(
                        for: upload, keeping: kept, owner: owner, shareKey: shareKey
                    ) { fraction in
                        Task { @MainActor in self.updatePreview(fetchID, index: index, fraction: fraction) }
                    })
                } catch {
                    if Task.isCancelled { return }
                    failures.append("\(CloudUploadText.title(upload, local: self.localItems[upload.id])): \(error.localizedDescription)")
                }
            }
            if Task.isCancelled { return }
            if !files.isEmpty { previewRevision += 1 }
            if following { QuickLookPreviewPresenter.follow(urls: files) } else { QuickLookPreviewPresenter.show(urls: files) }
            if !failures.isEmpty {
                CaptureLibraryModel.shared.errorMessage = "Couldn’t download for Quick Look:\n" + failures.joined(separator: "\n")
            }
        }
    }

    func cancelPreview() {
        previewTask?.cancel()
        previewTask = nil
        previewFetch = nil
        if let escapeMonitor { NSEvent.removeMonitor(escapeMonitor) }
        escapeMonitor = nil
    }

    private func updatePreview(_ id: UUID, index: Int, fraction: Double) {
        guard let fetch = previewFetch, fetch.id == id, index >= fetch.index else { return }
        previewFetch?.index = index
        previewFetch?.fraction = fraction
    }

    /// Shows the Cloud or Files page with one upload selected, as from a comment. As a click on its sidebar row, so it
    /// leaves every other page, Clipboard and Snippets too, which stayed in front of it (bug 11).
    func showUpload(id: String, mediaType: String) {
        CaptureLibraryModel.shared.searchText = ""
        // The feed's own type: the uploads list may not have loaded yet.
        CaptureLibrarySidebarSelection.show(mediaType == "file" ? .files : .cloud)
        // A gallery's image shows inside its gallery.
        selection = [uploads.first { $0.id == id }?.galleryId ?? id]
    }

    /// Shows the Received page with these files selected, as from a notification, leaving every other page as
    /// `showUpload` does.
    func showReceived(selecting ids: [String]) {
        CaptureLibraryModel.shared.searchText = ""
        CaptureLibrarySidebarSelection.show(.received)
        selection = Set(ids)
        refresh()
    }

    // MARK: - Files

    func chooseFiles() {
        let panel = NSOpenPanel()
        panel.title = "Share Files"
        panel.prompt = "Choose"
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = true
        panel.begin { response in
            guard response == .OK else { return }
            self.addFiles(panel.urls)
        }
    }

    /// Files dropped or chosen; Share Options asks how to share them.
    func addFiles(_ urls: [URL]) {
        guard fileUploads == nil else { return }
        let files = Self.regularFiles(urls)
        if files.count < urls.count {
            CaptureLibraryModel.shared.errorMessage = "Folders can’t be shared. Choose the files inside them instead."
        }
        pendingFiles = files
    }

    /// Folders and packages can't go up as files.
    static func regularFiles(_ urls: [URL]) -> [URL] {
        urls.filter { (try? $0.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true }
    }

    /// Uploads the pending files one after another, then copies their links.
    func uploadPendingFiles(options: CloudUploadOptions) {
        let files = pendingFiles
        pendingFiles = []
        uploadFiles(files, options: options) { copied, _ in
            if copied > 0 { CaptureLibraryModel.shared.actionFeedback.show(ActionFeedback.linksCopied(copied)) }
        }
    }

    /// Uploads files one after another as the Files page does, copies their links, and
    /// says how many it copied and whether any failed, which the Library's alert tells.
    func uploadFiles(_ files: [URL], options: CloudUploadOptions, finished: @escaping (Int, Bool) -> Void) {
        uploadSelection(files.map(LibraryUploadSource.file), options: options, finished: finished)
    }

    func uploadSelection(_ sources: [LibraryUploadSource<CaptureLibraryItem>], options: CloudUploadOptions,
                         didUpload: @escaping (URL, String) async throws -> Void = { _, _ in },
                         finished: @escaping (_ copied: Int, _ failed: Bool) -> Void) {
        guard !sources.isEmpty, fileUploads == nil else { return }
        fileUploads = FileUploads(total: sources.count)
        fileUploadTask = Task {
            defer {
                fileUploads = nil
                fileUploadTask = nil
                refresh()
            }
            var links: [String] = []
            var failures: [String] = []
            for source in sources {
                do {
                    try Task.checkCancellation()
                    let result = try await source.upload(options: options, title: sources.count == 1 ? options.trimmedTitleOrNil : nil) {
                        fileUploads?.current = $0
                    }
                    links.append(result.url)
                    try await didUpload(source.url, result.url)
                } catch is CancellationError {
                    break
                } catch {
                    failures.append("\(source.url.lastPathComponent): \(error.localizedDescription)")
                }
                if let id = fileUploads?.current { CloudUploader.shared.clearUploadState(for: id) }
                fileUploads?.current = nil
                fileUploads?.done += 1
            }
            CloudShareLinks.copy(links)
            if !failures.isEmpty {
                CaptureLibraryModel.shared.errorMessage = "Couldn’t share:\n" + failures.joined(separator: "\n")
            }
            finished(links.count, !failures.isEmpty)
        }
    }

    /// Images from Finder behind one link, as the Library shares several captures.
    func shareGallery(_ files: [URL], options: CloudUploadOptions, finished: @escaping (_ link: String?) -> Void) {
        guard !files.isEmpty, fileUploads == nil, let share = CloudGalleryShare.configured() else { return }
        fileUploads = FileUploads(total: files.count)
        fileUploadTask = Task {
            defer {
                fileUploads = nil
                fileUploadTask = nil
                refresh()
            }
            do {
                let shared = try await share.share(
                    files.map { CloudGalleryShare.Image(fileURL: $0, title: nil) },
                    settings: .init(title: options.trimmedTitleOrNil, expiresAt: options.expiry.date(), password: options.password,
                                    socialEnabled: options.socialEnabled, allowAnonymousComments: options.allowAnonymousComments)
                ) { index in self.fileUploads?.done = index }
                CloudShareLinks.copy([shared.gallery.url])
                finished(shared.gallery.url)
            } catch {
                if !(error is CancellationError) {
                    CaptureLibraryModel.shared.errorMessage = "Couldn’t share the gallery:\n" + error.localizedDescription
                }
                finished(nil)
            }
        }
    }

    func cancelFileUploads() {
        fileUploadTask?.cancel()
    }

    /// Selects the upload's capture in All Captures.
    func showInLibrary(_ item: CaptureLibraryItem) {
        isShown = false
        LibrarySavedModel.shared.isShown = item.isSaved
        DropZoneLibraryModel.shared.isShown = false
        LibrarySavedModel.shared.filter = .all
        ClipboardHistoryModel.shared.isShown = false
        let library = CaptureLibraryModel.shared
        library.tagFilter = nil
        library.searchText = ""
        library.filter = .all
        library.selection = [item.id]
    }

    /// Changes an upload's expiry (counted from now; `.never` clears it),
    /// anonymous comments or password (`.some(nil)` removes it) on the
    /// Worker, then shows what it answered.
    func updateSettings(_ upload: CloudUpload, expiry: CloudExpiry? = nil, allowAnonymousComments: Bool? = nil,
                        password: String?? = nil) {
        guard savingIDs.insert(upload.id).inserted else { return }
        let worker = CloudUploader.shared.workerBase
        Task {
            defer { savingIDs.remove(upload.id) }
            guard worker == CloudUploader.shared.workerBase else { return }
            do {
                let updated = try await CloudUploader.shared.updateUpload(
                    id: upload.id, expiresAt: expiry.map { $0.date() }, allowAnonymousComments: allowAnonymousComments,
                    password: password
                )
                guard try CloudUploadList.shouldApplySettingsReply(
                    from: worker, currentWorker: CloudUploader.shared.workerBase, password: password
                ) else { return }
                if var updated, let index = uploads.firstIndex(where: { $0.id == upload.id }) {
                    // Only the list counts comments and likes; keep the counts PATCH leaves out.
                    updated.commentCount = updated.commentCount ?? uploads[index].commentCount
                    updated.likeCount = updated.likeCount ?? uploads[index].likeCount
                    uploads[index] = updated
                } else {
                    refresh()
                }
            } catch {
                CaptureLibraryModel.shared.errorMessage = error.localizedDescription
            }
        }
    }

    /// Deletes the confirmed uploads one at a time with the inspector's
    /// Delete from Cloud call, and like it, clears each link from the
    /// capture's History entries.
    func deletePending() {
        let targets = pendingDelete.filter { !deletingIDs.contains($0.id) }
        pendingDelete = []
        guard !targets.isEmpty else { return }
        QuickLookPreviewPresenter.dismiss()
        deletingIDs.formUnion(targets.map(\.id))
        Task {
            var failures: [String] = []
            for upload in targets {
                do {
                    // A gallery goes with its images, and the Library cards lose those links.
                    let removed = Set([upload.id] + (upload.galleryItemIDs ?? []))
                    if upload.isGallery {
                        guard let owner = CloudUploader.shared.ownerAccess else { throw CloudUploadError.notConfigured }
                        try await CloudGalleryAPI.delete(galleryID: upload.id, workerBase: owner.workerBase, token: owner.token)
                    } else {
                        // A row from History's links (a Worker that can't list) may be on another Worker.
                        try await CloudUploader.shared.deleteFromCloud(link: upload.url)
                    }
                    let history = ScreenshotHistoryStore.shared
                    for item in history.items where CloudUploadList.uploadID(of: item.cloudURL).map(removed.contains) == true {
                        history.setLibraryCloudURL(id: item.id, cloudURL: nil)
                    }
                    uploads.removeAll { removed.contains($0.id) }
                    if let store = ClipboardMonitor.shared.store {
                        try await store.removeCloudLink(upload.url)
                        ClipboardHistoryModel.shared.refresh()
                    }
                    selection.remove(upload.id)
                    for id in removed {
                        CloudPreviewCache.shared.remove(id)
                        CloudThumbnails.remove(uploadID: id)
                    }
                } catch {
                    failures.append("\(CloudUploadText.title(upload, local: self.localItems[upload.id])): \(error.localizedDescription)")
                }
                deletingIDs.remove(upload.id)
            }
            if !failures.isEmpty { CaptureLibraryModel.shared.errorMessage = failures.joined(separator: "\n") }
            refreshUsage()
            refreshCommentsAndLikes()
        }
    }

    /// A cloud delete takes the upload's comments and likes with it.
    func refreshCommentsAndLikes() {
        CommentsLibraryModel.shared.refresh()
        LikesLibraryModel.shared.refresh()
    }
}

struct CloudLibraryPage: View {
    let cloud: CloudLibraryModel
    let cardWidth: CGFloat
    let layout: CaptureLibraryLayout

    var body: some View {
        let uploads = cloud.visibleUploads
        let local = cloud.localItems
        Group {
            if !CloudUploader.shared.isConfigured {
                ContentUnavailableView {
                    Label("Cloud Isn’t Set Up", systemImage: "cloud")
                } description: {
                    Text("Add your Worker in Settings to share captures and manage your uploads here.")
                } actions: {
                    Button("Open Cloud Settings") { SettingsWindowController.show(tab: .cloud) }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.large)
                }
                .workspaceTextPlate()
            } else if !cloud.hasLoaded {
                ProgressView(cloud.showsReceived ? "Loading Received Files…" : "Loading Uploads…").workspaceTextPlate().frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let error = cloud.loadError, cloud.uploads.isEmpty {
                ContentUnavailableView {
                    Label(cloud.showsReceived ? "Couldn’t Load Received Files" : "Couldn’t Load Uploads", systemImage: "exclamationmark.triangle")
                } description: {
                    Text(error)
                } actions: {
                    Button("Try Again") { cloud.refresh() }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.large)
                }
                .workspaceTextPlate()
            } else if uploads.isEmpty {
                let search = CaptureLibraryModel.shared.searchText
                ContentUnavailableView {
                    if !search.isEmpty {
                        Label("No Results for “\(search)”", systemImage: "magnifyingglass")
                    } else if cloud.showsReceived {
                        Label("No Received Files", systemImage: "tray.and.arrow.down")
                    } else if cloud.showsFiles {
                        Label("No Files", systemImage: "doc")
                    } else {
                        Label("No Uploads", systemImage: "cloud")
                    }
                } description: {
                    Text(!search.isEmpty ? "Try a different word or clear the search."
                        : cloud.showsReceived ? "Request files to get a link anyone can use to send you files. What they send appears here, private to you."
                        : cloud.showsFiles ? "Drop files of any kind here to share a link to them."
                        : "Captures you share to the cloud appear here.")
                } actions: {
                    if search.isEmpty, cloud.showsFiles {
                        Button("Add Files…") { cloud.chooseFiles() }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.large)
                            .disabled(cloud.fileUploads != nil)
                    } else if search.isEmpty, cloud.showsReceived {
                        Button("Request Files…") { FileRequestsModel.shared.showsSheet = true }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.large)
                    }
                }
                .workspaceTextPlate()
            } else {
                // The Library's own collection, so uploads select, open and
                // delete as captures do.
                CaptureLibraryCollection(
                    items: uploads, revision: revision(uploads, local: local), layout: layout, cardWidth: cardWidth,
                    selection: Binding { cloud.selection } set: { cloud.selection = $0 },
                    isBusy: cloud.isBusy, accessibilityLabel: cloud.showsReceived ? "Received" : cloud.showsFiles ? "Files" : "Uploads",
                    listRowHeight: { $0.isFile || $0.isReceived ? LibraryListMetrics.fileRowHeight : LibraryListMetrics.captureRowHeight },
                    cell: { [deleting = cloud.deletingIDs] upload, selected, _ in
                        AnyView(CloudUploadCard(upload: upload, local: local[upload.id],
                                                selected: selected, deleting: deleting.contains(upload.id), layout: layout))
                    },
                    menu: { _ in cloud.menuItems() },
                    backgroundMenu: { CaptureLibraryModel.shared.backgroundMenuItems { cloud.refresh() } },
                    onReturn: { cloud.perform(.edit) },
                    onAction: cloud.perform
                )
            }
        }
        .onChange(of: cloud.selection) { _, _ in cloud.followPreviewSelection() }
        // Full height, so the bars below sit at the top even over an empty page.
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .overlay(alignment: .topTrailing) {
            if CloudUploader.shared.isConfigured, cloud.hasLoaded { CloudPageActions(cloud: cloud) }
        }
        .safeAreaInset(edge: .top, spacing: 0) {
            if cloud.isHistoryFallback {
                Label("Showing uploads whose capture is still in the Library. Update the Worker to see every upload.",
                      systemImage: "info.circle")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 8)
                    .background(.bar)
            }
        }
        .safeAreaInset(edge: .top, spacing: 0) {
            if cloud.showsFiles, let uploads = cloud.fileUploads {
                HStack(spacing: 8) {
                    ProgressView(value: uploads.fraction).frame(width: 120)
                    Text(uploads.title)
                    Spacer()
                    Button("Stop") { cloud.cancelFileUploads() }
                }
                .font(.callout)
                .padding(.horizontal, 16)
                .padding(.vertical, 8)
                .background(.bar)
            }
        }
        // Finder's files, dropped anywhere on the Files page.
        .dropDestination(for: URL.self) { urls, _ in
            guard cloud.showsFiles, CloudUploader.shared.isConfigured, cloud.fileUploads == nil else { return false }
            cloud.addFiles(urls)
            return true
        }
        .sheet(isPresented: Binding(get: { !cloud.pendingFiles.isEmpty }, set: { if !$0 { cloud.pendingFiles = [] } })) {
            CloudUploadOptionsPopover(showsTitle: cloud.pendingFiles.count == 1,
                                      encryptionUnavailable: CloudShareSeal.unavailableReason(fileURLs: cloud.pendingFiles)) { options in
                cloud.uploadPendingFiles(options: options)
            }
        }
        .sheet(isPresented: Binding(get: { FileRequestsModel.shared.showsSheet }, set: { FileRequestsModel.shared.showsSheet = $0 })) {
            FileRequestsSheet()
        }
        .onAppear { cloud.refresh() }
        .alert(deleteTitle, isPresented: Binding(
            get: { !cloud.pendingDelete.isEmpty }, set: { if !$0 { cloud.pendingDelete = [] } }
        )) {
            Button("Delete", role: .destructive) { cloud.deletePending() }
            Button("Cancel", role: .cancel) { cloud.pendingDelete = [] }
        } message: {
            Text(deleteMessage(local: local))
        }
    }

    private var deleteTitle: String {
        let count = cloud.pendingDelete.count
        return count > 1 ? "Delete \(count) uploads from cloud?" : "Delete from cloud?"
    }

    private func deleteMessage(local: [String: CaptureLibraryItem]) -> String {
        let targets = cloud.pendingDelete
        // Received files have no share link to break.
        if !targets.isEmpty, targets.allSatisfy(\.isReceived) {
            return targets.count > 1 ? "This permanently removes \(targets.count) received files from your Worker."
                : "This permanently removes the received file from your Worker."
        }
        let anyLocal = targets.contains { local[$0.id] != nil }
        if targets.contains(where: \.isGallery) {
            let images = targets.reduce(0) { $0 + ($1.galleryItemIDs?.count ?? 0) }
            return (targets.count > 1 ? "This permanently removes \(targets.count) uploads, " : "This permanently removes the gallery, ")
                + "with the \(images == 1 ? "image" : "\(images) images") in \(targets.count > 1 ? "their galleries" : "it") and their comments and likes, and breaks their share links. Captures still in your Library stay there."
        }
        if targets.count > 1 {
            return "This permanently removes \(targets.count) cloud copies and breaks their share links."
                + (anyLocal ? " Captures still in your Library stay there." : "")
        }
        return "This permanently removes the cloud copy and breaks its share link."
            + (anyLocal ? " Your local capture stays in the Library." : "")
    }

    /// Changes whenever a card would draw differently, so the collection reloads.
    private func revision(_ uploads: [CloudUpload], local: [String: CaptureLibraryItem]) -> Int {
        var hasher = Hasher()
        hasher.combine(uploads)
        hasher.combine(Set(local.keys))
        hasher.combine(CaptureLibraryModel.shared.contentRevision)
        hasher.combine(cloud.deletingIDs)
        return hasher.finalize()
    }
}

/// A Library card for an upload: the same chrome, the capture's own
/// thumbnail when it's still in the Library, else the Worker's.
/// Files' and Received's actions float over the grid's top corner as glass, as the rest of the
/// Library keeps its toolbar to the search field: Add Files on Files; Manage (the open links) and
/// a new link on Received.
private struct CloudPageActions: View {
    let cloud: CloudLibraryModel
    @State private var requests = FileRequestsModel.shared

    var body: some View {
        GlassEffectContainer(spacing: GlassMetrics.containerSpacing) {
            HStack(spacing: GlassMetrics.gap) {
                if cloud.showsReceived {
                    let open = requests.openRequests.count
                    if open > 0 {
                        GlassCapsuleButton(title: "Manage \(open)", height: 36, matchesFloatingChrome: true) { requests.showsOpenLinks.toggle() }
                            .help("Open links people can use to send you files")
                            .accessibilityLabel("Manage open links, \(open) open")
                            .popover(isPresented: $requests.showsOpenLinks, arrowEdge: .bottom) { FileRequestsOpenLinks() }
                    }
                    GlassCircleButton(title: "Request Files…", systemImage: "link.badge.plus", size: 36, matchesFloatingChrome: true) { requests.showsSheet = true }
                } else if cloud.showsFiles {
                    GlassCircleButton(title: "Add Files…", systemImage: "plus", size: 36, matchesFloatingChrome: true) { cloud.chooseFiles() }
                        .disabled(cloud.fileUploads != nil)
                }
            }
        }
        .padding(16)
    }
}

private struct CloudUploadCard: View {
    let upload: CloudUpload
    let local: CaptureLibraryItem?
    let selected: Bool
    let deleting: Bool
    let layout: CaptureLibraryLayout
    @Environment(\.libraryListRowContext) private var listContext
    @State private var isHovering = false

    var body: some View {
        let cardMarks = LibraryCardMarks(upload: upload, tall: local?.isTall == true, localLength: local?.durationText)
        Group {
            if layout == .list {
                listRow(cardMarks: cardMarks)
                    .modifier(LibraryListRowChrome(
                        selected: selected,
                        hovering: isHovering,
                        dividerLeadingInset: (upload.isFile || upload.isReceived) ? 52 : 78,
                        deleting: deleting
                    ))
            } else {
                LibraryGridCard(marks: cardMarks, cloudAction: {
                        act { _ in
                            if upload.isReceived { FileRequestsModel.shared.download([upload]) }
                            else { CloudLibraryModel.shared.copyLinks([upload]) }
                        }
                    }) {
                        CloudUploadThumbnail(upload: upload, local: local, showsTopOfTall: true)
                            .overlay { CloudFetchOverlay(uploadID: upload.id) }
                    } caption: {
                        LibraryGridCaption(date: local?.createdAt ?? upload.createdAt, sourceIcon: ClipboardHistoryModel.shared.libraryCardIcon(local?.source?.bundleIdentifier),
                                           capture: local) {
                            Text(CloudUploadText.gridTitle(upload, local: local))
                        }
                    }
                    .modifier(LibraryCardSurface(layout: .grid, selected: selected, hovering: isHovering, deleting: deleting))
                    .opacity(deleting ? 0.5 : 1)
                    // Dims as the surface's shadows fade, not in one step (Astra's review, 2026-12-10).
                    .motion(.fade, value: deleting)
            }
        }
        .onHover { isHovering = $0 }
        // Cells are reused for other uploads.
        .onChange(of: upload.id) { _, _ in isHovering = false }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(spokenLabel)
        .accessibilityAddTraits(selected ? [.isSelected] : [])
        .accessibilityAction(named: "Quick Look") { act { $0.quickLook(toggling: false) } }
        .accessibilityAction(named: upload.isReceived ? "Download" : "Open Link") {
            if upload.isReceived { FileRequestsModel.shared.download([upload]) } else { CloudLibraryModel.shared.open(upload) }
        }
        .accessibilityAction(named: "Delete from Cloud") { CloudLibraryModel.shared.pendingDelete = [upload] }
        .accessibilityActions {
            if !upload.isReceived {
                Button("Copy Link") { CloudLibraryModel.shared.copyLinks([upload]) }
            }
            if let local, let state = AgentPromptIndex.shared.state(for: local) {
                Button(state.accessibilityAction) { CaptureLibraryModel.shared.useAgentPrompt(local) }
            }
        }
    }

    private func listRow(cardMarks: LibraryCardMarks) -> some View {
        let density = listContext.density
        let rowMarks = LibraryListRowMarks(
            cardMarks: cardMarks,
            hasDraft: local?.hasDraft == true,
            hasEdits: local?.hasEdits == true,
            density: density
        )
        let isCompactTile = upload.isFile || upload.isReceived
        let isDownloadingReceived = upload.isReceived && FileRequestsModel.shared.downloadingIDs.contains(upload.id)
        let displayDate = local?.createdAt ?? upload.createdAt
        let dateText = density.usesCompactDate
            ? LibraryListMetrics.compactDate(displayDate)
            : CaptureLibraryItem.dateTitle(displayDate)

        return LibraryListRowLayout(leadingWidth: isCompactTile ? 30 : 56) {
            if isCompactTile {
                CloudUploadThumbnail(upload: upload, local: local, showsTopOfTall: true)
                    .frame(width: 30, height: 30)
                    .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                    .overlay { LibraryListFetchRing(uploadID: upload.id, isReceivedDownload: isDownloadingReceived).clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous)) }
                    .accessibilityHidden(true)
            } else {
                LibraryListThumbnailFrame(width: 56, height: 36, cornerPill: rowMarks.cornerPill) {
                    CloudUploadThumbnail(upload: upload, local: local, showsTopOfTall: true)
                        .overlay { LibraryListFetchRing(uploadID: upload.id) }
                }
            }
        } line1: {
            HStack(spacing: 5) {
                Text(isCompactTile ? CloudUploadText.title(upload, local: local) : CloudUploadText.gridTitle(upload, local: local))
                    .font(DS.TypeScale.body)
                    .lineLimit(1)
                    .truncationMode(.tail)
                if let status = rowMarks.line1Status {
                    LibraryListLine1Status(status: status)
                }
                if let local, local.session != nil {
                    AgentPromptCardMark(item: local, size: 15).id(local.id).fixedSize()
                }
            }
        } line2: {
            HStack(spacing: 5) {
                if !isCompactTile, let icon = ClipboardHistoryModel.shared.appIcon(local?.source?.bundleIdentifier) {
                    Image(nsImage: icon).resizable().frame(width: 12, height: 12)
                }
                Text(uploadLine2Text(density: density, isDownloadingReceived: isDownloadingReceived))
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
        } trailing: {
            LibraryListRightRail(
                marks: rowMarks,
                density: density,
                hovering: isHovering,
                dateText: dateText,
                isDownloadingReceived: isDownloadingReceived,
                onCloudAction: {
                    act { _ in
                        if upload.isReceived { FileRequestsModel.shared.download([upload]) }
                        else { CloudLibraryModel.shared.copyLinks([upload]) }
                    }
                }
            )
        }
    }

    private func uploadLine2Text(density: LibraryListRowDensity, isDownloadingReceived: Bool) -> String {
        if let fetch = CloudLibraryModel.shared.previewFetch,
           let position = fetch.uploadIDs.firstIndex(of: upload.id), position >= fetch.index {
            if position > fetch.index { return "Waiting for Quick Look…" }
            if fetch.fraction > 0 { return "Downloading \(Int((fetch.fraction * 100).rounded()))%…" }
            return "Downloading…"
        }
        if isDownloadingReceived { return "Downloading…" }

        var parts: [String] = []
        if upload.isReceived {
            if density.showsLine2Specs, let size = upload.size {
                parts.append(ByteCountFormatter.string(fromByteCount: Int64(size), countStyle: .file))
            }
            parts.append(density.showsExtraMeta ? "Private file request" : "Private")
        } else if upload.isFile {
            if density.showsLine2Specs, let size = upload.size {
                parts.append(ByteCountFormatter.string(fromByteCount: Int64(size), countStyle: .file))
            }
            if density.showsExtraMeta, let views = upload.views {
                parts.append(views == 1 ? "1 view" : "\(views.formatted()) views")
            }
            if parts.isEmpty { parts.append("File") }
        } else {
            if let app = local?.source?.appName, !app.isEmpty {
                parts.append(app)
            } else {
                parts.append(upload.kindTitle)
            }
            if density.showsLine2Specs, let size = upload.size {
                parts.append(ByteCountFormatter.string(fromByteCount: Int64(size), countStyle: .file))
            }
            if density.showsExtraMeta, let views = upload.views {
                parts.append(views == 1 ? "1 view" : "\(views.formatted()) views")
            }
            if density.showsExtraMeta, local == nil, !upload.isGallery {
                parts.append("Cloud only")
            }
        }
        return parts.joined(separator: " · ")
    }

    /// The card reads as one element, so this says what its pills show.
    private var spokenLabel: String {
        let parts: [String?] = [
            CloudUploadText.gridTitle(upload, local: local), upload.kindTitle,
            CaptureLibraryItem.dateTitle(local?.createdAt ?? upload.createdAt),
            upload.isVideo ? upload.duration.map(CloudUploadText.duration) : nil,
            CloudUploadText.comments(upload.commentCount), CloudUploadText.likes(upload.likeCount),
            upload.hasPassword == true ? "password protected" : nil,
            upload.encrypted == true ? "encrypted" : nil,
            CloudUploadText.expiry(upload.expiresAt),
        ]
        return parts.compactMap(\.self).joined(separator: ", ")
    }

    /// Selects just this upload, then acts on the selection.
    private func act(_ action: (CloudLibraryModel) -> Void) {
        let cloud = CloudLibraryModel.shared
        cloud.selection = [upload.id]
        action(cloud)
    }
}

/// Over a thumbnail while Quick Look downloads that upload: a ring with the
/// percentage, or a spinner until the size is known, and "Waiting" for the
/// selection's later uploads. It watches the model itself, so the
/// collection doesn't reload for every step.
private struct CloudFetchOverlay: View {
    let uploadID: String

    var body: some View {
        if let fetch = CloudLibraryModel.shared.previewFetch,
           let position = fetch.uploadIDs.firstIndex(of: uploadID), position >= fetch.index {
            ZStack {
                Color.black.opacity(0.3)
                // The duration pill's dark style, so it reads on light and dark thumbnails alike.
                VStack(spacing: 7) {
                    if position > fetch.index {
                        Text("Waiting")
                    } else if fetch.fraction > 0 {
                        ProgressView(value: fetch.fraction).progressViewStyle(.circular)
                        Text(fetch.fraction, format: .percent.precision(.fractionLength(0)))
                    } else {
                        ProgressView()
                        Text("Downloading")
                    }
                }
                .font(.callout.weight(.semibold).monospacedDigit())
                .foregroundStyle(.white)
                .tint(.white)
                .environment(\.colorScheme, .dark)
                .padding(.horizontal, 16)
                .padding(.vertical, 12)
                .background(.black.opacity(0.65), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(position > fetch.index ? "Waiting to download" : "Downloading for Quick Look")
            .help("Downloading for Quick Look. Press Esc to stop.")
        }
    }
}

/// Sets or changes an upload's password. The field never shows the current
/// one: the Worker keeps only a hash.
private struct CloudPasswordPopover: View {
    let isChange: Bool
    let onSave: (String) -> Void
    @State private var password = ""
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(isChange ? "Change Password" : "Set Password").font(.headline)
            SecureField("Password", text: $password, prompt: Text("New password"))
                .labelsHidden()
                .textFieldStyle(.roundedBorder)
            Text(isChange
                ? "Visitors who unlocked the link need the new password."
                : "Visitors need it to open the link. Share it separately.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("Save") {
                    onSave(password)
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
                .disabled(!CloudUploadList.isValidPassword(password))
            }
        }
        .padding(16)
        .frame(width: 260)
    }
}

/// A small white-on-dark label over a card's thumbnail, like the duration's.
nonisolated enum CloudUploadText {
    /// What an upload's card and inspector call it (sd-8oa): a title set on
    /// the upload, else its Library capture's title, else when it went up,
    /// in the captures' format. Renaming the capture never renames the upload.
    static func title(_ upload: CloudUpload, local: CaptureLibraryItem?) -> String {
        customTitle(upload, local: local) ?? local?.dateTitle
            ?? (upload.isFile ? upload.filename : upload.galleryItemIDs.map(images) ?? CaptureLibraryItem.dateTitle(upload.createdAt))
    }

    static func gridTitle(_ upload: CloudUpload, local: CaptureLibraryItem?) -> String {
        customTitle(upload, local: local) ?? local?.gridTitle
            ?? (upload.filename.isEmpty || upload.isGallery ? upload.kindTitle : upload.filename)
    }

    /// "3 images", a gallery's title when it has none.
    static func images(_ ids: [String]) -> String {
        ids.count == 1 ? "1 image" : "\(ids.count.formatted()) images"
    }

    /// A name someone gave it. Uploads used to send the file's name as the
    /// title, so a title that is just the file name doesn't count.
    static func customTitle(_ upload: CloudUpload, local: CaptureLibraryItem?) -> String? {
        let title = upload.title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let stem = (upload.filename as NSString).deletingPathExtension
        return title.isEmpty || title == upload.filename || title == stem ? local?.customName : title
    }

    /// The date when a custom title has taken its place, the capture's if
    /// it's in the Library; else the size. A video's pill shows its length.
    static func subtitle(_ upload: CloudUpload, local: CaptureLibraryItem?) -> String? {
        // A gallery's count and date; an untitled one has its count as its title.
        if let ids = upload.galleryItemIDs {
            let date = CaptureLibraryItem.dateTitle(upload.createdAt)
            return customTitle(upload, local: local) == nil ? date : images(ids) + " · " + date
        }
        guard customTitle(upload, local: local) == nil else {
            return local?.dateTitle ?? CaptureLibraryItem.dateTitle(upload.createdAt)
        }
        return upload.size.map { ByteCountFormatter.string(fromByteCount: Int64($0), countStyle: .file) }
    }

    /// "Expires in 3 days" or "Expired"; nil for a link that never expires.
    static func expiry(_ date: Date?, now: Date = .now) -> String? {
        guard let date else { return nil }
        return date <= now ? "Expired" : "Expires " + date.formatted(.relative(presentation: .numeric, unitsStyle: .wide))
    }

    /// "1 comment", "3 comments"; nil when there are none or the Worker doesn't count them.
    static func comments(_ count: Int?) -> String? {
        guard let count, count > 0 else { return nil }
        return count == 1 ? "1 comment" : "\(count.formatted()) comments"
    }

    /// "1 like", "5 likes"; nil when there are none or the Worker doesn't count them.
    static func likes(_ count: Int?) -> String? {
        guard let count, count > 0 else { return nil }
        return count == 1 ? "1 like" : "\(count.formatted()) likes"
    }

    /// "in 3 days", "Expired" or "Never".
    static func expiryShort(_ date: Date?, now: Date = .now) -> String {
        guard let date else { return "Never" }
        return date <= now ? "Expired" : date.formatted(.relative(presentation: .numeric, unitsStyle: .wide))
    }

    /// "Expires Oct 11, 2026 at 4:40 PM", or "Expired …" once it has passed.
    static func expiryDate(_ date: Date, now: Date = .now) -> String {
        (date <= now ? "Expired " : "Expires ") + date.formatted(date: .abbreviated, time: .shortened)
    }

    static func duration(_ seconds: Double) -> String { LibraryCardMarks.duration(seconds) }
}

struct CloudUploadThumbnail: View {
    let upload: CloudUpload
    let local: CaptureLibraryItem?
    var showsTopOfTall = false
    @State private var image: CGImage?

    var body: some View {
        if let local {
            CaptureLibraryThumbnail(item: local, showsTopOfTall: showsTopOfTall)
        } else {
            // shortcut: a cloud-only upload has no dimensions before it downloads, so a tall one stays fitted; Worker dimensions if that shows.
            GeometryReader { geometry in
                ZStack {
                    Color(nsColor: .quaternaryLabelColor).opacity(0.25)
                    if let image {
                        Image(decorative: image, scale: 1)
                            .resizable()
                            .aspectRatio(contentMode: .fit)
                            .frame(width: geometry.size.width, height: geometry.size.height)
                    } else if upload.isFile, upload.thumbnailUrl == nil {
                        // The type's Finder icon, from the name alone.
                        Image(nsImage: NSWorkspace.shared.icon(for: UTType(filenameExtension: (upload.filename as NSString).pathExtension) ?? .data))
                            .resizable()
                            .aspectRatio(contentMode: .fit)
                            .frame(maxWidth: min(geometry.size.width, geometry.size.height) * 0.6)
                    } else {
                        Image(systemName: upload.isVideo ? "video" : "photo")
                            .font(.title2)
                            .foregroundStyle(.tertiary)
                    }
                }
            }
            .clipped()
            .task(id: thumbnailKey) {
                image = nil
                let result: CGImage?
                if let link = upload.thumbnailUrl {
                    guard let url = URL(string: link) else { return }
                    // Locked uploads' posters and images need the owner's token.
                    result = await CloudThumbnails.image(at: url, owner: upload.hasPassword == true ? CloudUploader.shared.ownerAccess : nil)
                } else {
                    // No Worker thumbnail (files, received files): only a copy Quick Look or a
                    // download already left here, never a fetch of its own.
                    guard let file = try? CloudPreviewCache.shared.cachedFile(for: upload, touching: false) else { return }
                    result = await CloudThumbnails.image(ofFile: file)
                }
                guard !Task.isCancelled else { return }
                image = result
            }
            .accessibilityHidden(true)
        }
    }

    private var thumbnailKey: String {
        upload.thumbnailUrl ?? "\(upload.id)#\(CloudLibraryModel.shared.previewRevision)"
    }
}

/// Posters and screenshots from the Worker's media routes, downsampled like
/// the Library's own thumbnails.
enum CloudThumbnails {
    // ponytail: screenshots download in full; a Worker thumbnail route if
    // long lists of large screenshots get slow.
    private static let cache: NSCache<NSURL, CGImage> = {
        let cache = NSCache<NSURL, CGImage>()
        cache.countLimit = 96
        cache.totalCostLimit = 32 * 1024 * 1024
        return cache
    }()

    private static let diskTrimLimitBytes = 64 * 1024 * 1024
    nonisolated private static let trimLock = NSLock()
    nonisolated(unsafe) private static var storesSinceTrim = 0

    static func removeAll() {
        cache.removeAllObjects()
    }

    /// Forgets every cached RAM and disk thumbnail for a deleted or replaced upload.
    nonisolated static func remove(uploadID id: String, disk: CloudThumbnailDiskStore = .shared) {
        Task { @MainActor in cache.removeAllObjects() }
        Task.detached(priority: .utility) { disk.remove(uploadID: id) }
    }

    /// Purges on-disk thumbnails for uploads that expired or disappeared from the Worker.
    nonisolated static func pruneDisk(keepingUploadIDs liveIDs: Set<String>, disk: CloudThumbnailDiskStore = .shared) {
        Task.detached(priority: .utility) { disk.prune(keepingUploadIDs: liveIDs) }
    }

    static func image(at url: URL, owner: (workerBase: String, token: String)?) async -> CGImage? {
        let request = CloudUploadList.mediaRequest(url, workerBase: owner?.workerBase, token: owner?.token)
        return await read(request, limit: CloudTransport.thumbnailBytes, pixels: 640, cacheToDisk: true)
    }

    static func avatar(at url: URL) async -> CGImage? {
        // Keep commenter avatars RAM-only so updated profile pictures never go stale on disk.
        await read(URLRequest(url: url), limit: 1 << 20, pixels: 128,
                   destinations: CloudTransport.Destinations { $0.host?.isEmpty == false },
                   cacheToDisk: false)
    }

    private static func read(_ request: URLRequest, limit: Int, pixels: Int,
                             destinations: CloudTransport.Destinations? = nil,
                             cacheToDisk: Bool,
                             disk: CloudThumbnailDiskStore = .shared) async -> CGImage? {
        guard let url = request.url else { return nil }
        if let image = cache.object(forKey: url as NSURL) { return image }
        let load = Task.detached(priority: .utility) { () -> CGImage? in
            if cacheToDisk, let cached = autoreleasepool(invoking: { disk.image(for: url, pixels: pixels) }) {
                return cached
            }
            let downloaded: CGImage? = try? await CloudTransport.download(for: request, limit: limit, destinations: destinations, budget: CloudTransport.thumbnails) { file, response -> CGImage? in
                guard response.statusCode == 200,
                      let source = CGImageSourceCreateWithURL(file as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary) else { return nil }
                return CGImageSourceCreateThumbnailAtIndex(source, 0, [
                    kCGImageSourceShouldCache: false,
                    kCGImageSourceCreateThumbnailFromImageAlways: true,
                    kCGImageSourceCreateThumbnailWithTransform: true,
                    kCGImageSourceThumbnailMaxPixelSize: pixels,
                ] as CFDictionary)
            }
            if cacheToDisk, let downloaded {
                let shouldTrim = trimLock.withLock {
                    storesSinceTrim += 1
                    return storesSinceTrim % 32 == 0
                }
                autoreleasepool {
                    disk.store(downloaded, for: url, pixels: pixels)
                    if shouldTrim { disk.trim(to: diskTrimLimitBytes) }
                }
            }
            return downloaded
        }
        let image = await withTaskCancellationHandler {
            await load.value
        } onCancel: { load.cancel() }
        if let image { cache.setObject(image, forKey: url as NSURL, cost: image.bytesPerRow * image.height) }
        return image
    }

    /// Quick Look's thumbnail of a file on this Mac. It renders out of process, so a received
    /// file isn't decoded inside the app. Nil where Quick Look has only an icon (a DMG).
    static func image(ofFile file: URL) async -> CGImage? {
        if let image = cache.object(forKey: file as NSURL) { return image }
        let request = QLThumbnailGenerator.Request(fileAt: file, size: CGSize(width: 320, height: 320),
                                                   scale: 2, representationTypes: .thumbnail)
        guard let image = try? await QLThumbnailGenerator.shared.generateBestRepresentation(for: request).cgImage else { return nil }
        cache.setObject(image, forKey: file as NSURL, cost: image.bytesPerRow * image.height)
        return image
    }
}

struct CloudUploadInspector: View {
    let cloud: CloudLibraryModel
    /// The upload whose password is being set or changed.
    @State private var passwordTarget: CloudUpload?
    @State private var pendingPasswordRemoval: CloudUpload?

    var body: some View {
        let selected = cloud.selectedUploads
        if selected.count > 1 {
            multiple(selected)
        } else if let upload = selected.first {
            let local = cloud.localItems[upload.id]
            ScrollView {
                VStack(alignment: .leading, spacing: InspectorMetrics.sectionVerticalPadding) {
                    VStack(alignment: .leading, spacing: 14) {
                        Button { if upload.isGallery { cloud.open(upload) } else { cloud.quickLook(toggling: false) } } label: {
                            CloudUploadThumbnail(upload: upload, local: local)
                                .overlay { CloudFetchOverlay(uploadID: upload.id) }
                                .aspectRatio(1.45, contentMode: .fit)
                                .clipShape(.rect(cornerRadius: 11))
                                .overlay {
                                    RoundedRectangle(cornerRadius: 11, style: .continuous)
                                        .strokeBorder(Color.primary.opacity(0.1), lineWidth: 0.5)
                                }
                                .overlay(alignment: .bottomTrailing) {
                                    Image(systemName: upload.isVideo ? "play.fill" : upload.isGallery ? "arrow.up.right" : "arrow.up.left.and.arrow.down.right")
                                        .font(.system(size: 11, weight: .medium))
                                        .foregroundStyle(.white)
                                        .padding(8)
                                        .background(.black.opacity(0.55), in: Circle())
                                        .padding(10)
                                }
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("\(upload.isGallery ? "Open" : "Quick Look") \(CloudUploadText.title(upload, local: local))")
                        .help(upload.isGallery ? "Open the gallery’s page" : "Open a large preview")
                        VStack(alignment: .leading, spacing: 7) {
                            Text(CloudUploadText.title(upload, local: local))
                                .font(.system(size: 16, weight: .semibold))
                                .lineLimit(3)
                                .truncationMode(.middle)
                                .textSelection(.enabled)
                            Text(upload.kindTitle).font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    Divider()
                    VStack(alignment: .leading, spacing: InspectorMetrics.headerSpacing) {
                        sectionTitle("Information")
                        VStack(spacing: InspectorMetrics.rowSpacing) {
                            if !upload.isReceived {
                                let link = CloudShareLinks.shown(upload)
                                detailRow("Link", value: link.link)
                                if link.missingKey {
                                    Label("Key unavailable", systemImage: "key.slash").font(.system(size: 12)).foregroundStyle(.orange)
                                        .frame(maxWidth: .infinity, alignment: .trailing)
                                        .help("Check the Worker in Settings and copy the link on the Mac that shared the upload.")
                                }
                            }
                            detailRow(upload.isReceived ? "Received" : "Uploaded", value: upload.createdAt.formatted(date: .abbreviated, time: .shortened))
                            if upload.isVideo, let duration = upload.duration {
                                detailRow("Duration", value: CloudUploadText.duration(duration))
                            }
                            if let ids = upload.galleryItemIDs { detailRow("Images", value: ids.count.formatted()) }
                            if let size = upload.size {
                                detailRow("Size", value: ByteCountFormatter.string(fromByteCount: Int64(size), countStyle: .file))
                            }
                            // A received file has no share page, so nobody views, comments or likes it.
                            if !upload.isReceived {
                                if let views = upload.views { detailRow("Views", value: views.formatted()) }
                                if let comments = upload.commentCount { detailRow("Comments", value: comments.formatted()) }
                                if let likes = upload.likeCount { detailRow("Likes", value: likes.formatted()) }
                            }
                        }
                    }
                    Divider()
                    if upload.isReceived { received(upload) } else if upload.isGallery { gallerySharing(upload) } else { sharing(upload) }
                    if !upload.isFile, !upload.isGallery {
                        Divider()
                        VStack(alignment: .leading, spacing: InspectorMetrics.headerSpacing) {
                            sectionTitle("On This Mac")
                            if let local {
                                detailRow("Capture", value: local.title)
                                Button("Show in Library") { cloud.showInLibrary(local) }
                                    .controlSize(.small)
                            } else {
                                Text("The capture is no longer in the Library. Only the cloud copy remains.")
                                    .font(.system(size: 12))
                                    .foregroundStyle(.secondary)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                    }
                }
                .padding(.horizontal, InspectorMetrics.horizontalPadding)
            .padding(.vertical, InspectorMetrics.sectionVerticalPadding)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            // A scroll bar that takes width narrows the content until it fits, which hides the bar again: a layout loop (sd-jppy).
            .scrollIndicators(.never)
        } else {
            LibraryInspectorPlaceholder(
                symbol: cloud.showsReceived ? "tray.and.arrow.down" : cloud.showsFiles ? "doc" : "cloud",
                title: cloud.showsReceived ? "Received File" : cloud.showsFiles ? "File Details" : "Upload Details",
                message: cloud.showsReceived ? "Select a file a client sent\nto download it."
                    : cloud.showsFiles ? "Select a file to see its link\nand sharing settings."
                    : "Select an upload to see its link\nand whether it’s still in the Library."
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    /// A client's file: private to the owner, so it downloads rather than shares.
    private func received(_ upload: CloudUpload) -> some View {
        VStack(alignment: .leading, spacing: InspectorMetrics.headerSpacing) {
            sectionTitle("Received File")
            Text("Sent through one of your file requests. Only you can download it, and it isn’t scanned for malware.")
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Button(FileRequestsModel.shared.downloadingIDs.contains(upload.id) ? "Downloading…" : "Download") {
                FileRequestsModel.shared.download([upload])
            }
            .disabled(FileRequestsModel.shared.downloadingIDs.contains(upload.id))
        }
        .font(.system(size: 12))
    }

    /// A gallery's options, set when it was shared; they can't be changed yet.
    private func gallerySharing(_ upload: CloudUpload) -> some View {
        VStack(alignment: .leading, spacing: InspectorMetrics.headerSpacing) {
            sectionTitle("Sharing")
            VStack(spacing: InspectorMetrics.rowSpacing) {
                detailRow("Expires", value: CloudUploadText.expiryShort(upload.expiresAt))
                detailRow("Password", value: upload.hasPassword == true ? "On" : "Off")
                detailRow("Comments & likes", value: upload.socialEnabled == false ? "Off" : upload.allowAnonymousComments == false ? "Signed in only" : "On")
            }
            Text("Each image has its own page, comments and likes.")
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    /// The link's expiry and anonymous comments, changed on the Worker.
    private func sharing(_ upload: CloudUpload) -> some View {
        VStack(alignment: .leading, spacing: InspectorMetrics.headerSpacing) {
            sectionTitle("Sharing")
            if upload.supportsShareSettings {
                HStack(alignment: .firstTextBaseline, spacing: 12) {
                    Text("Expires")
                    Spacer(minLength: 0)
                    Menu(CloudUploadText.expiryShort(upload.expiresAt)) {
                        ForEach(CloudExpiry.allCases) { expiry in
                            Button(expiry == .never ? "Never" : "In \(expiry.title)") {
                                cloud.updateSettings(upload, expiry: expiry)
                            }
                        }
                    }
                    .menuStyle(.button)
                    .buttonStyle(.borderless)
                    .fixedSize()
                    .help(upload.expiresAt.map { CloudUploadText.expiryDate($0) } ?? "The link never expires")
                }
                HStack(spacing: 12) {
                    Text("Anonymous comments")
                    Spacer(minLength: 0)
                    Toggle("Anonymous comments", isOn: Binding(
                        get: { upload.allowAnonymousComments ?? true },
                        set: { cloud.updateSettings(upload, allowAnonymousComments: $0) }
                    ))
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .controlSize(.mini)
                }
                .disabled(upload.socialEnabled == false)
                .help("Visitors can comment without signing in")
                if upload.socialEnabled == false {
                    Text("Comments are off for this upload.").foregroundStyle(.secondary)
                }
                HStack(spacing: 12) {
                    Text("Password")
                    Spacer(minLength: 0)
                    if upload.hasPassword == true {
                        Button("Change…") { passwordTarget = upload }
                        Button("Remove") { pendingPasswordRemoval = upload }
                    } else {
                        Button("Set…") { passwordTarget = upload }
                    }
                }
                .buttonStyle(.borderless)
                .popover(item: $passwordTarget, arrowEdge: .leading) { target in
                    CloudPasswordPopover(isChange: target.hasPassword == true) { password in
                        cloud.updateSettings(target, password: .some(password))
                    }
                }
            } else {
                Text("Update your Worker to set an expiry and allow anonymous comments here.")
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .font(.system(size: 12))
        .disabled(cloud.savingIDs.contains(upload.id))
        .alert("Remove the password?", isPresented: Binding(
            get: { pendingPasswordRemoval != nil }, set: { if !$0 { pendingPasswordRemoval = nil } }
        ), presenting: pendingPasswordRemoval) { target in
            Button("Remove", role: .destructive) {
                cloud.updateSettings(target, password: .some(nil))
                pendingPasswordRemoval = nil
            }
            Button("Cancel", role: .cancel) { pendingPasswordRemoval = nil }
        } message: { _ in
            Text("Anyone with the link will be able to open it.")
        }
    }

    private func multiple(_ uploads: [CloudUpload]) -> some View {
        let local = cloud.localItems
        let sizes = uploads.compactMap(\.size)
        return ScrollView {
            VStack(alignment: .leading, spacing: InspectorMetrics.sectionVerticalPadding) {
                Text("\(uploads.count) uploads selected")
                    .font(.system(size: 16, weight: .semibold))
                Divider()
                VStack(alignment: .leading, spacing: InspectorMetrics.headerSpacing) {
                    sectionTitle("Selection")
                    VStack(spacing: InspectorMetrics.rowSpacing) {
                        if cloud.showsFiles || cloud.showsReceived {
                            detailRow("Files", value: "\(uploads.count)")
                        } else {
                            detailRow("Screenshots", value: "\(uploads.filter { !$0.isVideo && !$0.isGallery }.count)")
                            detailRow("Recordings", value: "\(uploads.filter(\.isVideo).count)")
                            if uploads.contains(where: \.isGallery) { detailRow("Galleries", value: "\(uploads.filter(\.isGallery).count)") }
                            detailRow("Cloud only", value: "\(uploads.filter { local[$0.id] == nil }.count)")
                        }
                        if sizes.count == uploads.count {
                            detailRow("Size", value: ByteCountFormatter.string(fromByteCount: Int64(sizes.reduce(0, +)), countStyle: .file))
                        }
                    }
                }
            }
            .padding(.horizontal, InspectorMetrics.horizontalPadding)
            .padding(.vertical, InspectorMetrics.sectionVerticalPadding)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }


    private func sectionTitle(_ title: String) -> some View {
        Text(title)
            .font(.inspectorSectionHeader)
            .foregroundStyle(InspectorControlPalette.label)
    }

    private func detailRow(_ title: String, value: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Text(title).fixedSize(horizontal: true, vertical: false)
            Spacer(minLength: 0)
            Text(value).foregroundStyle(InspectorControlPalette.label).multilineTextAlignment(.trailing).textSelection(.enabled)
        }
        .font(.system(size: 12))
    }
}

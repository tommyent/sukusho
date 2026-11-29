import AppKit
import SwiftUI

/// The Library's Likes page: every like on this Worker's share pages,
/// newest first, mirroring Comments. Likes are anonymous, so each reads
/// "Someone liked …". Unread is kept on this Mac per Worker, and the
/// sidebar badge counts what arrived since the page was last opened. There's
/// no delete: an owner can't remove a like (SPEC-share-v2.md section 9).
@MainActor
@Observable
final class LikesLibraryModel {
    static let shared = LikesLibraryModel()
    /// The Likes page shows in place of the captures.
    private(set) var isShown = false
    var selection: Set<String> = []
    private(set) var likes: [CloudLike] = []
    private(set) var hasLoaded = false
    private(set) var isLoading = false
    private(set) var loadError: String?
    /// The Worker predates GET /api/likes.
    private(set) var isUnavailable = false
    /// Unread when the page was opened, marked with a dot until it's left.
    private(set) var freshIDs: Set<String> = []
    private var watermark: FeedWatermark?
    private var watermarkWorker: String?
    private var readTask: Task<Void, Never>?
    /// Asked for while a load was running: that load may predate a delete, so load again after it.
    private var reloadPending = false

    private init() {}

    var unreadCount: Int {
        guard let watermark else { return likes.count }
        return likes.filter { watermark.isUnread($0) }.count
    }

    /// Selected likes in display order.
    var selectedLikes: [CloudLike] { visibleLikes.filter { selection.contains($0.id) } }

    /// Likes matching the Library's search, by upload.
    var visibleLikes: [CloudLike] {
        let library = CaptureLibraryModel.shared
        let query = library.searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        let matching = query.isEmpty ? likes : likes.filter { $0.uploadName.localizedStandardContains(query) }
        // The feed arrives newest first; Oldest is the only other order that reads as an inbox.
        return library.sortOrder == .oldest ? matching.reversed() : matching
    }

    func setShown(_ shown: Bool) {
        guard shown != isShown else { return }
        isShown = shown
        readTask?.cancel()
        readTask = nil
        guard shown else { freshIDs = []; return }
        noteFresh()
        // Read only once the page stays open, so arrowing past it in the sidebar leaves the dot.
        readTask = Task {
            try? await Task.sleep(for: .seconds(1))
            guard !Task.isCancelled else { return }
            readTask = nil
            markRead()
        }
    }

    func refresh() {
        guard !isLoading else { reloadPending = true; return }
        guard CloudUploader.shared.isConfigured else {
            likes = []
            hasLoaded = true
            return
        }
        loadWatermark()
        isLoading = true
        Task {
            defer {
                isLoading = false
                hasLoaded = true
                if reloadPending {
                    reloadPending = false
                    refresh()
                }
            }
            do {
                likes = try await CloudUploader.shared.listLikes()
                isUnavailable = false
                loadError = nil
            } catch CloudUploadError.likesUnavailable {
                likes = []
                isUnavailable = true
                loadError = nil
            } catch {
                loadError = error.localizedDescription
            }
            selection.formIntersection(likes.map(\.id))
            if isShown {
                noteFresh()
                if readTask == nil { markRead() }
            }
        }
    }

    /// What's unread keeps its dot while the page stays open.
    private func noteFresh() {
        if let watermark {
            freshIDs.formUnion(likes.filter { watermark.isUnread($0) }.map(\.id))
        } else {
            freshIDs.formUnion(likes.map(\.id))
        }
    }

    /// Everything loaded counts as read.
    private func markRead() {
        watermark = FeedWatermark.reading(likes, after: watermark)
        guard let watermarkWorker, let watermark, let data = try? JSONEncoder().encode(watermark) else { return }
        UserDefaults.standard.set(data, forKey: Self.watermarkKey + watermarkWorker)
    }

    private static let watermarkKey = "cloudLikesRead."

    /// Read state belongs to one Worker; switching Workers starts afresh.
    private func loadWatermark() {
        let worker = CloudUploader.shared.workerBase
        guard worker != watermarkWorker else { return }
        watermarkWorker = worker
        watermark = worker
            .flatMap { UserDefaults.standard.data(forKey: Self.watermarkKey + $0) }
            .flatMap { try? JSONDecoder().decode(FeedWatermark.self, from: $0) }
    }

    func open(_ like: CloudLike) {
        if let url = CloudLikeList.shareLink(for: like) { CloudShareLinks.open(url.absoluteString, encrypted: like.upload.encrypted == true) }
    }

    /// The share links of the liked uploads, each once.
    func copyLinks(_ likes: [CloudLike]) {
        var seen: Set<String> = []
        let links = likes.filter { seen.insert($0.upload.shareUrl).inserted }.map { ($0.upload.shareUrl, $0.upload.encrypted == true) }
        guard !links.isEmpty else { return }
        CloudShareLinks.copy(links)
        CaptureLibraryModel.shared.actionFeedback.show(ActionFeedback.linksCopied(links.count))
    }

    /// The collection's keys and clicks: a double click opens the share
    /// page, ⌘C copies its link.
    func perform(_ action: CaptureLibraryAction) {
        switch action {
        case .edit: if let like = selectedLikes.first { open(like) }
        case .copy, .copyOriginal: copyLinks(selectedLikes)
        case .preview, .rename, .export, .share, .reveal, .trash: break
        }
    }

    /// The selection's context menu, also the toolbar's Actions menu.
    func menuItems() -> [LibraryMenuItem] {
        let selected = selectedLikes
        let single = selected.count == 1 ? selected.first : nil
        return [
            LibraryMenuItem(title: "Open on Share Page", isEnabled: single != nil) { if let single { self.open(single) } },
            LibraryMenuItem(title: selected.count > 1 ? "Copy Links" : "Copy Link", isEnabled: !selected.isEmpty) {
                self.copyLinks(selected)
            },
            LibraryMenuItem(title: "Show Upload in Cloud", isEnabled: single != nil) {
                if let single { CloudLibraryModel.shared.showUpload(id: single.uploadId, mediaType: single.upload.mediaType) }
            },
        ]
    }
}

struct LikesLibraryPage: View {
    let likes: LikesLibraryModel

    var body: some View {
        let visible = likes.visibleLikes
        if !CloudUploader.shared.isConfigured {
            ContentUnavailableView {
                Label("Cloud Isn’t Set Up", systemImage: "cloud")
            } description: {
                Text("Add your Worker in Settings to share captures and see their likes here.")
            } actions: {
                Button("Open Cloud Settings") { SettingsWindowController.show(tab: .cloud) }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)
            }
            .workspaceTextPlate()
        } else if !likes.hasLoaded {
            ProgressView("Loading Likes…").workspaceTextPlate().frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if likes.isUnavailable {
            ContentUnavailableView {
                Label("Update Your Worker", systemImage: "arrow.up.circle")
            } description: {
                Text("This Worker can’t list likes yet. Update it to see your share pages’ likes here.")
            }
            .workspaceTextPlate()
        } else if let error = likes.loadError, likes.likes.isEmpty {
            ContentUnavailableView {
                Label("Couldn’t Load Likes", systemImage: "exclamationmark.triangle")
            } description: {
                Text(error)
            } actions: {
                Button("Try Again") { likes.refresh() }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)
            }
            .workspaceTextPlate()
        } else if visible.isEmpty {
            let search = CaptureLibraryModel.shared.searchText
            ContentUnavailableView {
                if search.isEmpty {
                    Label("No Likes Yet", systemImage: "heart")
                } else {
                    Label("No Results for “\(search)”", systemImage: "magnifyingglass")
                }
            } description: {
                Text(search.isEmpty
                    ? "Likes people give your share pages appear here."
                    : "Check the spelling or try a new search.")
            }
            .workspaceTextPlate()
        } else {
            let uploads = Dictionary(CloudLibraryModel.shared.uploads.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            let local = CloudLibraryModel.shared.localItems
            CaptureLibraryCollection(
                items: visible, revision: revision(visible, uploads: uploads), layout: .list, cardWidth: 220,
                selection: Binding { likes.selection } set: { likes.selection = $0 },
                isBusy: false, accessibilityLabel: "Likes",
                listRowHeight: { _ in LibraryListMetrics.likeRowHeight },
                cell: { [fresh = likes.freshIDs] like, selected, _ in
                    AnyView(LikeRow(like: like, upload: uploads[like.uploadId], local: local[like.uploadId],
                                    selected: selected, fresh: fresh.contains(like.id)))
                },
                menu: { _ in likes.menuItems() },
                backgroundMenu: { CaptureLibraryModel.shared.backgroundMenuItems { likes.refresh() } },
                onReturn: { likes.perform(.edit) },
                    onAction: likes.perform
            )
        }
    }

    /// Changes whenever a row would draw differently, so the collection reloads.
    private func revision(_ visible: [CloudLike], uploads: [String: CloudUpload]) -> Int {
        var hasher = Hasher()
        hasher.combine(visible)
        hasher.combine(likes.freshIDs)
        hasher.combine(Set(uploads.keys))
        hasher.combine(CaptureLibraryModel.shared.contentRevision)
        return hasher.finalize()
    }
}

/// A like as a Glass Sheet inbox row: unread dot, upload thumbnail, "Someone liked <name>",
/// kind sub-line, and relative time (sd-an2y).
private struct LikeRow: View {
    let like: CloudLike
    let upload: CloudUpload?
    let local: CaptureLibraryItem?
    let selected: Bool
    let fresh: Bool
    @Environment(\.libraryListRowContext) private var listContext
    @State private var isHovering = false

    var body: some View {
        let density = listContext.density
        let timeText = density.usesCompactDate
            ? LibraryListMetrics.compactRelative(like.createdAt)
            : like.createdAt.formatted(.relative(presentation: .named))

        HStack(spacing: 10) {
            HStack(spacing: 6) {
                Circle()
                    .fill(.blue)
                    .frame(width: 6, height: 6)
                    .opacity(fresh ? 1 : 0)
                    .accessibilityHidden(true)
                LibraryListThumbnailFrame(width: 42, height: 27, showsVideoGlyph: like.isVideo) {
                    CloudFeedThumbnail(isVideo: like.isVideo, upload: upload, local: local)
                }
            }
            .fixedSize()

            VStack(alignment: .leading, spacing: 2.5) {
                Text("Someone liked \(Text(like.uploadName).fontWeight(.semibold))")
                    .font(.system(size: 13))
                    .lineLimit(1)
                    .truncationMode(.tail)
                if density.showsLine2Specs {
                    Text(like.isVideo ? "Recording · Share page" : "Screenshot · Share page")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            Text(timeText)
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .monospacedDigit()
                .lineLimit(1)
        }
        .padding(.horizontal, 12)
        .modifier(LibraryListRowChrome(selected: selected, hovering: isHovering, dividerLeadingInset: 72))
        .onHover { hovering in
            isHovering = hovering
            if let state = listContext.sheetState {
                if hovering { state.hoveredID = listContext.entryID }
                else if state.hoveredID == listContext.entryID { state.hoveredID = nil }
            }
        }
        // Cells are reused for other likes.
        .onChange(of: like.id) { _, _ in isHovering = false }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel((fresh ? "New. " : "") + "Someone liked \(like.uploadName), "
            + like.createdAt.formatted(.relative(presentation: .named)))
        .accessibilityAddTraits(selected ? [.isSelected] : [])
        .accessibilityAction(named: "Open on Share Page") { LikesLibraryModel.shared.open(like) }
    }
}

struct LikeInspector: View {
    let likes: LikesLibraryModel

    var body: some View {
        let selected = likes.selectedLikes
        if selected.count > 1 {
            VStack(alignment: .leading, spacing: InspectorMetrics.sectionVerticalPadding) {
                Text("\(selected.count) likes selected").font(.system(size: 16, weight: .semibold))
                Spacer()
            }
            .padding(.horizontal, InspectorMetrics.horizontalPadding)
            .padding(.vertical, InspectorMetrics.sectionVerticalPadding)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        } else if let like = selected.first {
            single(like)
        } else {
            LibraryInspectorPlaceholder(
                symbol: "heart", title: "Like details",
                message: "Select a like to see\nthe upload it’s on."
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func single(_ like: CloudLike) -> some View {
        let cloud = CloudLibraryModel.shared
        let upload = cloud.uploads.first { $0.id == like.uploadId }
        return ScrollView {
            VStack(alignment: .leading, spacing: InspectorMetrics.sectionVerticalPadding) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Someone liked this").font(.system(size: 15, weight: .semibold))
                    Text(like.createdAt.formatted(date: .abbreviated, time: .shortened))
                        .font(.caption)
                        .foregroundStyle(InspectorControlPalette.label)
                }
                Divider()
                VStack(alignment: .leading, spacing: InspectorMetrics.headerSpacing) {
                    Text("Upload").font(.inspectorSectionHeader).foregroundStyle(InspectorControlPalette.label)
                    CloudFeedThumbnail(isVideo: like.isVideo, upload: upload, local: cloud.localItems[like.uploadId])
                        .aspectRatio(1.45, contentMode: .fit)
                        .clipShape(.rect(cornerRadius: 11))
                    Text(like.uploadName).font(.system(size: 13, weight: .medium)).lineLimit(2).truncationMode(.middle)
                    let link = CloudShareLinks.shown(like.upload.shareUrl, encrypted: like.upload.encrypted == true)
                    Text(link.link).font(.system(size: 12)).foregroundStyle(InspectorControlPalette.label).textSelection(.enabled)
                    if link.missingKey {
                        Label("Key not on this Mac", systemImage: "key.slash").font(.system(size: 12)).foregroundStyle(.orange)
                            .help("This upload is end-to-end encrypted, and its key is on the Mac that shared it.")
                    }
                    if let expiresAt = like.upload.expiresAt {
                        Text(CloudUploadText.expiryDate(expiresAt)).font(.system(size: 12)).foregroundStyle(InspectorControlPalette.label)
                    }
                }
            }
            .padding(.horizontal, InspectorMetrics.horizontalPadding)
            .padding(.vertical, InspectorMetrics.sectionVerticalPadding)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        // A scroll bar that takes width narrows the content until it fits, which hides the bar again: a layout loop (sd-jppy).
        .scrollIndicators(.never)
    }

}

import AppKit
import QuartzCore
import SwiftUI

/// The Library's scene keeps its window, and the view tree inside it, after
/// the window closes. Swapping the content out on close frees the grid's
/// cells, Core Animation layers and decoded thumbnails until it opens again.
struct CaptureLibraryWindow: View {
    @State private var isOpen = true
    @State private var handledInitialWindowPlacement = false
    @State private var columnVisibility = NavigationSplitViewVisibility.automatic
    @State private var inspectorVisible = InspectorVisibilityStore.initial(forKey: CaptureLibraryView.inspectorKey)
    @State private var inspectorFold = InspectorFoldBox()
    @State private var hostWindow = WeakWindow()
    /// Waiting to drop the thumbnails off screen, since the Library stopped being the window in use.
    @State private var inactiveTrim: Task<Void, Never>?

    /// The cards on screen keep their own thumbnails; the rest come back from the disk cache on the next scroll.
    /// Five seconds, so a click in another window and back costs nothing.
    private func trimThumbnailsWhenInactive() {
        inactiveTrim?.cancel()
        inactiveTrim = Task {
            do { try await Task.sleep(for: .seconds(5)) } catch { return }
            await CaptureLibraryThumbnails.shared.removeAll()
        }
    }

    var body: some View {
        Group {
            if isOpen {
                CaptureLibraryView(
                    handledInitialWindowPlacement: $handledInitialWindowPlacement,
                    columnVisibility: $columnVisibility,
                    inspectorVisible: $inspectorVisible,
                    inspectorFold: inspectorFold
                )
            } else {
                Color.clear
            }
        }
        .onAppear { isOpen = true }
        .onWindowChange { hostWindow.window = $0 }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) { notification in
            guard let key = notification.object as? NSWindow, key === hostWindow.window, !isOpen else { return }
            isOpen = true
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didResignMainNotification)) { notification in
            guard let resigning = notification.object as? NSWindow, resigning === hostWindow.window else { return }
            trimThumbnailsWhenInactive()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didResignActiveNotification)) { _ in
            if isOpen { trimThumbnailsWhenInactive() }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeMainNotification)) { notification in
            guard let main = notification.object as? NSWindow, main === hostWindow.window else { return }
            inactiveTrim?.cancel()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            if hostWindow.window?.isMainWindow == true { inactiveTrim?.cancel() }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.willCloseNotification)) { notification in
            guard let closing = notification.object as? NSWindow, closing === hostWindow.window else { return }
            inactiveTrim?.cancel()
            isOpen = false
            CloudThumbnails.removeAll()
            Task { await CaptureLibraryThumbnails.shared.removeAll() }
        }
    }
}

struct CaptureLibraryView: View {
    static let inspectorKey = "captureLibrary.inspectorVisible"
    @Binding var handledInitialWindowPlacement: Bool
    @Binding var columnVisibility: NavigationSplitViewVisibility
    @Binding var inspectorVisible: Bool
    let inspectorFold: InspectorFoldBox
    @State private var model = CaptureLibraryModel.shared
    @State private var cloud = CloudLibraryModel.shared
    @State private var comments = CommentsLibraryModel.shared
    @State private var likes = LikesLibraryModel.shared
    @State private var clipboard = ClipboardHistoryModel.shared
    @State private var saved = LibrarySavedModel.shared
    @State private var dropZone = DropZoneLibraryModel.shared
    @State private var dropPipelines = DropPipelineStore.shared
    @AppStorage(ScreendropPreferences.clipboardHistoryEnabledKey) private var clipboardEnabled = false
    @State private var history = ScreenshotHistoryStore.shared
    @State private var projects = RecordingProjectStore.shared
    @State private var hostWindow = WeakWindow()
    @State private var libraryWindowID: ObjectIdentifier?
    @State private var searchFocusRequest = 0
    @State private var glassMetrics = GlassWindowButtonMetrics.fallback

    private var inspectorChoice: Binding<Bool> {
        InspectorVisibilityStore.binding($inspectorVisible, key: Self.inspectorKey)
    }
    @AppStorage("captureLibrary.tagsExpanded") private var tagsExpanded = true
    @AppStorage("captureLibrary.sort") private var savedSort: CaptureLibrarySort = .newest

    @State private var pageLayouts = LibraryPageLayoutStore.shared
    private var currentPageKey: String { currentPage?.layoutStorageKey ?? "kind.all" }
    private var showsList: Bool { pageLayouts.showsList(for: currentPageKey) }
    private var showsListBinding: Binding<Bool> {
        let key = currentPageKey
        return Binding(
            get: { pageLayouts.showsList(for: key) },
            set: { pageLayouts.setShowsList($0, for: key) }
        )
    }
    private var layout: CaptureLibraryLayout { showsList ? .list : .grid }

    private var activeFilter: CaptureLibraryFilter { model.filter ?? .all }
    private var captureWordingFilter: CaptureLibraryFilter { model.tagFilter == nil ? activeFilter : .all }
    private var title: String {
        dropZone.isShown ? "Pipelines" : saved.isShown ? "Saved" : clipboard.isShown ? (clipboard.showsSnippets ? "Snippets" : "Clipboard") : comments.isShown ? "Comments" : likes.isShown ? "Likes" : cloud.isShown ? (!CloudUploader.shared.isConfigured ? "Cloud" : cloud.showsReceived ? "Received" : cloud.showsFiles ? "Files" : "Uploads") : model.tagFilter ?? activeFilter.title
    }
    @FloatingGlassChrome private var floatingChrome
    @Environment(\.colorScheme) private var colorScheme

    /// The sidebar picks a kind of capture, the cloud uploads or a tag.
    private var currentPage: CaptureLibrarySidebarSelection? { .current }

    private var sidebarSelection: Binding<CaptureLibrarySidebarSelection?> {
        Binding { currentPage } set: { CaptureLibrarySidebarSelection.show($0) }
    }

    var body: some View {
        splitLayout
        .environment(\.forcesGlassTheme, dropZone.isShown)
        .modifier(LibraryToolbarSeparator())
        .glassWindowChrome(
            hasSidebar: true,
            sidebarVisible: columnVisibility != .detailOnly,
            inspectorVisible: inspectorVisible,
            metrics: $glassMetrics
        )
        .background { refreshShortcut }
        .commandPaletteContext { .library(paletteHooks) }
        // 840 pt holds the sidebar, the grid and the inspector; below 900 the inspector folds
        // away on its own, and without it the window goes down to 620 (Fable #7). 840 x 480,
        // plus the 52 pt title bar, lets a half or quarter of a 1710 x 1073 pt screen (855 x 536)
        // fit exactly; a window manager handed anything smaller is clamped (sd-kutk).
        .frame(minWidth: inspectorVisible ? 840 : 620, minHeight: 480)
        .inspectorAutoFold(
            isPresented: $inspectorVisible,
            below: 900,
            host: hostWindow,
            windowID: handledInitialWindowPlacement ? libraryWindowID : nil,
            fold: inspectorFold
        )
        .onAppear {
            AppActivationPolicy.enter()
            model.sortOrder = savedSort
            // A Library window opened again after it was closed: the window became key before this view was in it.
            history.adoptRowlessScreenshots()
            model.refresh()
            cloud.refresh()
            comments.refresh()
            likes.refresh()
            clipboard.refresh()
        }
        .onDisappear { AppActivationPolicy.leave() }
        .onWindowChange { window in
            hostWindow.window = window
            libraryWindowID = window.map(ObjectIdentifier.init)
            model.savedUndoManager = window?.undoManager
            PreviewWindowCaptureExclusion.shared.register(window: window)
            // Every theme: SwiftUI can open at the Library's previous minimum size despite the scene's default. Sized
            // once as the window arrives (after SwiftUI's own sizing this turn), not on a later key event, which could
            // come only after the user clicked away and back, and jump the window then.
            if let window {
                DispatchQueue.main.async { [weak window, hostWindow] in
                    guard let window, hostWindow.window === window else { return }
                    if !handledInitialWindowPlacement {
                        handledInitialWindowPlacement = true
                        if let screen = (window.screen ?? NSScreen.main)?.visibleFrame,
                           let primaryHeight = NSScreen.screens.first?.frame.height {
                            let visible = ScreenBounds.fromAppKit(x: screen.origin.x, y: screen.origin.y, width: screen.width,
                                                                  height: screen.height, primaryHeight: primaryHeight)
                            let limits = window.frameSizeLimits
                            let size = WindowLayout.clamped(
                                ScreenBounds(x: 0, y: 0, width: min(1180, visible.width), height: min(760, visible.height)),
                                minimum: limits.minimum, maximum: limits.maximum
                            )
                            let frame = WindowLayout.centered(width: size.width, height: size.height, in: visible)
                            window.setFrame(frame.toAppKit(primaryHeight: primaryHeight), display: true)
                        }
                    }
                    // SwiftUI can promote the toolbar search field while installing the window.
                    if let grid = window.initialFirstResponder as? LibraryCollectionView {
                        window.makeFirstResponder(grid)
                    }
                }
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) { notification in
            if let window = notification.object as? NSWindow, window === hostWindow.window {
                // A screenshot put back from the Trash in Finder while the Library was behind it.
                history.adoptRowlessScreenshots()
                model.refresh()
                if cloud.isShown { cloud.refresh() }
                // The sidebar's unread counts, whichever page is open. No timer: only here, on open and on ⌘R.
                comments.refresh()
                likes.refresh()
            }
        }
        .onChange(of: model.selection) { _, _ in
            // AppKit can deselect before selecting the next card in the same key event.
            guard QuickLookPreviewPresenter.followsLibrary else { return }
            switch currentPage {
            case .kind, .tag:
                QuickLookPreviewPresenter.follow(urls: model.selectedItems.map(\.fileURL))
            default: break
            }
        }
        .onChange(of: history.items) { _, _ in model.refresh() }
        .onChange(of: projects.projects) { _, _ in model.refresh() }
        // New Snippet's editor is in the inspector: show it, or the typing has nowhere to go (VM check, 2026-11-17).
        .onChange(of: clipboard.snippetAwaitingFocus) { _, id in if id != nil { inspectorVisible = true } }
        .onChange(of: clipboard.snippetAwaitingName) { _, id in
            if id != nil { inspectorVisible = true }
        }
        .onChange(of: model.sortOrder) { _, value in savedSort = value }
        .sheet(item: $model.pendingConversion) { conversion in
            ImageConversionSheet(conversion: conversion) { model.actionFeedback.show($0) }
        }
        .sheet(item: $model.pendingClipUpload) { batch in
            CloudUploadOptionsPopover(showsTitle: batch.sources.count == 1,
                                      encryptionUnavailable: CloudShareSeal.unavailableReason(fileURLs: batch.sources.map(\.url), isRecording: batch.includesRecording)) { options in
                batch.upload(options: options)
            }
        }
        .sheet(item: $model.pendingCloudUpload) { item in
            let source = item.session.map { CloudSidecarUploader.shareMessageSource(for: $0, itemID: item.historyIDs.first) }
                ?? ShareMessageSource(isVideo: item.isVideo)
            CloudUploadOptionsPopover(suggestedTitle: source.protectedTitle ?? item.title,
                                      encryptionUnavailable: CloudShareSeal.unavailableReason(fileURLs: [item.fileURL],
                                                                                              isRecording: item.isVideo),
                                      messageSource: source) { options in
                model.upload(item, options: options)
            }
        }
        .sheet(isPresented: Binding(get: { !model.pendingGallery.isEmpty }, set: { if !$0 { model.pendingGallery = [] } })) {
            let items = model.pendingGallery
            // The title names the gallery; its images keep their cards' names.
            CloudUploadOptionsPopover(suggestedTitle: "\(items.count) screenshots",
                                      encryptionUnavailable: "Galleries can’t be end-to-end encrypted yet.") { options in
                model.shareGallery(items, options: options)
            }
        }
        .alert("Revert “\(model.pendingRevert?.title ?? "")” to the original?", isPresented: Binding(
            get: { model.pendingRevert != nil }, set: { if !$0 { model.pendingRevert = nil } }
        )) {
            Button("Revert", role: .destructive) { model.revertPendingItem() }
            Button("Cancel", role: .cancel) { model.pendingRevert = nil }
        } message: {
            // Also for a photo Optimize re-encoded, which has no edits.
            Text("It goes back to the file as it was captured, and its edits are removed.")
        }
        .alert("Delete from cloud?", isPresented: Binding(
            get: { model.pendingCloudDelete != nil }, set: { if !$0 { model.pendingCloudDelete = nil } }
        ), presenting: model.pendingCloudDelete) { item in
            Button("Delete", role: .destructive) {
                model.deleteCloudCopy(item)
                model.pendingCloudDelete = nil
            }
            Button("Cancel", role: .cancel) { model.pendingCloudDelete = nil }
        } message: { item in
            Text("This permanently removes the cloud copy and breaks its share link. Your local capture stays in the Library."
                 // Galleries hold images only.
                 + ((item.isVideo ? nil : cloud.galleryNote(forLink: item.cloudURL)).map { " " + $0 } ?? ""))
        }
        .alert("The Library action could not be completed", isPresented: Binding(
            get: { model.errorMessage != nil },
            set: { if !$0 { model.errorMessage = nil } }
        )) {
            Button("OK") { model.errorMessage = nil }
        } message: { Text(model.errorMessage ?? "") }
    }

    @ViewBuilder private var splitLayout: some View {
        if floatingChrome {
            NavigationSplitView(columnVisibility: $columnVisibility) {
                sidebarContent
                    .glassSidebarCollapseOverlay(enabled: true, metrics: glassMetrics) {
                        withAnimation { columnVisibility = .detailOnly }
                    }
                    .toolbar(removing: .sidebarToggle)
                    // On the column's outermost view: set inside sidebarContent, the split item kept AppKit's
                    // 140 pt minimum and no maximum (read with lldb), and the sidebar dragged out over the grid
                    // (sd-h4t8).
                    .navigationSplitViewColumnWidth(min: 180, ideal: 210, max: 280)
            } detail: {
                detailColumn
                    .navigationTitle(title)
                    .toolbar(removing: .title)
                    .overlay(alignment: .top) {
                        glassDetailHeader
                    }
            }
            .navigationSplitViewStyle(.balanced)
            .modifier(LibraryWindowSurface())
            .inspector(isPresented: inspectorChoice) {
                inspectorContent
            }
            // Keep AppKit's full-height sidebar and window-button placement with the native toolbar empty.
            .toolbar { ToolbarSpacer(.flexible) }
            .toolbarBackgroundVisibility(.hidden, for: .windowToolbar)
            // Only to bring the inspector back: while it shows, its own button sits on its leading edge.
            .glassInspectorToggleOverlay(
                enabled: !inspectorVisible,
                isPresented: inspectorChoice,
                metrics: glassMetrics,
                hasKeyboardShortcut: true
            )
        } else {
            NavigationSplitView(columnVisibility: $columnVisibility) {
                sidebarContent
                    .navigationSplitViewColumnWidth(min: 180, ideal: 210, max: 280)
            } detail: {
                detailColumn
                    .modifier(LibraryColumnSeparators(
                        leading: columnVisibility != .detailOnly,
                        trailing: inspectorVisible
                    ))
                    // Inside the detail column the inspector sits under the toolbar,
                    // so the toolbar runs unbroken across it.
                    .inspector(isPresented: inspectorChoice) {
                        inspectorContent
                    }
                    .modifier(LibraryWindowSurface())
                    .navigationTitle(title)
            }
            .navigationSplitViewStyle(.balanced)
            .toolbar { toolbar }
        }
    }

    // Detail-scoped overlay keeps the title and search pills clear of the floating sidebar and inspector panels.
    private var glassDetailHeader: some View {
        let sidebarHidden = columnVisibility == .detailOnly
        let headerHeight = glassMetrics.diameter
        let trailingReserve = inspectorVisible
            ? 12
            : LibraryFloatingSidebar.outerInset + glassMetrics.paneTrailingInset + glassMetrics.diameter + 8
        return HStack(alignment: .center, spacing: 8) {
            if sidebarHidden {
                GlassPaneToggleButton(
                    title: "Show Sidebar",
                    symbol: "sidebar.left",
                    diameter: glassMetrics.diameter
                ) {
                    withAnimation { columnVisibility = .all }
                }
            }
            Text(title)
                .font(.headline)
                .lineLimit(1)
                .padding(.horizontal, 12)
                .frame(height: headerHeight)
                .background { CapsuleGlass().allowsHitTesting(false) }
            Spacer(minLength: 12)
            searchField(onGlass: true)
        }
        .foregroundStyle(AppTheme.glassTitleInk(dark: colorScheme == .dark).color)
        .frame(height: headerHeight)
        .padding(.leading, sidebarHidden ? glassMetrics.trailing + 8 : 12)
        .padding(.trailing, trailingReserve)
        .padding(.top, max(4, glassMetrics.centerY - headerHeight / 2))
        .frame(maxHeight: .infinity, alignment: .top)
        .ignoresSafeArea(.container, edges: .top)
    }

    private var sidebarContent: some View {
        // Two lists on purpose: the floating rows turn off the table's own selection pill (`NeutralListSelection`),
        // and the opaque layout must get a fresh table that still draws it.
        Group {
            if floatingChrome {
                List(selection: sidebarSelection) { sidebarSections }
                    .listStyle(.sidebar)
            } else {
                List(selection: sidebarSelection) { sidebarSections }
                    .listStyle(.sidebar)
            }
        }
        .safeAreaInset(edge: .bottom) {
            HStack(alignment: .center, spacing: 12) {
                Button {
                    SettingsWindowController.show(tab: .general)
                } label: {
                    // Icon only; the label still names it for VoiceOver.
                    Label("Settings", systemImage: "gearshape")
                        .labelStyle(.iconOnly)
                        .padding(.vertical, 8)
                        // A comfortable target, not just the gear's own pixels.
                        .frame(minWidth: 28, alignment: .leading)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("Settings")

                // Cloud storage against the threshold in Settings › Cloud
                // (sd-irc), beside the gear on every page; none until the
                // Worker reports it.
                if let usage = cloud.usage, CloudUploader.shared.isConfigured {
                    CloudUsageBar(usage: usage)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 20)
            .padding(.vertical, 8)
        }
        .modifier(LibrarySidebarSurface())
    }

    @ViewBuilder private var sidebarSections: some View {
        // Option A (sd-ogtp.1.1): Captures is the working folder, everything taken or copied;
        // Library is what the user chose to keep.
        Section("Captures") {
            ForEach(CaptureLibraryFilter.allCases) { filter in
                sidebarRow(filter.title, systemImage: filter.symbol, selection: .kind(filter)) {
                    SidebarCount(model.count(for: filter))
                }
                .modifier(LibraryImportTarget(filter: filter))
            }
            // Copies from any app, beside the captures. While history is
            // off, it opens its setup page.
            sidebarRow("Clipboard", systemImage: "doc.on.clipboard", selection: .clipboard) {
                if clipboardEnabled {
                    SidebarCount(clipboard.historyCount)
                } else {
                    Text("Off").foregroundStyle(.secondary).font(.caption)
                }
            }
            sidebarRow("Pipelines", systemImage: "flowchart", selection: .dropZone) {
                SidebarCount(dropPipelines.pipelines.count)
            }
        }
        Section("Library") {
            sidebarRow("Saved", systemImage: "star", selection: .saved) {
                SidebarCount(model.items.count(where: \.isSaved) + clipboard.savedCount)
            }
            if clipboardEnabled {
                sidebarRow("Snippets", systemImage: "text.badge.star", selection: .snippets) {
                    SidebarCount(clipboard.snippetCount)
                }
            }
        }
        // Uploads and their comments live on the Worker, apart from
        // the captures on this Mac. Until a Worker is set up, one row
        // leads to setup instead of two that both end there (design
        // pass choice 7).
        Section("Cloud") {
            if CloudUploader.shared.isConfigured {
                sidebarRow("Uploads", systemImage: "cloud", selection: .cloud) {
                    if cloud.hasLoaded { SidebarCount(cloud.count(files: false)) }
                }
                sidebarRow("Files", systemImage: "doc", selection: .files) {
                    if cloud.hasLoaded { SidebarCount(cloud.count(files: true)) }
                }
                sidebarRow("Received", systemImage: "tray.and.arrow.down", selection: .received) {
                    if cloud.hasLoaded { SidebarCount(cloud.receivedCount) }
                }
                sidebarRow("Comments", systemImage: "bubble.left.and.bubble.right", selection: .comments) {
                    if comments.hasLoaded, !comments.isUnavailable {
                        FeedCount(total: comments.comments.count, unread: comments.unreadCount)
                    }
                }
                sidebarRow("Likes", systemImage: "heart", selection: .likes) {
                    if likes.hasLoaded, !likes.isUnavailable {
                        FeedCount(total: likes.likes.count, unread: likes.unreadCount)
                    }
                }
            } else {
                sidebarRow("Set Up Cloud", systemImage: "cloud", selection: .cloud) { EmptyView() }
            }
        }
        if !model.tags.isEmpty {
            Section("Tags", isExpanded: $tagsExpanded) {
                ForEach(model.tags, id: \.self) { tag in
                    sidebarRow(tag, selection: .tag(tag), icon: { CaptureTagIcon(tag: tag) }) {
                        SidebarCount(model.tagCounts[tag] ?? 0)
                    }
                    .contextMenu { CaptureTagAppearanceMenu(tag: tag) }
                }
            }
        }
    }

    @ViewBuilder
    private func sidebarRow<Trailing: View>(
        _ title: String,
        systemImage: String,
        selection: CaptureLibrarySidebarSelection,
        @ViewBuilder trailing: @escaping () -> Trailing
    ) -> some View {
        sidebarRow(title, selection: selection, icon: { Image(systemName: systemImage) }, trailing: trailing)
    }

    @ViewBuilder
    private func sidebarRow<Icon: View, Trailing: View>(
        _ title: String,
        selection: CaptureLibrarySidebarSelection,
        @ViewBuilder icon: @escaping () -> Icon,
        @ViewBuilder trailing: @escaping () -> Trailing
    ) -> some View {
        if floatingChrome {
            FloatingSidebarRow(
                title: title,
                isSelected: currentPage == selection,
                icon: icon,
                trailing: trailing
            )
            .tag(selection)
        } else {
            Label {
                HStack {
                    Text(title)
                    Spacer()
                    trailing()
                }
            } icon: {
                icon()
            }
            .tag(selection)
        }
    }

    private var detailColumn: some View {
        LibraryCardSizing { cardWidth in
            detailColumn(cardWidth: cardWidth)
        }
    }

    private func detailColumn(cardWidth: Binding<Double>) -> some View {
        VStack(spacing: 0) {
            VStack(spacing: 0) {
                // Empty pages are only as tall as their message; fill the column anyway. And keep every page out of the
                // column's minimum width: a bar's padding or an empty page's text counted in it pushed the side panes
                // off the smallest window with a wide sidebar (m1, 2026-12-22).
                browser(cardWidth: cardWidth.wrappedValue)
                    .frame(minWidth: 0, maxWidth: .infinity, maxHeight: .infinity)
                if floatingChrome && dropZone.isShown {
                    glassFooter(cardWidth: cardWidth)
                }
            }
            .modifier(LibraryBrowserSurface(showsWorkspace: true))
            .overlay(alignment: .bottom) {
                if floatingChrome && !dropZone.isShown { glassFooter(cardWidth: cardWidth) }
            }
            if !floatingChrome {
                Divider()
                statusBar(cardWidth: cardWidth)
            }
        }
    }

    private var inspectorContent: some View {
        // Keep the split view in charge of pane sizing across selection changes.
        GeometryReader { pane in
            Group {
                if dropZone.isShown {
                    DropZoneLibraryInspector()
                } else if (saved.isShown || clipboard.isShown), clipboard.librarySelectionIDs.count + model.selection.count > 1 {
                    Text("\(clipboard.librarySelectionIDs.count + model.selection.count) items selected")
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if saved.isShown, clipboard.librarySelection != nil {
                    ClipboardLibraryInspector(model: clipboard)
                } else if saved.isShown {
                    CaptureLibraryInspector(model: model, emptyMessage: "Select a capture or clip\nto take a closer look.")
                } else if clipboard.isShown {
                    ClipboardLibraryInspector(model: clipboard)
                } else if comments.isShown {
                    CommentInspector(comments: comments)
                } else if likes.isShown {
                    LikeInspector(likes: likes)
                } else if cloud.isShown {
                    CloudUploadInspector(cloud: cloud)
                } else {
                    CaptureLibraryInspector(model: model)
                }
            }
            .frame(width: pane.size.width, height: pane.size.height)
        }
        // The inspector column paints its own grey, under the
        // toolbar too, so its content carries the sidebar's.
        .modifier(LibrarySidebarSurface())
        // Glass: the hide button rides the inspector's leading edge, as the sidebar's rides its trailing one.
        // A hidden inspector keeps its content, so this button gives ⌥⌘I up to the one that shows it (sd-sleq).
        .glassInspectorCollapseOverlay(enabled: floatingChrome, metrics: glassMetrics, hasKeyboardShortcut: inspectorVisible) {
            inspectorChoice.wrappedValue = false
        }
        // And Send to Rex its trailing edge, level with it, for pictures (the owner, 2026-12-09, sd-k8xx).
        .overlay(alignment: .topTrailing) {
            if floatingChrome, !rexPictures.isEmpty {
                LibraryRexButton(pictures: rexPictures, diameter: glassMetrics.diameter)
                    .padding(.top, glassMetrics.topInsideFloatingPane)
                    .padding(.trailing, glassMetrics.paneTrailingInset)
                    .ignoresSafeArea(.container, edges: .top)
            }
        }
        .inspectorColumnWidth(min: 240, ideal: 280, max: 360)
    }

    /// The pictures Send to Rex sends from the inspector: the capture inspector's selection, when all of it is
    /// pictures, as the right-click menu's Send to Rex… offers it; none with Rex not installed.
    private var rexPictures: [CaptureLibraryItem] {
        guard Rex.installed != nil, !dropZone.isShown, !clipboard.isShown, !comments.isShown, !likes.isShown,
              !cloud.isShown, !saved.isShown || clipboard.librarySelectionIDs.isEmpty else { return [] }
        let items = model.selectedItems
        return items.allSatisfy { !$0.isVideo } ? items : []
    }

    @ViewBuilder private func browser(cardWidth: Double) -> some View {
        if dropZone.isShown {
            DropZoneLibraryPage()
        } else if saved.isShown {
            LibrarySavedPage(cardWidth: cardWidth, layout: layout)
        } else if clipboard.isShown {
            ClipboardLibraryPage(model: clipboard, cardWidth: cardWidth, layout: layout)
        } else if comments.isShown {
            CommentsLibraryPage(comments: comments)
        } else if likes.isShown {
            LikesLibraryPage(likes: likes)
        } else if cloud.isShown {
            CloudLibraryPage(cloud: cloud, cardWidth: cardWidth, layout: layout)
        } else {
            // Keep the keyboard target in the window while the capture index loads.
            VStack(spacing: 0) {
                if let problem = history.historyProblem { LibraryProblemBar(problem: problem) }
                LibraryCaptureCollection(items: model.visibleItems, layout: layout, cardWidth: cardWidth, model: model)
                    .overlay { capturePlaceholder }
                    .modifier(LibraryImportTarget(filter: captureWordingFilter))
            }
        }
    }

    @ViewBuilder private var capturePlaceholder: some View {
        if !model.hasLoaded {
            ProgressView("Loading Library…").workspaceTextPlate().frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if model.visibleItems.isEmpty {
            if !model.searchText.isEmpty {
                ContentUnavailableView {
                    Label("No Results for “\(model.searchText)”", systemImage: "magnifyingglass")
                } description: {
                    Text(activeFilter == .all
                        ? "Try a different word or clear the search."
                        : "Nothing in \(activeFilter.title) matches. Try searching all your captures.")
                } actions: {
                    HStack {
                        if activeFilter != .all {
                            // Widening keeps the query and may find the other
                            // kind of capture, so it's the likeliest next step.
                            Button("Search All Captures") { model.filter = .all }
                                .buttonStyle(.borderedProminent)
                        }
                        Button("Clear Search") { model.searchText = "" }
                            .buttonStyle(.bordered)
                    }
                    .controlSize(.large)
                }
                .workspaceTextPlate()
            } else {
                ContentUnavailableView {
                    Label(emptyLibraryTitle, systemImage: activeFilter.symbol)
                } description: {
                    Text(emptyLibraryDescription)
                } actions: {
                    VStack(spacing: 12) {
                        emptyActions
                        if let shortcutLine {
                            Text(shortcutLine)
                                .font(.callout)
                                .foregroundStyle(.secondary)
                                .multilineTextAlignment(.center)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
                .workspaceTextPlate()
            }
        }
    }

    private var emptyLibraryTitle: String {
        switch activeFilter {
        case .all: "No Captures Yet"
        case .screenshots: "No Screenshots Yet"
        case .recordings: "No Recordings Yet"
        }
    }

    private var emptyLibraryDescription: String {
        switch activeFilter {
        case .all: "Drop or paste images and movies here to edit a local copy."
        case .screenshots: "Drop or paste an image here to annotate a local copy."
        case .recordings: "Drop or paste a movie here to edit a local copy in Studio."
        }
    }

    /// One prominent button for the page's likeliest action and at most one
    /// standard one beside it, at the same size (HIG: Buttons).
    private var emptyActions: some View {
        HStack {
            switch activeFilter {
            case .all:
                captureAreaButton.buttonStyle(.borderedProminent)
                recordScreenButton.buttonStyle(.bordered)
            case .screenshots:
                captureAreaButton.buttonStyle(.borderedProminent)
                Button("Capture Window") { CaptureCoordinator.shared.captureWindow() }
                    .buttonStyle(.bordered)
            case .recordings:
                recordScreenButton.buttonStyle(.borderedProminent)
            }
        }
        .controlSize(.large)
    }

    /// The page's capture shortcuts as the user set them, so an empty page
    /// teaches the keys that work from anywhere. Keys that failed to register
    /// are left out, and with none left there's no line at all. Non-breaking
    /// spaces keep each key with its name, so the line wraps between them,
    /// including the space inside a modifier key on its own ("Right ⌥", "⌥ ⌥").
    private var shortcutLine: String? {
        let actions: [(CaptureHotkeyAction, String)] = switch activeFilter {
        case .all: [(.area, "Area"), (.window, "Window"), (.fullscreen, "Fullscreen"), (.screenRecording, "Record")]
        case .screenshots: [(.area, "Area"), (.window, "Window"), (.fullscreen, "Fullscreen")]
        case .recordings: [(.screenRecording, "Record")]
        }
        let keys = actions
            .filter { HotkeyManager.shared.registrationErrors[$0.0] == nil }
            .compactMap { action, name in
                CaptureHotkeyPreferences.shortcut(for: action).map {
                    $0.displayTokens.joined().replacingOccurrences(of: " ", with: "\u{00A0}") + "\u{00A0}" + name
                }
            }
        guard !keys.isEmpty else { return nil }
        let heading = keys.count == 1 ? "Shortcut that works anywhere" : "Shortcuts that work anywhere"
        return heading + "\n" + keys.joined(separator: "\u{00A0}· ")
    }

    private var captureAreaButton: some View {
        Button("Capture Area") { CaptureCoordinator.shared.captureArea() }
    }

    /// The ellipsis: it opens the recording picker rather than starting at once.
    private var recordScreenButton: some View {
        Button("Record Screen…") { RecordingBarPresenter.shared.showPicker() }
            .disabled(ScreenRecordingManager.shared.isActive || ScrollingCapturePresenter.shared.isRunning)
    }

    private static let glassFooterPillHeight: CGFloat = 32

    private var hasLeadingStatus: Bool {
        if model.operationTitle != nil || model.actionFeedback.message != nil
            || model.savedAgentPrompt != nil || model.copiedLink != nil
            || dropZone.isShown || comments.isShown || likes.isShown || cloud.isShown || saved.isShown {
            return true
        }
        return !clipboard.isShown || clipboardEnabled
    }

    private var isStatusRefreshing: Bool {
        dropZone.isShown || clipboard.isShown ? false : comments.isShown ? comments.isLoading : likes.isShown ? likes.isLoading : cloud.isShown ? cloud.isLoading : model.isLoading
    }

    private var showsViewControls: Bool {
        !dropZone.isShown && !comments.isShown && !likes.isShown && (!clipboard.isShown || clipboardEnabled)
    }

    @ViewBuilder private var statusLeading: some View {
        if let title = model.operationTitle {
            if let id = model.uploadingItemID,
               let progress = CloudUploader.shared.uploadProgress[id] {
                let status = LibraryUploadProgress(progress: progress, title: title)
                ProgressView(value: status.fraction)
                    .progressViewStyle(.linear)
                    .controlSize(.mini)
                    .frame(minWidth: 40, idealWidth: 100, maxWidth: 120)
                    .accessibilityLabel("Upload progress")
                Text(status.label)
                    .lineLimit(1)
                    .truncationMode(.tail)
                Text(status.fraction, format: .percent.precision(.fractionLength(0)).rounded(rule: .down))
                    .fixedSize()
                    .layoutPriority(1)
                    .foregroundStyle(floatingChrome ? AppTheme.glassTitleInk(dark: colorScheme == .dark).color : Color.primary)
            } else {
                ProgressView().controlSize(.mini)
                Text(title)
                if let export = model.agentPromptExport {
                    Text("\(Int((export.progress * 100).rounded()))%").monospacedDigit()
                }
            }
        } else if let done = model.actionFeedback.message {
            StatusSuccess(title: done, systemImage: "checkmark.circle.fill", onGlass: floatingChrome)
        } else if let folder = model.savedAgentPrompt {
            Button {
                NSWorkspace.shared.activateFileViewerSelecting([folder])
            } label: {
                StatusSuccess(title: "Prompt Copied", systemImage: "checkmark.circle.fill", onGlass: floatingChrome)
            }
            .buttonStyle(.plain)
            .help("Reveal \(folder.lastPathComponent) in Finder")
        } else if let link = model.copiedLink {
            Button {
                CloudShareLinks.copy([link], feedback: model.actionFeedback)
            } label: {
                StatusSuccess(title: "Link Copied", systemImage: "checkmark.icloud", onGlass: floatingChrome)
            }
            .buttonStyle(.plain)
            .help("Copy the gallery link again")
        } else if comments.isShown {
            let count = comments.visibleComments.count
            Text("\(count) \(count == 1 ? "comment" : "comments")")
            if !comments.selection.isEmpty { Text("· \(comments.selection.count) selected") }
            if !comments.deletingIDs.isEmpty { Text("· Deleting…") }
        } else if likes.isShown {
            let count = likes.visibleLikes.count
            Text("\(count) \(count == 1 ? "like" : "likes")")
            if !likes.selection.isEmpty { Text("· \(likes.selection.count) selected") }
        } else if cloud.isShown, let fetch = cloud.previewFetch {
            ProgressView(value: fetch.total).controlSize(.mini).frame(width: 60)
            Text(fetch.title)
            Button("Stop Downloading", systemImage: "xmark.circle.fill") { cloud.cancelPreview() }
                .labelStyle(.iconOnly)
                .buttonStyle(.plain)
                .help("Stop downloading")
        } else if cloud.isShown {
            let count = cloud.visibleUploads.count
            Text("\(count) \(cloud.showsFiles || cloud.showsReceived ? (count == 1 ? "file" : "files") : count == 1 ? "upload" : "uploads")")
            if !cloud.selection.isEmpty { Text("· \(cloud.selection.count) selected") }
            if !cloud.deletingIDs.isEmpty { Text("· Deleting…") }
        } else if dropZone.isShown {
            let count = dropPipelines.pipelines.count
            Text("\(count) \(count == 1 ? "pipeline" : "pipelines")")
            if let active = dropPipelines.selectedPipeline { Text("· \(active.name)") }
        } else if saved.isShown {
            let count = saved.cards.count
            Text("\(count) saved")
            let selected = model.selection.count + clipboard.librarySelectionIDs.count
            if selected > 0 { Text("· \(selected) selected") }
        } else if clipboard.isShown {
            if clipboardEnabled {
                let count = clipboard.librarySections(query: model.searchText).reduce(0) { $0 + $1.entries.count }
                if !clipboard.librarySelectionIDs.isEmpty { Text("\(clipboard.librarySelectionIDs.count) selected ·") }
                Text("\(count) \(clipboard.showsSnippets ? (count == 1 ? "snippet" : "snippets") : count == 1 ? "copy" : "copies")")
            }
        } else {
            Text(captureWordingFilter.countLabel(for: model.visibleItems.count))
            if !model.selection.isEmpty { Text("· \(model.selection.count) selected") }
        }
    }

    @ViewBuilder private func statusTrailing(cardWidth: Binding<Double>) -> some View {
        if isStatusRefreshing {
            ProgressView().controlSize(.mini)
                .help(comments.isShown ? "Refreshing comments" : likes.isShown ? "Refreshing likes"
                      : cloud.isShown ? "Refreshing uploads" : "Refreshing Library")
        }
        if showsViewControls {
            Picker("Layout", selection: showsListBinding) {
                Label("Grid", systemImage: "square.grid.2x2").tag(false)
                Label("List", systemImage: "list.bullet").tag(true)
            }
            .pickerStyle(.segmented).labelsHidden().labelStyle(.iconOnly).controlSize(.small).fixedSize()
            if !showsList {
                // Capped where the 640 px thumbnails stay sharp on Retina.
                Slider(value: cardWidth, in: LibraryCardWidth.range) {
                    EmptyView()
                } minimumValueLabel: {
                    Image(systemName: "photo").imageScale(.small)
                } maximumValueLabel: {
                    Image(systemName: "photo").imageScale(.large)
                }
                .controlSize(.mini)
                .frame(width: 150)
                .accessibilityLabel("Card size")
                .help("Card size")
            }
        }
    }

    private func statusBar(cardWidth: Binding<Double>) -> some View {
        HStack(spacing: 8) {
            statusLeading
            Spacer()
            statusTrailing(cardWidth: cardWidth)
        }
        .font(.caption)
        .monospacedDigit()
        .foregroundStyle(.secondary)
        // 20, not a DS step: it lines the count up with the toolbar title above.
        .padding(.horizontal, 20)
        // Keep the status bar out of the column's minimum width. With the card
        // size slider counted in it, resizing the window looped in AppKit's
        // constraint pass until it crashed.
        .frame(minWidth: 0, maxWidth: .infinity)
        .frame(height: 30)
    }

    /// Glass: two floating Liquid Glass pills over the bottom of the browser (count on the left, view controls on the
    /// right) with no strip behind them, so cards scroll underneath and show between them.
    private func glassFooter(cardWidth: Binding<Double>) -> some View {
        HStack(spacing: 12) {
            if hasLeadingStatus {
                HStack(spacing: 6) {
                    statusLeading
                }
                .lineLimit(1)
                .padding(.horizontal, 12)
                .frame(height: Self.glassFooterPillHeight)
                .background { CapsuleGlass().allowsHitTesting(false) }
            }
            Spacer(minLength: 0)
            if isStatusRefreshing || showsViewControls {
                HStack(spacing: 8) {
                    statusTrailing(cardWidth: cardWidth)
                }
                .padding(.leading, showsViewControls && !isStatusRefreshing ? 6 : 10)
                .padding(.trailing, showsViewControls && showsList ? 6 : 12)
                .frame(height: Self.glassFooterPillHeight)
                .background { CapsuleGlass().allowsHitTesting(false) }
            }
        }
        .font(.caption)
        .monospacedDigit()
        .foregroundStyle(AppTheme.glassTitleInk(dark: colorScheme == .dark).color)
        .tint(AppTheme.glassControlTint(dark: colorScheme == .dark).color)
        // 8 pt lines the count text (8 + 12 = 20) and pill edge up with the title pill above, and aligns the pills'
        // bottom edge with the floating sidebar's 8 pt inset.
        .padding(.horizontal, 8)
        .padding(.bottom, 8)
        // Keep the footer out of the column's minimum width (see statusBar).
        .frame(minWidth: 0, maxWidth: .infinity)
    }

    /// ⌘R refreshes the page. Its menu item went with the toolbar's sort
    /// menu; Refresh is also in the right-click menu between the cards.
    private var refreshShortcut: some View {
        Button("Refresh", action: refreshPage)
        .keyboardShortcut("r", modifiers: .command)
        .opacity(0)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    private func refreshPage() {
        if comments.isShown { comments.refresh() } else if likes.isShown { likes.refresh() }
        else if cloud.isShown { cloud.refresh() }
        else if clipboard.isShown { clipboard.refresh() }
        else if saved.isShown { clipboard.refresh(); history.reload(); model.refresh() }
        else { history.reload(); model.refresh() }
    }

    /// What the command palette reaches in this window.
    private var paletteHooks: LibraryPaletteHooks {
        LibraryPaletteHooks(
            sidebarShown: { columnVisibility != .detailOnly },
            toggleSidebar: { withAnimation { columnVisibility = columnVisibility == .detailOnly ? .all : .detailOnly } },
            inspectorShown: { inspectorVisible },
            toggleInspector: { inspectorChoice.wrappedValue.toggle() },
            find: { searchFocusRequest += 1 },
            refresh: refreshPage)
    }

    private func searchField(onGlass: Bool) -> some View {
        HStack(spacing: 4) {
            if onGlass {
                Button { searchFocusRequest += 1 } label: {
                    Image(systemName: "magnifyingglass")
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .focusable(false)
                .accessibilityLabel("Search")
            }
            LibrarySearchField(
                text: $model.searchText,
                prompt: dropZone.isShown ? "Search pipelines" : saved.isShown ? "Search saved" : clipboard.isShown ? (clipboard.showsSnippets ? "Search snippets" : "Search clipboard") : comments.isShown ? "Search comments" : likes.isShown ? "Search likes" : cloud.isShown ? (cloud.showsReceived ? "Search received files" : cloud.showsFiles ? "Search files" : "Search uploads") : captureWordingFilter.searchPrompt,
                bezel: !onGlass,
                focusRequest: searchFocusRequest
            )
            if !model.searchText.isEmpty {
                Button { LibrarySearchField.Coordinator.clear($model.searchText) } label: {
                    Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Clear Search")
                .help("Clear Search")
            }
        }
        .padding(.horizontal, onGlass ? 8 : 0)
        .frame(minWidth: 120, idealWidth: 320, maxWidth: 320)
        .frame(height: onGlass ? glassMetrics.diameter : nil)
        .background {
            if onGlass { CapsuleGlass().allowsHitTesting(false) }
        }
    }

    @ToolbarContentBuilder private var searchToolbarItem: some ToolbarContent {
        ToolbarItem(placement: .primaryAction) { searchField(onGlass: false) }
        .sharedBackgroundVisibility(.visible)
    }

    @ToolbarContentBuilder private var inspectorToggleToolbarItem: some ToolbarContent {
        ToolbarItem(placement: .primaryAction) {
            Button { inspectorChoice.wrappedValue.toggle() } label: {
                Label(inspectorVisible ? "Hide Inspector" : "Show Inspector", systemImage: "sidebar.right")
            }
            .keyboardShortcut("i", modifiers: [.command, .option])
            .help(inspectorVisible ? "Hide Inspector" : "Show Inspector")
        }
        .sharedBackgroundVisibility(.hidden)
    }

    @ToolbarContentBuilder private var toolbar: some ToolbarContent {
        searchToolbarItem
        // Without the floating chrome the inspector sits under this toolbar, so its Send to Rex goes here.
        if inspectorVisible, !rexPictures.isEmpty {
            ToolbarItem(placement: .primaryAction) {
                LibraryRexButton(pictures: rexPictures, diameter: GlassWindowButtonMetrics.height)
            }
            .sharedBackgroundVisibility(.hidden)
        }
        inspectorToggleToolbarItem
    }
}

// Live slider updates belong to the browser; invalidating the split view also relays out its panes.
private struct LibraryCardSizing<Content: View>: View {
    @AppStorage("captureLibrary.cardWidth") private var cardWidth = 220.0
    @ViewBuilder let content: (Binding<Double>) -> Content

    private var clampedWidth: Binding<Double> {
        let range = LibraryCardWidth.range
        return Binding(
            get: { min(range.upperBound, max(range.lowerBound, cardWidth)) },
            set: { cardWidth = min(range.upperBound, max(range.lowerBound, $0)) }
        )
    }

    var body: some View {
        let width = clampedWidth
        content(width)
            .focusedSceneValue(\.captureLibraryCardWidth, width)
    }
}

struct LibraryCaptureCollection: View {
    let items: [CaptureLibraryItem]
    let layout: CaptureLibraryLayout
    let cardWidth: CGFloat
    @Bindable var model: CaptureLibraryModel

    var body: some View {
        CaptureLibraryCollection(items: items, revision: model.contentRevision, layout: layout,
            cardWidth: cardWidth, selection: $model.selection, isBusy: model.isBusy, takesInitialFocus: true,
            cell: { item, selected, onTitleFrame in
                AnyView(LibraryCellContent(item: item, selected: selected, layout: layout, onTitleFrame: onTitleFrame))
            },
            menu: { [model] in model.menuItems(selected: $0) },
            backgroundMenu: { [model] in model.backgroundMenuItems { model.refresh() } },
            dragWriter: { try LibrarySavedCard.capture($0).dragWriter() },
            // The native AppKit card (LibraryNativeCaptureItem) is off: it crashed in a layout pass
            // (configure forces layoutSubtreeIfNeeded inside NSCollectionView's own layout) and its app icons
            // lagged while scrolling. Pass `nativeCapture: { $0 }` to turn it back on.
            onAction: model.perform)
    }
}

/// A Comments or Likes row's count: the total, as other rows count, with a dot while some are
/// new since the page was last open.
private struct FeedCount: View {
    let total: Int
    let unread: Int

    var body: some View {
        // Nothing at zero, as every other sidebar count (Astra R4).
        HStack(spacing: 5) {
            if unread > 0 { Circle().fill(.tint).frame(width: 6, height: 6) }
            if total > 0 { Text(total, format: .number) }
        }
        .foregroundStyle(.secondary)
        .font(.caption.monospacedDigit())
        .help(unread > 0 ? "\(unread) new" : "")
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(unread > 0 ? "\(total), \(unread) new" : "\(total)")
    }
}


/// AppKit's twin of `floatingGlass`: a Liquid Glass capsule with `GlassMetrics.shade` inside.
final class CapsuleGlassView: NSGlassEffectView {
    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        style = .regular
        contentView = GlassShadeView()
    }

    required init?(coder: NSCoder) { nil }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        if newSize.height > 0 { cornerRadius = newSize.height / 2 }
    }

    override func layout() {
        super.layout()
        if bounds.height > 0 { cornerRadius = bounds.height / 2 }
    }
}

private final class GlassShadeView: NSView {
    override var wantsUpdateLayer: Bool { true }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
    }

    required init?(coder: NSCoder) { nil }

    override func updateLayer() { layer?.backgroundColor = GlassMetrics.shade.cgColor }
}

/// A box `GlassWindowButtonMetrics.height` tall around macOS's window buttons, pinned to them, whose frame is reported
/// as the metrics the pane toggles and the Library's header follow. While the buttons float over the picture it shows
/// the title pill's glass as their capsule; over an open sidebar pane, whose glass backs them, it draws nothing.
final class WindowButtonFrameView: NSView {
    var onFrameMetrics: ((GlassWindowButtonMetrics) -> Void)?
    private var lastReportedMetrics: GlassWindowButtonMetrics?
    private let glass = CapsuleGlassView()

    var showsGlass: Bool {
        get { !glass.isHidden }
        set { glass.isHidden = !newValue }
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        glass.frame = bounds
        glass.autoresizingMask = [.width, .height]
        addSubview(glass)
    }

    required init?(coder: NSCoder) { nil }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        super.viewWillMove(toWindow: newWindow)
        if newWindow == nil { onFrameMetrics = nil }
    }

    override func setFrameOrigin(_ newOrigin: NSPoint) {
        super.setFrameOrigin(newOrigin)
        reportMetricsIfNeeded()
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        reportMetricsIfNeeded()
    }

    override func layout() {
        super.layout()
        reportMetricsIfNeeded()
    }

    func reportMetricsIfNeeded() {
        guard let onFrameMetrics, let container = superview, frame.height > 0 else { return }
        let top = container.isFlipped ? frame.minY : container.bounds.height - frame.maxY
        let metrics = GlassWindowButtonMetrics(
            top: top.rounded(),
            diameter: frame.height.rounded(),
            trailing: frame.maxX.rounded(),
            leading: frame.minX.rounded()
        )
        guard metrics != lastReportedMetrics else { return }
        lastReportedMetrics = metrics
        DispatchQueue.main.async { onFrameMetrics(metrics) }
    }
}

struct CapsuleGlass: NSViewRepresentable {
    func makeNSView(context: Context) -> CapsuleGlassView { CapsuleGlassView() }

    func updateNSView(_ view: CapsuleGlassView, context: Context) {}
}

/// Measured geometry of the box around a window's buttons (`WindowButtonFrameView`), in top-down window coordinates.
/// The floating toggles' glass circles and the Library's title and search pills take its `diameter`.
struct GlassWindowButtonMetrics: Equatable {
    let top: CGFloat
    let diameter: CGFloat
    let trailing: CGFloat
    let leading: CGFloat

    var centerY: CGFloat { top + diameter / 2 }
    // Floor 0, not 4: the 34 pt box starts 1 pt inside the floating pane, and the hide toggles stay level with it
    // (neither draws glass there: the pane's glass backs them).
    var topInsideFloatingPane: CGFloat { max(0, top - LibraryFloatingSidebar.verticalInset) }
    var paneTrailingInset: CGFloat { max(6, leading - LibraryFloatingSidebar.outerInset) }

    /// The one height of the floating chrome (sd-11go): the box around macOS's window buttons, the sidebar and inspector
    /// toggles (which take its measured `diameter`), and the Library's glass title and search pills.
    static let height: CGFloat = 34

    /// Until the first measurement: macOS's 14 pt buttons with the close button's top at 19 and left at 21, and the
    /// zoom button's right at 79.
    static let fallback: GlassWindowButtonMetrics = {
        let padding = (height - 14) / 2
        return GlassWindowButtonMetrics(top: 19 - padding, diameter: height, trailing: 79 + padding, leading: 21 - padding)
    }()
}

/// Floating chrome: macOS's own close, minimize and zoom buttons stay untouched in the titlebar, so hover glyphs, the
/// green button's menu, inactive dimming and VoiceOver/accessibility all stay native. A `WindowButtonFrameView` pinned
/// around them measures where they sit, and puts the title pill's glass under them while they float over the
/// picture (sd-11go).
enum GlassWindowButtonFrame {
    private static let id = NSUserInterfaceItemIdentifier("GlassWindowButtonFrame")

    /// Releases callback closures attached to the window frame when the window closes.
    static func detach(_ window: NSWindow?) {
        guard let frame = window?.contentView?.superview else { return }
        for case let box as WindowButtonFrameView in frame.subviews where box.identifier == id {
            box.onFrameMetrics = nil
        }
    }

    /// False while the standard window buttons aren't in the window frame and laid out yet. `glass`: the buttons float
    /// over the picture (no open sidebar pane under them), so they get the title pill's glass.
    static func update(
        _ window: NSWindow?,
        shown: Bool,
        glass: Bool = true,
        onMetrics: ((GlassWindowButtonMetrics) -> Void)? = nil
    ) -> Bool {
        guard let window, let content = window.contentView, let frame = content.superview else { return true }
        let existing = frame.subviews.filter { $0.identifier == id }
        guard shown, !window.styleMask.contains(.fullScreen) else {
            existing.forEach { $0.removeFromSuperview() }
            return true
        }
        guard let close = window.standardWindowButton(.closeButton),
              let zoom = window.standardWindowButton(.zoomButton),
              !close.isHidden, !zoom.isHidden,
              close.frame.width > 0, zoom.frame.width > 0,
              close.isDescendant(of: frame), zoom.isDescendant(of: frame) else {
            existing.forEach { $0.removeFromSuperview() }
            return false
        }
        if existing.count == 1,
           let box = existing[0] as? WindowButtonFrameView,
           frame.constraints.contains(where: { $0.firstItem === box && $0.isActive }) {
            box.showsGlass = glass
            box.onFrameMetrics = onMetrics
            box.reportMetricsIfNeeded()
            return true
        }
        existing.forEach { $0.removeFromSuperview() }
        // The same padding on every side, so the box is `GlassWindowButtonMetrics.height` tall around the buttons.
        let padding = (GlassWindowButtonMetrics.height - close.frame.height) / 2
        var titlebar: NSView = close
        while let up = titlebar.superview, up !== frame { titlebar = up }
        let buttonBounds = close.convert(close.bounds, to: frame).union(zoom.convert(zoom.bounds, to: frame))
        let box = WindowButtonFrameView(frame: buttonBounds.insetBy(dx: -padding, dy: -padding))
        box.identifier = id
        box.showsGlass = glass
        box.onFrameMetrics = onMetrics
        box.translatesAutoresizingMaskIntoConstraints = false
        frame.addSubview(box, positioned: .below, relativeTo: titlebar)
        NSLayoutConstraint.activate([
            box.leadingAnchor.constraint(equalTo: close.leadingAnchor, constant: -padding),
            box.trailingAnchor.constraint(equalTo: zoom.trailingAnchor, constant: padding),
            box.topAnchor.constraint(equalTo: close.topAnchor, constant: -padding),
            box.bottomAnchor.constraint(equalTo: close.bottomAnchor, constant: padding),
        ])
        let closeRect = close.convert(close.bounds, to: frame)
        let zoomRect = zoom.convert(zoom.bounds, to: frame)
        let top = (frame.isFlipped ? closeRect.minY : frame.bounds.height - closeRect.maxY) - padding
        let initial = GlassWindowButtonMetrics(
            top: top.rounded(),
            diameter: (closeRect.height + padding * 2).rounded(),
            trailing: (zoomRect.maxX + padding).rounded(),
            leading: (closeRect.minX - padding).rounded()
        )
        DispatchQueue.main.async { onMetrics?(initial) }
        return true
    }
}

/// Floating chrome (`FloatingGlassChrome`, in every theme): float the Library's side panes as inset, rounded, lifted
/// glass panes with a subtle light rim and no flat full-height split divider beside them. The left sidebar needs this
/// only on macOS 27.2+ (macOS 26 already floats it natively); the right inspector needs it on both macOS 26 and 27.2+.
/// Reduce Transparency and Increase Contrast restore the flush layout untouched.
enum LibraryFloatingSidebar {
    static let outerInset: CGFloat = 8
    static let verticalInset: CGFloat = 8
    private static let innerInset: CGFloat = 0
    /// Concentric with the window corner (~19-20 pt minus 8 pt inset), giving crisp panes rather than pill-like corners.
    static let cornerRadius: CGFloat = 11
    private static let rimID = NSUserInterfaceItemIdentifier("LibraryFloatingSidebarRim")
    private static let shadowID = NSUserInterfaceItemIdentifier("LibraryFloatingSidebarShadow")
    private static let paneGlassID = NSUserInterfaceItemIdentifier("LibraryFloatingPaneGlass")

    private struct Pane {
        let glass: NSGlassEffectView
        let wrapper: NSView
        let split: NSSplitView
        let isCollapsed: Bool
    }

    private final class FloatingPaneGlassView: NSGlassEffectView {
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }

    /// Casts the floating pane's drop shadow strictly outside its continuous rounded rect, so the pane itself can clip
    /// its layer (`masksToBounds = true`) with no transparent corner tips sticking out and no dark fill under the glass.
    private final class SidebarShadowView: NSView {
        private let shadowLayer = CALayer()
        private let maskLayer = CAShapeLayer()
        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override init(frame frameRect: NSRect) {
            super.init(frame: frameRect)
            wantsLayer = true
            clipsToBounds = false
            layer?.masksToBounds = false
            shadowLayer.masksToBounds = false
            shadowLayer.shadowColor = NSColor.black.withAlphaComponent(0.22).cgColor
            shadowLayer.shadowOpacity = 1
            shadowLayer.shadowRadius = 7
            shadowLayer.shadowOffset = CGSize(width: 0, height: -2)
            layer?.addSublayer(shadowLayer)
            maskLayer.fillRule = .evenOdd
            maskLayer.fillColor = NSColor.black.cgColor
            layer?.mask = maskLayer
        }

        required init?(coder: NSCoder) { nil }

        override func layout() {
            super.layout()
            guard bounds.width > 0, bounds.height > 0 else { return }
            shadowLayer.frame = bounds
            maskLayer.frame = bounds
            let inner = RoundedRectangle(cornerRadius: LibraryFloatingSidebar.cornerRadius, style: .continuous)
                .path(in: bounds)
                .cgPath
            shadowLayer.shadowPath = inner
            let outer = CGMutablePath()
            outer.addRect(bounds.insetBy(dx: -40, dy: -40))
            outer.addPath(inner)
            maskLayer.path = outer
        }
    }

    /// Subtle 0.5 pt rim matching the Glass cards' `frost.rim`, sharpening a floating pane's perimeter where AppKit's
    /// glass draws no specular border of its own.
    private final class SidebarRimView: NSView {
        override var wantsUpdateLayer: Bool { true }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override init(frame frameRect: NSRect) {
            super.init(frame: frameRect)
            wantsLayer = true
            layer?.borderWidth = 0.5
            layer?.cornerRadius = LibraryFloatingSidebar.cornerRadius
            layer?.cornerCurve = .continuous
        }

        required init?(coder: NSCoder) { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            updateRimColor()
        }

        override func viewDidChangeEffectiveAppearance() {
            super.viewDidChangeEffectiveAppearance()
            updateRimColor()
        }

        override func updateLayer() {
            super.updateLayer()
            updateRimColor()
        }

        func updateRimColor() {
            let isDark = effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
            let rim: ThemeColor = .white(opacity: isDark ? 0.16 : 0.55)
            layer?.borderColor = rim.nsColor.cgColor
        }
    }

    /// False while an expanded pane's glass wrapper isn't in the window and laid out yet.
    static func update(
        _ window: NSWindow?,
        floating: Bool,
        hasSidebar: Bool = true,
        sidebarVisible: Bool = true,
        inspectorVisible: Bool = true
    ) -> Bool {
        guard let content = window?.contentView else { return true }
        var sidebarDone = true
        // ponytail: 27.2+ flattened NavigationSplitView's sidebar glass (26.x already floats it);
        // drop the sidebar branch if a future macOS restores floating sidebars or exposes a public opt-in.
        if #available(macOS 27.2, *), hasSidebar {
            if let sidebar = findPane(behavior: .sidebar, in: content) {
                // A pane told to show is still collapsed at first: not done, or it would open flush against the window.
                sidebarDone = sidebar.isCollapsed
                    ? !sidebarVisible
                    : updatePane(sidebar, floating: floating, isTrailing: false)
            } else {
                sidebarDone = false
            }
        }
        var inspectorDone = true
        if let inspector = findPane(behavior: .inspector, in: content) {
            inspectorDone = inspector.isCollapsed
                ? !inspectorVisible
                : updatePane(inspector, floating: floating, isTrailing: true)
        } else if inspectorVisible {
            inspectorDone = false
        }
        return sidebarDone && inspectorDone
    }

    private static func updatePane(_ pane: Pane, floating: Bool, isTrailing: Bool) -> Bool {
        guard pane.wrapper.frame.width > 0 else { return false }
        let (glass, wrapper, split) = (pane.glass, pane.wrapper, pane.split)
        let lead = floating ? (isTrailing ? innerInset : outerInset) : 0
        let trail = floating ? (isTrailing ? outerInset : innerInset) : 0
        let vert = floating ? verticalInset : 0

        // While a pane slides in, the constraint for the window's edge isn't there yet: look again until it is.
        var outerEdgeSet = false
        for constraint in wrapper.constraints {
            let isGlassToWrapper = (constraint.firstItem === glass && constraint.secondItem === wrapper)
                || (constraint.firstItem === wrapper && constraint.secondItem === glass)
            guard isGlassToWrapper else { continue }
            switch (constraint.firstAttribute, constraint.secondAttribute) {
            case (.leading, .leading):
                constraint.constant = (constraint.firstItem === glass) ? lead : -lead
                if !isTrailing { outerEdgeSet = true }
            case (.trailing, .trailing):
                constraint.constant = (constraint.firstItem === glass) ? -trail : trail
                if isTrailing { outerEdgeSet = true }
            case (.top, .top):
                constraint.constant = (constraint.firstItem === glass) ? vert : -vert
            case (.bottom, .bottom):
                constraint.constant = (constraint.firstItem === glass) ? -vert : vert
            case (.width, .width):
                let horizontal = lead + trail
                constraint.constant = (constraint.firstItem === glass) ? -horizontal : horizontal
            default: break
            }
        }

        // On macOS 26, the inspector's NSContainerConcentricGlassEffectView leaves its inner corners square and drops
        // its frost scrim when inactive. Clip its layer to the floating radius (keeping its SwiftUI content intact) and
        // back it with a regular rounded NSGlassEffectView that casts the lift shadow and holds frost when inactive.
        let useBackdropGlass: Bool
        if #available(macOS 27.2, *) {
            useBackdropGlass = false
        } else {
            useBackdropGlass = isTrailing
        }

        let existingBackdrop = wrapper.subviews.first { $0.identifier == paneGlassID }
        let existingShadow = wrapper.subviews.first { $0.identifier == shadowID }
        let existingRim = wrapper.subviews.first { $0.identifier == rimID }
        // Clip the pane's layer to the continuous floating radius on both macOS 26 and 27.2+ so neither
        // NSContainerConcentricGlassEffectView's inner corners nor scroll-edge pocket layers protrude as corner tips.
        glass.wantsLayer = true
        glass.layer?.cornerRadius = floating ? cornerRadius : 0
        glass.layer?.cornerCurve = .continuous
        glass.layer?.masksToBounds = floating
        glass.shadow = nil

        if useBackdropGlass {
            existingShadow?.removeFromSuperview()
            if floating {
                let backdrop: NSView
                if let existingBackdrop {
                    backdrop = existingBackdrop
                } else {
                    let view = FloatingPaneGlassView()
                    view.identifier = paneGlassID
                    view.style = .regular
                    view.cornerRadius = cornerRadius
                    view.translatesAutoresizingMaskIntoConstraints = false
                    wrapper.addSubview(view, positioned: .below, relativeTo: glass)
                    NSLayoutConstraint.activate([
                        view.leadingAnchor.constraint(equalTo: glass.leadingAnchor),
                        view.trailingAnchor.constraint(equalTo: glass.trailingAnchor),
                        view.topAnchor.constraint(equalTo: glass.topAnchor),
                        view.bottomAnchor.constraint(equalTo: glass.bottomAnchor),
                    ])
                    backdrop = view
                }
                wrapper.clipsToBounds = false
                backdrop.wantsLayer = true
                let shadow = NSShadow()
                shadow.shadowColor = NSColor.black.withAlphaComponent(0.22)
                shadow.shadowBlurRadius = 14
                shadow.shadowOffset = NSSize(width: 0, height: -2)
                backdrop.shadow = shadow
                existingRim?.removeFromSuperview()
            } else {
                existingBackdrop?.removeFromSuperview()
                existingRim?.removeFromSuperview()
            }
        } else {
            existingBackdrop?.removeFromSuperview()
            glass.cornerRadius = floating ? cornerRadius : 0
            if floating {
                wrapper.clipsToBounds = false
                if existingShadow == nil {
                    let shadowView = SidebarShadowView()
                    shadowView.identifier = shadowID
                    shadowView.translatesAutoresizingMaskIntoConstraints = false
                    wrapper.addSubview(shadowView, positioned: .below, relativeTo: glass)
                    NSLayoutConstraint.activate([
                        shadowView.leadingAnchor.constraint(equalTo: glass.leadingAnchor),
                        shadowView.trailingAnchor.constraint(equalTo: glass.trailingAnchor),
                        shadowView.topAnchor.constraint(equalTo: glass.topAnchor),
                        shadowView.bottomAnchor.constraint(equalTo: glass.bottomAnchor),
                    ])
                }
                if let rim = existingRim as? SidebarRimView {
                    rim.updateRimColor()
                } else {
                    let rim = SidebarRimView()
                    rim.identifier = rimID
                    rim.translatesAutoresizingMaskIntoConstraints = false
                    wrapper.addSubview(rim, positioned: .above, relativeTo: glass)
                    NSLayoutConstraint.activate([
                        rim.leadingAnchor.constraint(equalTo: glass.leadingAnchor),
                        rim.trailingAnchor.constraint(equalTo: glass.trailingAnchor),
                        rim.topAnchor.constraint(equalTo: glass.topAnchor),
                        rim.bottomAnchor.constraint(equalTo: glass.bottomAnchor),
                    ])
                }
            } else {
                existingShadow?.removeFromSuperview()
                existingRim?.removeFromSuperview()
            }
        }

        // Hide the straight full-height divider and shadow strip along the pane's inner edge while floating.
        let edge = isTrailing ? wrapper.frame.minX : wrapper.frame.maxX
        for sibling in split.subviews where sibling !== wrapper {
            let name = NSStringFromClass(type(of: sibling))
            guard (name.contains("Divider") || name.contains("Shadow")),
                  abs(sibling.frame.minX - edge) <= 4 || abs(sibling.frame.maxX - edge) <= 4 else { continue }
            sibling.alphaValue = floating ? 0 : 1
        }
        return outerEdgeSet
    }

    private static func findPane(behavior: NSSplitViewItem.Behavior, in root: NSView) -> Pane? {
        if let split = root as? NSSplitView,
           let controller = split.delegate as? NSSplitViewController,
           let item = controller.splitViewItems.first(where: { $0.behavior == behavior }) {
            var current: NSView? = item.viewController.view
            while let view = current, view !== split {
                if let glass = view as? NSGlassEffectView, let wrapper = glass.superview {
                    return Pane(glass: glass, wrapper: wrapper, split: split, isCollapsed: item.isCollapsed)
                }
                current = view.superview
            }
        }
        for subview in root.subviews {
            if let found = findPane(behavior: behavior, in: subview) { return found }
        }
        return nil
    }
}

/// The editor's chrome colour behind a sidebar or inspector column, so the
/// columns and the toolbar read as one flat surface under Reduce Transparency
/// or Increase Contrast. Otherwise macOS's own sidebar glass shows over the
/// window background.
struct LibrarySidebarSurface: ViewModifier {
    @FloatingGlassChrome private var floatingChrome

    @ViewBuilder
    func body(content: Content) -> some View {
        if floatingChrome {
            content.scrollEdgeEffectStyle(.soft, for: .all)
        } else {
            content
                .scrollContentBackground(.hidden)
                .background {
                    WorkspaceChrome.background.ignoresSafeArea(.container)
                }
        }
    }
}

/// The browser's ground: the editor's workspace behind the grid and
/// the empty pages when the floating glass layout is off; otherwise
/// `LibraryWindowSurface` extends the ground under the whole window.
private struct LibraryBrowserSurface: ViewModifier {
    let showsWorkspace: Bool
    @FloatingGlassChrome private var floatingChrome

    @ViewBuilder
    func body(content: Content) -> some View {
        if showsWorkspace && !floatingChrome {
            content.background { AnnotationEditorWorkspaceBackground().allowsHitTesting(false) }
        } else {
            content
        }
    }
}

/// Straight hairlines between the browser and the sidebar and inspector. The
/// columns share one chrome colour, so in the list nothing else divides them.
/// They stay below the toolbar, which runs unbroken across the window.
/// From 27.2 the split view draws its own dividers there (on 27.0.1 they're
/// clear), so these step aside rather than double them.
private struct LibraryColumnSeparators: ViewModifier {
    let leading: Bool
    let trailing: Bool
    @Environment(\.displayScale) private var displayScale
    @FloatingGlassChrome private var floatingChrome

    @ViewBuilder
    func body(content: Content) -> some View {
        // ponytail: 27.1 unchecked (only 27.0.1 and 27.2 seen); move the
        // cut-off if 27.1 shows doubled or missing lines.
        if #available(macOS 27.2, *) {
            content
        } else {
            content
                .overlay(alignment: .leading) { if leading && !floatingChrome { line } }
                .overlay(alignment: .trailing) { if trailing && !floatingChrome { line } }
        }
    }

    private var line: some View {
        Rectangle()
            .fill(Color(nsColor: .separatorColor))
            .frame(width: 1 / displayScale)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }
}

/// The system's line under the toolbar, the one the editor shows. With the
/// toolbar background visible it runs over the browser and inspector; a hard
/// top scroll edge turns it on over the sidebar too. Floating chrome hides
/// the toolbar bar and floats the sidebar, so it leaves the scroll edge soft.
private struct LibraryToolbarSeparator: ViewModifier {
    @FloatingGlassChrome private var floatingChrome

    @ViewBuilder
    func body(content: Content) -> some View {
        if floatingChrome {
            content
        } else {
            content.scrollEdgeEffectStyle(.hard, for: .top)
        }
    }
}

/// Extends the App Windows background under the floating sidebars.
/// Reduce Transparency and Increase Contrast use opaque chrome.
private struct LibraryWindowSurface: ViewModifier {
    @FloatingGlassChrome private var floatingChrome

    @ViewBuilder
    func body(content: Content) -> some View {
        if floatingChrome {
            content
                .environment(\.overGlassPicture, WindowAppearanceStore.shared.background(for: .app).needsTextBacking)
                .background { AnnotationEditorWorkspaceBackground().ignoresSafeArea() }
        } else {
            content
                .background { WorkspaceChrome.background.ignoresSafeArea() }
                .toolbarBackgroundVisibility(.visible, for: .windowToolbar)
        }
    }
}

struct LibrarySecondaryBarSurface: ViewModifier {
    @FloatingGlassChrome private var floatingChrome

    @ViewBuilder
    func body(content: Content) -> some View {
        if floatingChrome {
            content
        } else {
            content
                .background(.bar)
                .overlay(alignment: .bottom) { Divider() }
        }
    }
}

enum CaptureLibrarySidebarSelection: Hashable {
    case kind(CaptureLibraryFilter)
    case cloud
    case files
    case received
    case comments
    case likes
    case clipboard
    case snippets
    case saved
    case dropZone
    case tag(String)

    var layoutStorageKey: String {
        switch self {
        case .kind(let filter): "kind.\(filter.rawValue)"
        case .cloud: "cloud"
        case .files: "files"
        case .received: "received"
        case .comments: "comments"
        case .likes: "likes"
        case .clipboard: "clipboard"
        case .snippets: "snippets"
        case .saved: "saved"
        case .dropZone: "dropZone"
        case .tag(let tag): "tag.\(tag)"
        }
    }

    /// The page the Library shows.
    static var current: Self? {
        let model = CaptureLibraryModel.shared, cloud = CloudLibraryModel.shared, clipboard = ClipboardHistoryModel.shared
        if DropZoneLibraryModel.shared.isShown { return .dropZone }
        if LibrarySavedModel.shared.isShown { return .saved }
        if clipboard.isShown { return clipboard.showsSnippets ? .snippets : .clipboard }
        if CommentsLibraryModel.shared.isShown { return .comments }
        if LikesLibraryModel.shared.isShown { return .likes }
        if cloud.isShown { return cloud.showsReceived ? .received : cloud.showsFiles ? .files : .cloud }
        if let tag = model.tagFilter { return .tag(tag) }
        return model.filter.map { .kind($0) }
    }

    /// Shows a page, as a click on its sidebar row does; the command palette's Go to too.
    static func show(_ selection: Self?) {
        if selection == .cloud && !CloudUploader.shared.isConfigured {
            SettingsWindowController.show(tab: .cloud)
            return
        }
        guard selection != current else { return }
        let model = CaptureLibraryModel.shared, cloud = CloudLibraryModel.shared, clipboard = ClipboardHistoryModel.shared
        if QuickLookPreviewPresenter.followsLibrary { QuickLookPreviewPresenter.dismiss() }
        cloud.cancelPreview()
        cloud.isShown = selection == .cloud || selection == .files || selection == .received
        cloud.showsFiles = selection == .files
        cloud.showsReceived = selection == .received
        CommentsLibraryModel.shared.setShown(selection == .comments)
        LikesLibraryModel.shared.setShown(selection == .likes)
        clipboard.librarySelectionIDs = []
        clipboard.isShown = selection == .clipboard || selection == .snippets
        clipboard.showsSnippets = selection == .snippets
        LibrarySavedModel.shared.isShown = selection == .saved
        DropZoneLibraryModel.shared.isShown = selection == .dropZone
        switch selection {
        case .saved:
            // Every saved capture, whatever kind or tag the captures page was on.
            model.selection = []
            clipboard.librarySelection = nil
            model.tagFilter = nil
            model.filter = .all
        case .dropZone, .cloud, .files, .received, .comments, .likes, .clipboard, .snippets:
            // The toolbar's capture actions mustn't act on captures out of sight.
            model.selection = []
        case .tag(let tag):
            model.filter = .all
            model.tagFilter = tag
        case .kind(let filter):
            model.tagFilter = nil
            model.filter = filter
        case nil:
            model.tagFilter = nil
            model.filter = nil
        }
    }
}

/// A sidebar row's count, shown only above zero: "Recordings 0" said nothing a missing number doesn't (Fable #10).
private struct SidebarCount: View {
    let value: Int
    init(_ value: Int) { self.value = value }

    var body: some View {
        if value > 0 {
            Text(value, format: .number)
                .foregroundStyle(.secondary)
                .font(.caption.monospacedDigit())
        }
    }
}

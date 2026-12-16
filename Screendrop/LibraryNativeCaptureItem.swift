import AppKit
import Observation
import SwiftUI

/// The collection's items, SwiftUI-hosted or native: what `LibraryCollectionView` presses, asks where the title is,
/// and empties when a cell scrolls away.
protocol LibraryCellItem: NSCollectionViewItem {
    var isPressed: Bool { get set }
    func titleContains(_ windowPoint: NSPoint) -> Bool
    func clearContent()
}

extension LibraryNativeCardStyle {
    /// The card style `LibraryCardSurface` would draw in this environment, with its theme chosen as `CurrentTheme` does.
    init(environment: EnvironmentValues) {
        let dark = environment.colorScheme == .dark
        let theme: AppTheme
        if environment.forcesGlassTheme {
            theme = AppTheme.named(dark ? AppTheme.glassDark.id : AppTheme.glassLight.id, dark: dark)
        } else if let id = environment.appearanceThemeID {
            theme = AppTheme.named(id, dark: dark)
        } else {
            let store = WindowAppearanceStore.shared
            theme = AppTheme.current(for: environment.backgroundDestination, preferences: store.preferences, systemIsDark: store.systemIsDark)
        }
        self.init(theme: theme, dark: dark, increasedContrast: environment.colorSchemeContrast == .increased,
                  reduceTransparency: environment.accessibilityReduceTransparency,
                  reduceMotion: environment.accessibilityReduceMotion)
    }
}

/// A capture's grid card, drawn natively (`LibraryCaptureCardView`). Only a capture being renamed, and a recording's
/// Agent Prompt circle, host a small SwiftUI view inside it.
final class LibraryNativeCaptureItem: NSCollectionViewItem, LibraryCellItem {
    static let identifier = NSUserInterfaceItemIdentifier("NativeCaptureCard")

    private var card: LibraryCaptureCardView { view as! LibraryCaptureCardView }
    private(set) var capture: CaptureLibraryItem?
    private var style: LibraryNativeCardStyle?
    private var size: CGSize?
    private var select: () -> Void = {}
    private var loadTask: Task<Void, Never>?
    /// The thumbnail asked for last: capture, size and crop, as `CaptureLibraryThumbnail` names it.
    private var request: String?
    /// Bumped to drop the observation of an earlier capture.
    private var generation = 0
    /// Notifies the hosting card whenever a small hosted SwiftUI accessory (e.g. Agent Prompt "Copied" pill)
    /// changes its intrinsic width so the card re-runs caption layout instead of clipping it.
    private final class IntrinsicSizeHostingView<Content: View>: NSHostingView<Content> {
        var onIntrinsicSizeChange: (() -> Void)?
        override func invalidateIntrinsicContentSize() {
            super.invalidateIntrinsicContentSize()
            onIntrinsicSizeChange?()
        }
    }

    private var agentHost: IntrinsicSizeHostingView<AnyView>?
    private var renameHost: NSHostingView<CaptureNameField>?
    private var renamingItemID: String?

    override func loadView() {
        let card = LibraryCaptureCardView(style: LibraryNativeCardStyle(theme: .classicLight, dark: false),
                                          memory: CaptureLibraryThumbnails.shared.memory)
        card.onThumbnailSizeChange = { [weak self] in self?.loadThumbnail() }
        card.accessibilityPress = { [weak self] in
            self?.select()
            return true
        }
        view = card
    }

    var isPressed = false { didSet { if isPressed != oldValue { card.isPressed = isPressed } } }

    override var isSelected: Bool {
        didSet {
            guard isSelected != oldValue else { return }
            card.isSelected = isSelected
            card.setAccessibilitySelected(isSelected)
        }
    }

    func titleContains(_ windowPoint: NSPoint) -> Bool {
        card.titleFrame.contains(card.convert(windowPoint, from: nil))
    }

    func configure(_ capture: CaptureLibraryItem, style: LibraryNativeCardStyle, size: CGSize?, select: @escaping () -> Void) {
        if self.capture?.id != capture.id {
            loadTask?.cancel()
            loadTask = nil
            request = nil
            card.thumbnail = nil
        }
        self.capture = capture
        self.style = style
        self.size = size
        self.select = select
        render()
        loadThumbnail()
    }

    func restyle(_ style: LibraryNativeCardStyle) {
        guard capture != nil, style != self.style else { return }
        self.style = style
        render()
    }

    func clearContent() {
        generation += 1
        loadTask?.cancel()
        loadTask = nil
        request = nil
        capture = nil
        isPressed = false
        agentHost = nil
        renameHost = nil
        card.resetForReuse()
        card.setAccessibilityLabel(nil)
        card.setAccessibilityCustomActions([])
    }

    override func prepareForReuse() {
        super.prepareForReuse()
        clearContent()
    }

    /// The card as it looks, for a drag: `cacheDisplay` would miss its layers.
    override var draggingImageComponents: [NSDraggingImageComponent] {
        let component = NSDraggingImageComponent(key: .icon)
        component.contents = card.snapshot()
        component.frame = card.bounds
        return [component]
    }

    // MARK: Drawing

    /// Shows the capture as the models describe it now, and again whenever what it read changes.
    private func render() {
        guard let capture, let style else { return }
        generation += 1
        let current = generation
        let state = withObservationTracking {
            (content: Self.content(for: capture), renaming: LibraryCaptureCell.isRenaming(capture),
             spoken: LibraryCaptureCell.spokenLabel(for: capture), actions: accessibilityActions(for: capture))
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, generation == current else { return }
                render()
            }
        }
        let content = state.content
        card.onSave = { CaptureLibraryModel.shared.toggleSaved(capture) }
        card.onCloud = { LibraryCaptureCell.cloudAction(for: capture) }
        setAgentMark(for: capture)
        setRenameField(state.renaming ? capture : nil)
        card.configure(content, style: style, size: size)
        card.setAccessibilityElement(!state.renaming)
        card.setAccessibilityRole(.group)
        card.setAccessibilityLabel(state.spoken)
        card.setAccessibilitySelected(isSelected)
        card.setAccessibilityCustomActions(state.actions)
    }

    static func content(for capture: CaptureLibraryItem) -> LibraryNativeCardContent {
        let model = CaptureLibraryModel.shared
        let upload = CloudLibraryModel.shared.upload(for: capture.cloudURL)
        let marks = LibraryCardMarks(captureLink: capture.cloudURL, upload: upload, tall: capture.isTall,
                                     recordingLength: capture.isVideo ? capture.durationText : nil)
        let caption: LibraryNativeCardContent.Caption = model.searchHits[capture.id].map { hit in
            .searchHit(hit.compact.runs.map { LibraryNativeCardRun(text: $0.text, marked: $0.marked) })
        } ?? .date(full: CaptureLibraryItem.dateTitle(capture.createdAt),
                   short: capture.createdAt.formatted(date: .omitted, time: .shortened))
        let bundleID = capture.source?.bundleIdentifier
        let icon = ClipboardHistoryModel.shared.libraryCardIcon(bundleID)
        return LibraryNativeCardContent(
            title: capture.gridTitle, caption: caption,
            sourceIcon: icon?.image, sourceIconKey: bundleID ?? "", sourceIconRinged: icon?.ringed ?? false,
            hasDraft: capture.hasDraft, isSaved: capture.isSaved, saveEnabled: !model.isBusy,
            cloud: marks.cloud, cloudEnabled: capture.cloudURL != nil || CloudUploader.shared.isConfigured,
            marks: marks,
            expiry: upload?.expiresAt.map { (CloudUploadText.expiryShort($0), CloudUploadText.expiryDate($0)) },
            placeholderSymbol: capture.isVideo ? "video" : "photo",
            showsTopOfTall: capture.isTall)
    }

    private func accessibilityActions(for capture: CaptureLibraryItem) -> [NSAccessibilityCustomAction] {
        LibraryCaptureCell.accessibilityActions(for: capture, select: { [weak self] in self?.select() }).map { action in
            NSAccessibilityCustomAction(name: action.name) { action.perform(); return true }
        }
    }

    /// A recording's Agent Prompt circle: SwiftUI, for its export ring, its "Copied" and Rex's agents under it.
    private func setAgentMark(for capture: CaptureLibraryItem) {
        guard capture.session != nil else {
            agentHost = nil
            card.titleAccessory = nil
            return
        }
        let mark = AnyView(AgentPromptCardMark(item: capture, size: 16).id(capture.id).fixedSize().libraryRaisedIcon())
        if let agentHost { agentHost.rootView = mark }
        else {
            let host = IntrinsicSizeHostingView(rootView: mark)
            host.sizingOptions = [.intrinsicContentSize]
            host.onIntrinsicSizeChange = { [weak self] in
                guard let self, self.isViewLoaded else { return }
                self.card.needsLayout = true
            }
            agentHost = host
        }
        card.titleAccessory = agentHost
    }

    private func setRenameField(_ capture: CaptureLibraryItem?) {
        guard let capture else {
            renameHost = nil
            renamingItemID = nil
            card.renameField = nil
            return
        }
        guard renameHost == nil || renamingItemID != capture.id else { return }
        let host = NSHostingView(rootView: CaptureNameField(id: capture.id, location: .card, font: DS.TypeScale.cardTitle,
                                                            placeholder: capture.gridTitle))
        host.sizingOptions = []
        renameHost = host
        renamingItemID = capture.id
        card.renameField = host
    }

    // MARK: Thumbnail

    /// Shows a thumbnail still in memory at once, then asks the cache, which also answers a newer picture after an edit.
    private func loadThumbnail() {
        guard let capture, let bucket = card.thumbnailBucket else { return }
        let top = capture.isTall
        let request = "\(capture.thumbnailKey):\(bucket):\(top)"
        guard request != self.request else { return }
        self.request = request
        loadTask?.cancel()
        if let hit = CaptureLibraryThumbnails.shared.memory.image(request: request) { card.thumbnail = hit }
        loadTask = Task { [weak self] in
            let result = await CaptureLibraryThumbnails.shared.image(for: capture, maxPixelSize: bucket, topOfTall: top, request: request)
            guard !Task.isCancelled, let self, self.request == request else { return }
            card.thumbnail = result
        }
    }
}

/// What a capture's card does and says, shared by the native grid card and the SwiftUI list row.
enum LibraryCaptureCell {
    static func isRenaming(_ item: CaptureLibraryItem) -> Bool {
        let session = CaptureLibraryModel.shared.renameSession
        return session?.id == item.id && session?.location == .card
    }

    static func cloudAction(for item: CaptureLibraryItem) {
        let model = CaptureLibraryModel.shared
        model.selection = [item.id]
        if item.cloudURL != nil { model.copyLink(item) }
        else { model.pendingCloudUpload = item }
    }

    static func act(_ action: CaptureLibraryAction, on item: CaptureLibraryItem, select: () -> Void) {
        let model = CaptureLibraryModel.shared
        let followed = QuickLookPreviewPresenter.followsLibrary && model.selection != [item.id]
        select()
        model.selection = [item.id]
        // An open Quick Look has already followed the selection; .preview would toggle it closed.
        if action == .preview, followed { return }
        model.perform(action)
    }

    struct Action {
        let name: String
        let perform: () -> Void
    }

    /// VoiceOver's actions on a capture's card.
    static func accessibilityActions(for item: CaptureLibraryItem, select: @escaping () -> Void) -> [Action] {
        let model = CaptureLibraryModel.shared
        var actions = [Action(name: "Open") { act(.edit, on: item, select: select) },
                       Action(name: "Quick Look") { act(.preview, on: item, select: select) }]
        if !model.isBusy {
            actions.append(Action(name: LibrarySaveStar.title(isSaved: item.isSaved)) { model.toggleSaved(item) })
        }
        actions.append(Action(name: "Rename") { model.beginRename(item, at: .card) })
        if item.cloudURL != nil {
            actions.append(Action(name: "Copy Cloud Link") { model.copyLink(item) })
        } else if CloudUploader.shared.isConfigured {
            actions.append(Action(name: "Share to Cloud") { model.pendingCloudUpload = item })
        }
        if let state = AgentPromptIndex.shared.state(for: item) {
            actions.append(Action(name: state.accessibilityAction) { model.useAgentPrompt(item) })
        }
        return actions
    }

    static func spokenLabel(for item: CaptureLibraryItem) -> String {
        let upload = CloudLibraryModel.shared.upload(for: item.cloudURL)
        var parts: [String] = [item.gridTitle, item.kindTitle, item.dateTitle]
        if item.isVideo { parts.append(item.durationText) }
        if item.hasDraft { parts.append("unsaved draft") }
        else if item.hasEdits { parts.append("edited") }
        if item.cloudURL != nil { parts.append("shared") }
        if let upload {
            if let c = CloudUploadText.comments(upload.commentCount) { parts.append(c) }
            if let l = CloudUploadText.likes(upload.likeCount) { parts.append(l) }
            if upload.encrypted == true { parts.append("encrypted") }
            if upload.hasPassword == true { parts.append("password protected") }
            if let exp = CloudUploadText.expiry(upload.expiresAt) { parts.append(exp) }
        }
        if !item.tags.isEmpty { parts.append("tags: \(item.tags.joined(separator: ", "))") }
        if let hit = CaptureLibraryModel.shared.searchHits[item.id] { parts.append(hit.runs.map(\.text).joined()) }
        return parts.joined(separator: ", ") + agentPromptDescription(item)
    }

    static func agentPromptDescription(_ item: CaptureLibraryItem) -> String {
        if let export = CaptureLibraryModel.shared.agentPromptExport, export.id == item.id {
            return ", exporting bug report, \(Int((export.progress * 100).rounded())) percent"
        }
        return AgentPromptIndex.shared.state(for: item).map { ", " + $0.accessibilityDescription } ?? ""
    }
}

import AppKit
import Carbon.HIToolbox
import SwiftUI

/// What the popup is showing: its search, mode, type filter and selected entry.
@MainActor
@Observable
final class ClipboardPopupState {
    var isPresented = false
    var query = ""
    var mode: ClipboardPopupMode = .clipboard
    var filter: ClipboardFilter = .all
    var selection: ClipboardEntry.ID?
    var launcherSelection: LauncherRowID?

    var presentationGate: ClipboardPopupPresentationGate {
        ClipboardPopupPresentationGate(isPresented: isPresented)
    }

    var sections: [ClipboardList.Section] {
        ClipboardHistoryModel.shared.popupSections(filter: filter, query: query)
    }

    var visibleEntries: [ClipboardEntry] { sections.flatMap(\.entries) }

    var selected: ClipboardEntry? {
        let entries = visibleEntries
        return entries.first { $0.id == selection } ?? entries.first
    }

    var launcherSections: [LauncherSection] {
        launcherSections(includeWindowCommands: ScreendropPreferences.windowManagementEnabled)
    }

    func launcherSections(includeWindowCommands: Bool) -> [LauncherSection] {
        ClipboardLauncherModel.shared.sections(query: query, includeWindowCommands: includeWindowCommands)
    }

    var visibleLauncherRows: [LauncherRow] { launcherSections.flatMap(\.rows) }

    var selectedLauncherRow: LauncherRow? {
        let rows = visibleLauncherRows
        return rows.first { $0.id == launcherSelection } ?? rows.first
    }

    func reset(mode: ClipboardPopupMode = .clipboard) {
        query = ""
        self.mode = mode
        filter = .all
        selection = nil
        launcherSelection = nil
    }

    /// Toggles Clipboard ↔ Apps while keeping whatever is typed in the shared search field.
    func setMode(_ next: ClipboardPopupMode) {
        guard next != mode else { return }
        mode = next
        selection = nil
        launcherSelection = nil
    }

    func move(by offset: Int) {
        let entries = visibleEntries
        guard !entries.isEmpty else { return }
        let current = entries.firstIndex { $0.id == selected?.id } ?? 0
        selection = entries[min(max(current + offset, 0), entries.count - 1)].id
    }

    func moveLauncher(by offset: Int) {
        if let next = LauncherList.movedSelection(from: launcherSelection, by: offset, in: visibleLauncherRows) {
            launcherSelection = next
        }
    }
}

/// The clipboard popup on its shortcut: a panel that takes the keyboard
/// without bringing Sukusho forward, so the app in front stays the paste target.
@MainActor
final class ClipboardPopupPresenter {
    static let shared = ClipboardPopupPresenter()
    static let size = CGSize(width: 800, height: 520)

    let state = ClipboardPopupState()
    /// Where Paste goes: the app that was in front when the popup opened.
    private(set) var target: NSRunningApplication?
    /// Exact window captured before the popup became key, so Apps window commands never move a different window.
    private var capturedWindowTarget: CapturedWindowTarget?
    private var pendingOpenTask: Task<Void, Never>?
    private var openGeneration: UInt64 = 0
    private var panel: ClipboardPopupPanel?
    /// The popup's SwiftUI host, once it's in the panel. A new panel comes with an empty content view of its own,
    /// so `contentView == nil` never says the host is missing.
    private weak var hostedContent: NSView?
    private var keyMonitor: Any?
    private var confirmingDeletion = false

    private init() {}

    var isVisible: Bool { panel?.isVisible == true }
    func toggle() {
        (isVisible || pendingOpenTask != nil) ? close() : show()
    }

    func show() {
        if isVisible {
            present(capturedWindow: capturedWindowTarget)
            return
        }
        let front = NSWorkspace.shared.frontmostApplication
        target = front
        pendingOpenTask?.cancel()
        openGeneration &+= 1
        let gen = openGeneration
        // When Window Management is off, open synchronously with zero AX work.
        guard ScreendropPreferences.windowManagementEnabled else {
            pendingOpenTask = nil
            present(capturedWindow: nil)
            return
        }
        // Finish the bounded off-main external window capture BEFORE making the popup key.
        pendingOpenTask = Task { [weak self] in
            let captured = await WindowManager.shared.captureTargetBeforePopup(for: front)
            guard let self, !Task.isCancelled, self.openGeneration == gen else { return }
            self.pendingOpenTask = nil
            // If foreground focus switched while the off-main lookup was in flight, open without a
            // window target so Apps never moves a window from the app that lost focus.
            let currentFront = NSWorkspace.shared.frontmostApplication
            let sameApp = WindowCaptureFocusCheck.accept(
                capturedPID: front?.processIdentifier,
                currentFrontPID: currentFront?.processIdentifier
            )
            if !sameApp { self.target = currentFront }
            self.present(capturedWindow: sameApp ? captured : .unavailable)
        }
    }

    private func present(capturedWindow: CapturedWindowTarget?) {
        // The Color Picker's overlay would sit over the popup and keep the keys.
        ScreenColorPickerPresenter.shared.finish()
        let panel = panel ?? makePanel()
        self.panel = panel
        // Keep the panel and its NSHostingView warm across opens so SwiftUI reuses its AttributeGraph;
        // pixel-heavy content (backdrop Hold, row thumbnails, preview image) is gated on `state.isPresented`.
        if hostedContent == nil || panel.contentView !== hostedContent { installContent(in: panel) }
        panel.onResign = { [weak self] in
            guard let self, !confirmingDeletion else { return }
            close()
        }
        capturedWindowTarget = capturedWindow
        let initialMode = ClipboardPopupMode.initial(launcherEnabled: ScreendropPreferences.clipboardLauncherEnabled)
        state.reset(mode: initialMode)
        state.isPresented = true
        ClipboardHistoryModel.shared.popupWillOpen()
        if initialMode == .apps {
            ClipboardLauncherModel.shared.modeDidActivate(.apps)
        }
        let mouse = NSEvent.mouseLocation
        let screen = NSScreen.screens.first { NSMouseInRect(mouse, $0.frame, false) } ?? NSScreen.main
        if let visible = screen?.visibleFrame {
            // A little above the middle, where Spotlight and launchers open.
            panel.setFrameOrigin(NSPoint(x: visible.midX - Self.size.width / 2,
                                         y: visible.minY + visible.height * 0.62 - Self.size.height / 2))
        }
        panel.makeKeyAndOrderFront(nil)
        installKeyMonitor()
        // SwiftUI may request search focus before AppKit makes the panel key.
        // Try again after the first layout if the field is still being created.
        focusSearchField()
        DispatchQueue.main.async { [weak self] in self?.focusSearchField() }
    }

    /// Makes the popup's search field the first responder, unless it already is.
    private func focusSearchField() {
        guard let panel, panel.isKeyWindow, let field = Self.searchField(in: panel.contentView) else { return }
        if let editor = field.currentEditor(), panel.firstResponder === editor { return }
        panel.makeFirstResponder(field)
    }

    private static func searchField(in view: NSView?) -> NSTextField? {
        guard let view else { return nil }
        if let field = view as? NSTextField, field.isEditable { return field }
        return view.subviews.lazy.compactMap { searchField(in: $0) }.first
    }

    func close() {
        openGeneration &+= 1
        pendingOpenTask?.cancel()
        pendingOpenTask = nil
        if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
        keyMonitor = nil
        target = nil
        capturedWindowTarget = nil
        confirmingDeletion = false
        panel?.onResign = nil
        if let panel, let sheet = panel.attachedSheet {
            panel.endSheet(sheet, returnCode: .alertFirstButtonReturn)
        }
        // Keep the NSHostingView attached so reopening avoids rebuilding SwiftUI's AttributeGraph,
        // while clearing `state.isPresented` and flushing layout after `orderOut` so the wallpaper
        // backdrop Hold, row thumbnails, detail preview, and launcher icons drop immediately.
        state.isPresented = false
        state.reset()
        panel?.makeFirstResponder(nil)
        panel?.orderOut(nil)
        panel?.contentView?.layoutSubtreeIfNeeded()
        ClipboardLauncherModel.shared.popupClosed()
        if AppActivationPolicy.isIdle {
            AppActivationPolicy.scheduleIdleTrim()
        }
    }

    func toggleMode() {
        guard ScreendropPreferences.clipboardLauncherEnabled else { return }
        let next = state.mode.toggled(launcherEnabled: true)
        state.setMode(next)
        ClipboardLauncherModel.shared.modeDidActivate(next)
        focusSearchField()
    }

    /// From the launcher's Clipboard History and Snippets rows: the clipboard, from a clean search.
    private func showClipboard(_ filter: ClipboardFilter) {
        state.query = ""
        state.setMode(.clipboard)
        state.filter = filter
        ClipboardLauncherModel.shared.modeDidActivate(.clipboard)
        focusSearchField()
    }

    private func perform(_ command: LauncherCommand) {
        switch command {
        case .clipboardHistory: showClipboard(.all)
        case .snippets: showClipboard(.snippets)
        case .newSnippet:
            close()
            CaptureLibraryModel.shared.show()
            CaptureLibrarySidebarSelection.show(.snippets)
            Task { await ClipboardHistoryModel.shared.newSnippet() }
        }
    }

    /// The answer onto the clipboard, and with `paste` into the app the popup opened over.
    private func deliver(_ calculation: LauncherCalculation, paste: Bool) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(calculation.plain, forType: .string)
        guard paste else { return close() }
        let target = target
        Task { await ClipboardHistoryModel.shared.pasteClipboard(into: target) { close() } }
    }

    func performLauncherRow(_ row: LauncherRow?, secondary: Bool = false) {
        guard let row else { return }
        switch row.kind {
        case .calculation: break
        case .app, .folder, .windowCommand, .command, .snippet:
            if !secondary { ClipboardLauncherModel.shared.recordUse(of: row.path) }
        }
        switch row.kind {
        case .command(let command):
            guard !secondary else { return }
            perform(command)
        case .snippet:
            deliver(ClipboardHistoryModel.shared.entry(row.path), as: secondary ? .copy : .paste)
        case .calculation(let calculation):
            deliver(calculation, paste: secondary)
        case .app:
            close()
            ClipboardLauncherModel.shared.openApp(at: row.path, revealInFinder: secondary)
        case .folder:
            if secondary {
                ClipboardLauncherModel.shared.copyPath(row.path)
            } else {
                close()
                ClipboardLauncherModel.shared.openFolder(at: row.path)
            }
        case .windowCommand(let action):
            guard !secondary else { return }
            let sessionID = openGeneration
            let captured = capturedWindowTarget ?? .unavailable
            WindowManager.shared.perform(
                action,
                on: captured,
                confirmClose: { [weak self] in
                    guard let self, self.openGeneration == sessionID, self.isVisible else { return false }
                    self.capturedWindowTarget = nil
                    self.close()
                    return true
                },
                onFailure: { [weak self] message in
                    guard let self, self.openGeneration == sessionID, self.isVisible else { return }
                    NSSound.beep()
                    ClipboardLauncherModel.shared.feedback.show(message)
                }
            )
        }
    }

    func toggleFavoriteLauncherRow(_ row: LauncherRow?) {
        guard let row, row.canBeFavorite else { return }
        let wasInFavorites = row.id.inFavorites
        let pinned = ClipboardLauncherModel.shared.toggleFavorite(row.path)
        state.launcherSelection = LauncherRowID(inFavorites: wasInFavorites && pinned, path: row.path)
    }

    func deliver(_ entry: ClipboardEntry?, as delivery: ClipboardHistoryModel.Delivery) {
        guard let entry else { return }
        if delivery == .pastePlain, entry.kind == .image { return deliver(entry, as: .copy) }
        let session = openGeneration
        ClipboardHistoryModel.shared.deliver(entry, as: delivery, to: target,
                                             isWanted: { [weak self] in self?.openGeneration == session }) { [weak self] in self?.close() }
    }

    private func confirmDelete(_ entry: ClipboardEntry) {
        guard let panel, !confirmingDeletion else { return }
        confirmingDeletion = true
        let session = openGeneration
        CaptureLibraryModel.shared.deleteSelection([.clip(entry)], in: panel) { [weak self] in
            guard let self, self.openGeneration == session else { return }
            self.confirmingDeletion = false
            self.focusSearchField()
        }
    }

    private func makePanel() -> ClipboardPopupPanel {
        let panel = ClipboardPopupPanel(size: Self.size)
        PreviewWindowCaptureExclusion.shared.registerPrivate(window: panel)
        return panel
    }

    private func installContent(in panel: ClipboardPopupPanel) {
        let hostingView = NSHostingView(rootView: ClipboardPopupView(state: state, presenter: self).windowAppearance(.app))
        hostingView.sizingOptions = []
        panel.contentView = hostingView
        hostedContent = hostingView
    }

    private func currentFocus() -> ClipboardPopupFocus {
        guard let panel else { return .other }
        let responder = panel.firstResponder
        if let field = Self.searchField(in: panel.contentView),
           responder === field || (field.currentEditor() != nil && responder === field.currentEditor()) {
            return .search
        }
        if responder == nil || responder === panel || responder === panel.contentView {
            return .other
        }
        return .control
    }

    /// Keys reach the popup while its search field has the focus.
    private func installKeyMonitor() {
        guard keyMonitor == nil else { return }
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, !confirmingDeletion, event.window === panel else { return event }
            if !ScreendropPreferences.clipboardLauncherEnabled {
                // Exact baseline path when the launcher option is off.
                guard handleClipboardKey(event) else {
                    focusSearchField()
                    return event
                }
                return nil
            }
            let flags = event.modifierFlags.intersection([.command, .control, .option, .shift])
            let focus = currentFocus()
            let hasMarkedText = (panel?.firstResponder as? NSTextView)?.hasMarkedText() ?? false
            let decision = ClipboardPopupKeyPolicy.decide(
                keyCode: Int(event.keyCode),
                hasShift: flags.contains(.shift),
                hasCommandOrControlOrOption: !flags.intersection([.command, .control, .option]).isEmpty,
                focus: focus,
                hasMarkedText: hasMarkedText
            )
            switch decision {
            case .toggleMode:
                toggleMode()
                return nil
            case .passThroughWithoutRefocus:
                return event
            case .handlePopupKey:
                let handled = state.mode == .apps ? handleAppsKey(event, flags: flags) : handleClipboardKey(event)
                if handled { return nil }
                if focus != .control { focusSearchField() }
                return event
            }
        }
    }

    private func handleClipboardKey(_ event: NSEvent) -> Bool {
        let flags = event.modifierFlags.intersection([.command, .control, .option, .shift])
        switch (Int(event.keyCode), flags) {
        case (kVK_UpArrow, []): state.move(by: -1)
        case (kVK_DownArrow, []): state.move(by: 1)
        case (kVK_Escape, []): close()
        case (kVK_Return, []), (kVK_ANSI_KeypadEnter, []): deliver(state.selected, as: .paste)
        case (kVK_Return, [.command]): deliver(state.selected, as: .copy)
        // ⇧⌘C: the clip as it was first copied, before it was optimized.
        case (kVK_ANSI_C, [.command, .shift]): deliver(state.selected.map(ClipboardHistoryModel.shared.original), as: .copy)
        case (kVK_Return, [.control, .command]): deliver(state.selected, as: .pastePlain)
        // ⌘. adds the star the row shows or takes it off: a capture's, for a capture or a copy of one.
        case (kVK_ANSI_Period, [.command]): if let entry = state.selected { ClipboardHistoryModel.shared.toggleSaved(entry) }
        // A ★ Saved capture is deleted in the Library, not here.
        case (kVK_ANSI_X, [.control]), (kVK_Delete, [.command]): if let entry = state.selected, !entry.isCaptureRow { confirmDelete(entry) }
        case (kVK_ANSI_K, [.command]): showActions()
        default:
            let digits = [kVK_ANSI_1, kVK_ANSI_2, kVK_ANSI_3, kVK_ANSI_4, kVK_ANSI_5,
                          kVK_ANSI_6, kVK_ANSI_7, kVK_ANSI_8, kVK_ANSI_9, kVK_ANSI_0]
            guard flags == [.command], let index = digits.firstIndex(of: Int(event.keyCode)) else { return false }
            let entries = ClipboardList.numberedEntries(state.sections)
            guard entries.indices.contains(index) else { return false }
            deliver(entries[index], as: .paste)
        }
        return true
    }

    private func handleAppsKey(_ event: NSEvent, flags: NSEvent.ModifierFlags) -> Bool {
        switch (Int(event.keyCode), flags) {
        case (kVK_UpArrow, []), (kVK_ANSI_P, [.control]): state.moveLauncher(by: -1)
        case (kVK_DownArrow, []), (kVK_ANSI_N, [.control]): state.moveLauncher(by: 1)
        case (kVK_Escape, []): close()
        case (kVK_Return, []), (kVK_ANSI_KeypadEnter, []): performLauncherRow(state.selectedLauncherRow, secondary: false)
        case (kVK_Return, [.command]), (kVK_ANSI_KeypadEnter, [.command]): performLauncherRow(state.selectedLauncherRow, secondary: true)
        case (kVK_ANSI_F, [.command, .shift]): toggleFavoriteLauncherRow(state.selectedLauncherRow)
        case (kVK_ANSI_K, [.command]): showLauncherActions()
        default: return false
        }
        return true
    }

    /// ⌘K: what can be done with the selected entry, with the keys that do it.
    func showActions() {
        guard let entry = state.selected, let view = panel?.contentView else { return }
        let model = ClipboardHistoryModel.shared
        let menu = NSMenu()
        addMenuItem(to: menu, "Paste to \(target?.localizedName ?? "App")", "\r") { [weak self] in self?.deliver(entry, as: .paste) }
        addMenuItem(to: menu, "Copy to Clipboard", "\r", .command) { [weak self] in self?.deliver(entry, as: .copy) }
        if entry.kind == .image, !entry.isCaptureRow {
            addMenuItem(to: menu, "Copy Original", "c", [.command, .shift]) { [weak self] in self?.deliver(model.original(entry), as: .copy) }
        }
        if entry.kind != .image {
            addMenuItem(to: menu, "Paste as Plain Text", "\r", [.control, .command]) { [weak self] in self?.deliver(entry, as: .pastePlain) }
        }
        menu.addItem(.separator())
        if let saving = ClipboardList.starToggle(of: entry) {
            addMenuItem(to: menu, LibrarySaveStar.title(isSaved: !saving), ".", .command) { model.toggleSaved(entry) }
        }
        if entry.canEditImage {
            addMenuItem(to: menu, "Open in Editor") { [weak self] in
                model.openInEditor(entry) { self?.close() }
            }
        }
        if entry.kind == .text { addMenuItem(to: menu, "Save as Snippet") { model.saveAsSnippet(entry) } }
        if !entry.isCaptureRow {
            menu.addItem(.separator())
            addMenuItem(to: menu, "Delete Entry…", "x", .control) { [weak self] in self?.confirmDelete(entry) }
        }
        popUpFooterMenu(menu, in: view)
    }

    func showLauncherActions(for targetRow: LauncherRow? = nil) {
        guard let row = targetRow ?? state.selectedLauncherRow, let view = panel?.contentView else { return }
        let menu = NSMenu()
        switch row.kind {
        case .app:
            addMenuItem(to: menu, "Open", "\r") { [weak self] in self?.performLauncherRow(row, secondary: false) }
            addMenuItem(to: menu, "Show in Finder", "\r", .command) { [weak self] in self?.performLauncherRow(row, secondary: true) }
        case .folder:
            addMenuItem(to: menu, "Open in Finder", "\r") { [weak self] in self?.performLauncherRow(row, secondary: false) }
            addMenuItem(to: menu, "Copy Path", "\r", .command) { [weak self] in self?.performLauncherRow(row, secondary: true) }
        case .windowCommand, .command:
            addMenuItem(to: menu, row.actionTitle(target: target), "\r") { [weak self] in self?.performLauncherRow(row, secondary: false) }
        case .snippet:
            addMenuItem(to: menu, row.actionTitle(target: target), "\r") { [weak self] in self?.performLauncherRow(row, secondary: false) }
            addMenuItem(to: menu, "Copy to Clipboard", "\r", .command) { [weak self] in self?.performLauncherRow(row, secondary: true) }
        case .calculation:
            addMenuItem(to: menu, row.actionTitle(target: target), "\r") { [weak self] in self?.performLauncherRow(row, secondary: false) }
            addMenuItem(to: menu, "Paste to \(target?.localizedName ?? "App")", "\r", .command) { [weak self] in
                self?.performLauncherRow(row, secondary: true)
            }
        }
        if row.canBeFavorite {
            menu.addItem(.separator())
            addMenuItem(to: menu, row.isFavorite ? "Remove from Favorites" : "Add to Favorites", "f", [.command, .shift]) { [weak self] in
                self?.toggleFavoriteLauncherRow(row)
            }
        }
        popUpFooterMenu(menu, in: view)
    }

    private func addMenuItem(to menu: NSMenu, _ title: String, _ key: String = "",
                             _ modifiers: NSEvent.ModifierFlags = [], _ run: @escaping () -> Void) {
        let item = NSMenuItem(title: title, action: #selector(ClipboardMenuAction.run), keyEquivalent: key)
        item.keyEquivalentModifierMask = modifiers
        let action = ClipboardMenuAction(run)
        item.target = action
        item.representedObject = action
        menu.addItem(item)
    }

    private func popUpFooterMenu(_ menu: NSMenu, in view: NSView) {
        // The point is the menu's top-left: put its bottom just above the 46 pt footer, its right edge
        // under the Actions button's, so it opens upward inside the popup.
        let top = 46 + 4 + menu.size.height
        let point = NSPoint(x: view.bounds.width - menu.size.width - 12,
                            y: view.isFlipped ? view.bounds.height - top : top)
        _ = menu.popUp(positioning: nil, at: point, in: view)
    }
}

private extension LauncherRow {
    var canBeFavorite: Bool { if case .calculation = kind { false } else { true } }

    /// What Return does.
    func actionTitle(target: NSRunningApplication?) -> String {
        switch kind {
        case .app, .command: "Open"
        case .folder: "Open in Finder"
        case .windowCommand: "Run"
        case .snippet: "Paste to \(target?.localizedName ?? "App")"
        case .calculation: "Copy Answer"
        }
    }
}

/// Runs a closure for an NSMenuItem.
final class ClipboardMenuAction: NSObject {
    private let action: () -> Void
    init(_ action: @escaping () -> Void) { self.action = action }
    @objc func run() { action() }
}

/// Borderless and non-activating, yet able to hold the keyboard for the search field.
final class ClipboardPopupPanel: NSPanel {
    var onResign: (() -> Void)?

    init(size: CGSize) {
        super.init(contentRect: NSRect(origin: .zero, size: size),
                   styleMask: [.borderless, .nonactivatingPanel, .fullSizeContentView],
                   backing: .buffered, defer: false)
        isFloatingPanel = true
        level = .floating
        hidesOnDeactivate = false
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient, .ignoresCycle]
        backgroundColor = .clear
        isOpaque = false
        hasShadow = true
        isMovableByWindowBackground = true
        animationBehavior = .utilityWindow
    }

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    /// A click in another app, or another Sukusho window, closes it, as a menu would.
    override func resignKey() {
        super.resignKey()
        onResign?()
    }
}

struct ClipboardPopupView: View {
    @Bindable var state: ClipboardPopupState
    let presenter: ClipboardPopupPresenter
    @State private var model = ClipboardHistoryModel.shared
    @State private var launcher = ClipboardLauncherModel.shared
    @AppStorage(ScreendropPreferences.clipboardLauncherEnabledKey) private var launcherEnabled = false
    @AppStorage(ScreendropPreferences.windowManagementEnabledKey) private var windowManagementEnabled = false
    @FocusState private var searchFocused: Bool
    @FloatingGlassChrome private var floatingChrome

    private var activeMode: ClipboardPopupMode {
        launcherEnabled ? state.mode : .clipboard
    }

    var body: some View {
        let gate = state.presentationGate
        let showClipboard = gate.showsClipboardContent(activeModeIsClipboard: activeMode == .clipboard)
        let showApps = gate.showsLauncherContent(activeModeIsApps: activeMode == .apps)
        let sections = showClipboard ? state.sections : []
        let selected = showClipboard ? state.selected : nil
        let transparent = floatingChrome && WindowAppearanceStore.shared.background(for: .app).style == .transparent
        VStack(spacing: 0) {
            header
            Divider()
            if showApps {
                launcherList
            } else if showClipboard {
                HStack(spacing: 0) {
                    list(sections, selected: selected).frame(width: 300)
                    Divider()
                    detail(selected)
                }
            } else {
                Color.clear
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            Divider()
            if showApps {
                launcherFooter
            } else {
                footer(selected)
            }
        }
        .frame(width: ClipboardPopupPresenter.size.width, height: ClipboardPopupPresenter.size.height)
        // `NSHostingView` over frosted/glass backgrounds claims mouse drags from
        // WindowServer's `isMovableByWindowBackground`, so place a background drag layer behind
        // the content; foreground controls, scroll views, and selectable text keep priority.
        .background {
            Color.clear
                .contentShape(RoundedRectangle(cornerRadius: 22))
                .gesture(WindowDragGesture())
        }
        // The material alone left text at 4:1 over a white picture in Dark, so it wears the floating glass's shade.
        .floatingGlassShade(in: RoundedRectangle(cornerRadius: 22), shown: !transparent && floatingChrome)
        // Under Reduce Transparency or Increase Contrast, the opaque chrome, not a material over the desktop.
        .background {
            if !transparent {
                RoundedRectangle(cornerRadius: 22)
                    .fill(floatingChrome ? AnyShapeStyle(.regularMaterial) : AnyShapeStyle(WorkspaceChrome.background))
            }
        }
        // Glass frosts its own picture, as the Library window does, not whatever lies behind the popup.
        // Gated on `isPresented` so closing the popup immediately drops its backdrop Hold.
        .background {
            if gate.showsBackdrop {
                AnnotationEditorWorkspaceBackground(compactPointSize: ClipboardPopupPresenter.size)
            }
        }
        .overlay(RoundedRectangle(cornerRadius: 22).strokeBorder(.white.opacity(0.18), lineWidth: 0.5))
        .clipShape(RoundedRectangle(cornerRadius: 22))
        .onAppear { if state.isPresented { searchFocused = true } }
        .onChange(of: state.isPresented) { _, presented in searchFocused = presented }
        .onChange(of: model.popupOpenings) { _, _ in if state.isPresented { searchFocused = true } }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(activeMode == .apps ? "Launcher" : "Clipboard history")
    }

    private var searchPlaceholder: String {
        if activeMode == .apps {
            return "Search apps and snippets, or type a sum…"
        }
        return state.filter == .snippets ? "Search snippets…" : "Search clipboard…"
    }

    private var header: some View {
        HStack(spacing: DS.Space.ml) {
            Image(systemName: "magnifyingglass").font(.system(size: 17)).foregroundStyle(.secondary)
            TextField(searchPlaceholder, text: $state.query)
                .textFieldStyle(.plain)
                .font(.system(size: 17))
                .focused($searchFocused)
                .onChange(of: state.query) { _, _ in
                    state.selection = nil
                    state.launcherSelection = nil
                }
            if activeMode == .clipboard {
                Button {
                    state.filter = state.filter == .saved ? .all : .saved
                } label: {
                    Label("Saved", systemImage: state.filter == .saved ? "star.fill" : "star")
                        .padding(.horizontal, DS.Space.ml).padding(.vertical, DS.Space.xs)
                        .background(state.filter == .saved ? AnyShapeStyle(.tint.opacity(0.2)) : AnyShapeStyle(.quaternary), in: Capsule())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(state.filter == .saved ? .isSelected : [])
                Menu {
                    ForEach(ClipboardFilter.types) { filter in
                        Toggle(isOn: Binding(get: { state.filter == filter }, set: { _ in state.filter = filter })) {
                            Label(filter.title, systemImage: filter.symbol)
                        }
                    }
                } label: {
                    Label(state.filter.typeMenuTitle, systemImage: "line.3.horizontal.decrease")
                }
                .menuStyle(.button)
                .buttonStyle(.bordered)
                .fixedSize()
                .onChange(of: state.filter) { _, _ in state.selection = nil }
            }
            if launcherEnabled {
                modeToggleButton
            }
        }
        .padding(.horizontal, DS.Space.xl)
        .frame(height: 52)
        .contentShape(Rectangle())
        .gesture(WindowDragGesture())
    }

    private var modeToggleButton: some View {
        let nextTitle = activeMode == .clipboard ? "Launcher" : "Clipboard"
        return Button {
            presenter.toggleMode()
        } label: {
            HStack(spacing: DS.Space.s) {
                Text(nextTitle).font(.system(size: 12.5))
                KeyCap("⇥")
            }
            .padding(.leading, DS.Space.ml)
            .padding(.trailing, DS.Space.xs)
            .padding(.vertical, 3)
            .background(.quaternary, in: Capsule())
        }
        .buttonStyle(.plain)
        .fixedSize()
        .accessibilityLabel("Switch to \(nextTitle) (Tab)")
    }

    private func list(_ sections: [ClipboardList.Section], selected: ClipboardEntry?) -> some View {
        let numbered = ClipboardList.numberedEntries(sections).map(\.id)
        return ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 1) {
                    if sections.isEmpty { emptyList }
                    // One flat ForEach: a row that a search moves between nested ones isn't drawn again, so its highlight goes missing.
                    // Header and row share a stack, or scrollTo stops at the header.
                    ForEach(sections.flatMap { section in section.entries.map { (section, $0) } }, id: \.1.id) { section, entry in
                        VStack(alignment: .leading, spacing: 1) {
                            if entry.id == section.entries.first?.id { sectionHeader(section.title) }
                            row(entry, isSelected: entry.id == selected?.id,
                                pinNumber: numbered.firstIndex(of: entry.id).map { ($0 + 1) % 10 })
                        }
                    }
                }
                .padding(DS.Space.m)
            }
            .onChange(of: state.selection) { _, id in
                if let id { proxy.scrollTo(id) }
            }
        }
    }

    private func sectionHeader(_ title: String) -> some View {
        Text(title)
            .font(DS.TypeScale.labelSemibold).foregroundStyle(.secondary)
            .padding(.horizontal, DS.Space.ml).padding(.top, DS.Space.ml).padding(.bottom, DS.Space.xs)
    }

    private var emptyList: some View {
        Text(ClipboardList.emptyMessage(filter: state.filter, query: state.query, hasLoaded: model.hasLoaded,
                                        historyOn: ScreendropPreferences.clipboardHistoryEnabled))
            .font(DS.TypeScale.body).foregroundStyle(.secondary)
            .padding(DS.Space.ml)
    }

    private func row(_ entry: ClipboardEntry, isSelected: Bool, pinNumber: Int?) -> some View {
        HStack(spacing: DS.Space.ml) {
            ClipboardRowTile(entry: entry)
            Text(ClipboardList.title(of: entry))
                .font(ClipboardList.looksLikeCode(entry) ? .system(size: 12.5, design: .monospaced) : .system(size: 13.5))
                .lineLimit(1)
                .truncationMode(.tail)
            Spacer(minLength: 0)
            if entry.isSaved {
                Image(systemName: "star.fill").foregroundStyle(LibrarySaveStar.tint(isSaved: true) ?? .secondary).accessibilityLabel("Saved")
            }
            if let pinNumber { Text("⌘\(pinNumber)").font(DS.TypeScale.label).foregroundStyle(.tertiary) }
        }
        .padding(.horizontal, DS.Space.ml)
        .frame(height: 36)
        .background(isSelected ? AnyShapeStyle(.quaternary) : AnyShapeStyle(.clear), in: RoundedRectangle(cornerRadius: 9))
        .contentShape(Rectangle())
        .onTapGesture(count: 2) { presenter.deliver(entry, as: .paste) }
        .onTapGesture { state.selection = entry.id }
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : .isButton)
        .accessibilityAction(named: "Paste") { presenter.deliver(entry, as: .paste) }
    }

    @ViewBuilder
    private func detail(_ entry: ClipboardEntry?) -> some View {
        if let entry {
            VStack(spacing: 0) {
                ClipboardPreview(entry: entry).frame(maxWidth: .infinity, maxHeight: .infinity)
                ClipboardInfo(entry: entry, model: model)
                    .padding(.horizontal, DS.Space.xl).padding(.bottom, DS.Space.m)
                    .contentShape(Rectangle())
                    .gesture(WindowDragGesture())
            }
        } else {
            Color.clear
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .contentShape(Rectangle())
                .gesture(WindowDragGesture())
        }
    }

    private func footer(_ entry: ClipboardEntry?) -> some View {
        HStack(spacing: DS.Space.m) {
            if let message = model.feedback.message {
                Label(message, systemImage: "checkmark.circle").foregroundStyle(.secondary)
            } else {
                Text("⌘1–⌘0 paste by position").foregroundStyle(.tertiary)
            }
            Spacer()
            Button { presenter.deliver(entry, as: .paste) } label: {
                HStack(spacing: DS.Space.s) {
                    Text("Paste to \(presenter.target?.localizedName ?? "App")")
                    KeyCap("↩")
                }
            }
            .buttonStyle(.bordered)
            .disabled(entry == nil)
            Button { presenter.showActions() } label: {
                HStack(spacing: DS.Space.s) { Text("Actions"); KeyCap("⌘"); KeyCap("K") }
            }
            .buttonStyle(.plain)
            .disabled(entry == nil)
        }
        .font(.system(size: 12.5))
        .padding(.horizontal, DS.Space.l)
        .frame(height: 46)
        .contentShape(Rectangle())
        .gesture(WindowDragGesture())
    }

    // MARK: - Apps & z views

    private var launcherList: some View {
        let sections = state.launcherSections(includeWindowCommands: windowManagementEnabled)
        let selected = state.selectedLauncherRow
        let showHeaders = state.query.allSatisfy { $0 == " " }
        let isZQuery = Zoxide.keywordQuery(state.query) != nil
        return ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 1) {
                    if case .needsApproval(let identity) = launcher.zoxideStatus, isZQuery || showHeaders {
                        VStack(alignment: .leading, spacing: DS.Space.s) {
                            Text("Allow Sukusho to run this zoxide installation to find your folders.")
                            Text(verbatim: identity.path)
                                .foregroundStyle(.secondary)
                            Button("Allow zoxide") { launcher.approveZoxide(identity) }
                        }
                        .font(DS.TypeScale.body)
                        .padding(DS.Space.ml)
                    } else if sections.isEmpty {
                        Text(launcherEmptyMessage(isZQuery: isZQuery))
                            .font(DS.TypeScale.body).foregroundStyle(.secondary)
                            .padding(DS.Space.ml)
                    }
                    // Flat for the same reason as the clipboard's list.
                    ForEach(sections.flatMap { section in section.rows.map { (section, $0) } }, id: \.1.id) { section, row in
                        VStack(alignment: .leading, spacing: 1) {
                            if showHeaders, row.id == section.rows.first?.id { sectionHeader(section.title) }
                            launcherRow(row, isSelected: row.id == selected?.id)
                        }
                    }
                }
                .padding(DS.Space.m)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .onChange(of: state.launcherSelection) { _, id in
                if let id { proxy.scrollTo(id) }
            }
        }
    }

    private func launcherEmptyMessage(isZQuery: Bool) -> String {
        if isZQuery {
            switch launcher.zoxideStatus {
            case .idle, .loading: return "Loading folders…"
            case .notInstalled: return "No usable zoxide installation found. Install zoxide to jump to folders with z."
            case .needsApproval: return "Allow zoxide to jump to folders."
            case .failed: return "Couldn’t read folders from zoxide."
            case .ready: return "No matching folders."
            }
        }
        if !launcher.hasLoadedApps { return "Loading apps…" }
        return state.query.allSatisfy({ $0 == " " }) ? "No applications found." : "No matches."
    }

    private func launcherSymbol(_ name: String) -> some View {
        Image(systemName: name)
            .font(.system(size: 16, weight: .regular))
            .foregroundStyle(.secondary)
            .frame(width: 26, height: 26)
            .accessibilityHidden(true)
    }

    @ViewBuilder
    private func launcherRow(_ row: LauncherRow, isSelected: Bool) -> some View {
        let isCalculation = if case .calculation = row.kind { true } else { false }
        HStack(spacing: DS.Space.ml) {
            switch row.kind {
            case .app:
                LauncherAppIconView(path: row.path, launcher: launcher)
            case .folder:
                Image(nsImage: launcher.folderIcon)
                    .resizable()
                    .frame(width: 26, height: 26)
                    .accessibilityHidden(true)
            case .windowCommand(let action): launcherSymbol(action.symbolName)
            case .command(let command): launcherSymbol(command.symbolName)
            case .snippet: launcherSymbol("text.badge.star")
            case .calculation: launcherSymbol("equal.circle")
            }
            Text(row.title)
                .font(isCalculation ? .system(size: 17, weight: .semibold) : .system(size: 13.5))
                .lineLimit(1)
                .truncationMode(.tail)
            if case .windowCommand = row.kind {
                // Shortcut sits on the trailing edge below in the popup's style.
            } else if let detail = row.detail {
                Text(detail)
                    .font(.system(size: 12.5))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            Spacer(minLength: 0)
            if row.isFavorite {
                Image(systemName: "star.fill")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .accessibilityLabel("Favorite")
            }
            if case .windowCommand = row.kind, let shortcut = row.detail {
                Text(shortcut)
                    .font(.system(size: 11.5, weight: .medium, design: .monospaced))
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, DS.Space.ml)
        .frame(height: 36)
        .background(isSelected ? AnyShapeStyle(.quaternary) : AnyShapeStyle(.clear), in: RoundedRectangle(cornerRadius: 9))
        .contentShape(Rectangle())
        .onTapGesture(count: 2) {
            state.launcherSelection = row.id
            presenter.performLauncherRow(row)
        }
        .onTapGesture { state.launcherSelection = row.id }
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : .isButton)
        .accessibilityAction(named: row.actionTitle(target: presenter.target)) {
            state.launcherSelection = row.id
            presenter.performLauncherRow(row)
        }
    }

    private func footerHint(for row: LauncherRow?) -> String {
        switch row?.kind {
        case .calculation: "⌘↩ pastes the answer"
        case .snippet: "⌘↩ copies · ⇧⌘F favorite"
        default: "Type z to jump to a folder · ⇧⌘F favorite"
        }
    }

    private var launcherFooter: some View {
        let selected = state.selectedLauncherRow
        return HStack(spacing: DS.Space.m) {
            if let message = launcher.feedback.message ?? model.feedback.message {
                Label(message, systemImage: "checkmark.circle").foregroundStyle(.secondary)
            } else if let selected, selected.kind == .folder {
                Text(LauncherCatalog.abbreviate(selected.path))
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            } else {
                Text(footerHint(for: selected)).foregroundStyle(.tertiary)
            }
            Spacer()
            Button { presenter.performLauncherRow(selected) } label: {
                HStack(spacing: DS.Space.s) {
                    Text(selected?.actionTitle(target: presenter.target) ?? "Open")
                    KeyCap("↩")
                }
            }
            .buttonStyle(.bordered)
            .disabled(selected == nil)
            Button { presenter.showLauncherActions(for: selected) } label: {
                HStack(spacing: DS.Space.s) { Text("Actions"); KeyCap("⌘"); KeyCap("K") }
            }
            .buttonStyle(.plain)
            .disabled(selected == nil)
        }
        .font(.system(size: 12.5))
        .padding(.horizontal, DS.Space.l)
        .frame(height: 46)
        .contentShape(Rectangle())
        .gesture(WindowDragGesture())
    }
}

/// Loads an app's icon lazily on demand off the main thread and keeps a small cache in `ClipboardLauncherModel`.
private struct LauncherAppIconView: View {
    let path: String
    let launcher: ClipboardLauncherModel
    @State private var image: NSImage?

    var body: some View {
        let shown = image ?? launcher.cachedIcon(for: path)
        Group {
            if let shown {
                Image(nsImage: shown).resizable()
            } else {
                RoundedRectangle(cornerRadius: 6).fill(.quaternary)
            }
        }
        .frame(width: 26, height: 26)
        .accessibilityHidden(true)
        .task(id: path) {
            if let cached = launcher.cachedIcon(for: path) {
                image = cached
                return
            }
            image = await launcher.loadIcon(for: path)
        }
    }
}

/// A key's symbol in a small rounded cap.
private struct KeyCap: View {
    let symbol: String
    init(_ symbol: String) { self.symbol = symbol }
    var body: some View {
        Text(symbol).font(.system(size: 11.5, weight: .medium)).foregroundStyle(.secondary)
            .frame(minWidth: 20, minHeight: 20)
            .background(.quaternary, in: RoundedRectangle(cornerRadius: 5))
    }
}

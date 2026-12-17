import AppKit
import SwiftUI

enum CaptureLibraryAction: String {
    case preview = "Quick Look"
    case edit = "Edit"
    case rename = "Rename"
    case copy = "Copy"
    /// ⇧⌘C: the capture as it is, not optimized.
    case copyOriginal = "Copy Original"
    case export = "Export…"
    case share = "Share…"
    case reveal = "Reveal in Finder"
    case trash = "Move to Trash"

    /// The captures' context menu, for `count` selected.
    static func menu(selected count: Int, allowing: Set<Self>? = nil, perform: @escaping (Self) -> Void) -> [LibraryMenuItem] {
        [Self.preview, .edit, .rename, .copy, .copyOriginal, .export, .share, .reveal, .trash].filter { allowing?.contains($0) ?? true }.map { action in
            LibraryMenuItem(
                title: action.rawValue,
                isEnabled: !(action == .rename || action == .edit) || count == 1,
                startsGroup: action == .copy || action == .trash
            ) { perform(action) }
        }
    }
}

/// A context menu entry for the Library's collection.
struct LibraryMenuItem {
    let title: String
    var isEnabled = true
    /// Drawn after a separator.
    var startsGroup = false
    /// Shows a check mark, for the chosen option in a group.
    var isChecked = false
    /// A second line under the title, such as why the item is off.
    var subtitle: String? = nil
    /// In place of `perform`, for an item that opens something on the card the menu was opened on.
    var performOnCard: ((NSView) -> Void)? = nil
    let perform: () -> Void
}

/// Both layouts use NSCollectionView's reuse queue. Changing selection doesn't
/// reload the collection; data changes reconcile selection by stable media IDs.
/// Captures and cloud uploads share it, so both select, open and delete alike;
/// the keys and clicks arrive as `CaptureLibraryAction`s.
struct CaptureLibraryCollection<Entry: Identifiable>: NSViewRepresentable where Entry.ID == String {
    let items: [Entry]
    let revision: Int
    let layout: CaptureLibraryLayout
    let cardWidth: CGFloat
    @Binding var selection: Set<String>
    let isBusy: Bool
    var takesInitialFocus = false
    var accessibilityLabel = "Captures"
    /// The card for an entry, given whether it's selected and a callback for
    /// where its title is drawn (clicking the title renames).
    var sections: [LibraryCollectionSection] = []
    var listRowHeight: (Entry) -> CGFloat = { _ in LibraryListMetrics.captureRowHeight }
    let cell: (Entry, Bool, @escaping (CGRect) -> Void) -> AnyView
    /// The context menu, for the number of selected entries.
    let menu: (Int) -> [LibraryMenuItem]
    /// The menu for a right-click between the cards, like Finder's.
    var backgroundMenu: () -> [LibraryMenuItem] = { [] }
    var dragWriter: ((Entry) throws -> NSPasteboardWriting?)?
    var onReturn: (() -> Void)? = nil
    let onAction: (CaptureLibraryAction) -> Void
    /// The capture an entry shows, for a native grid card (`LibraryNativeCaptureItem`) in place of `cell`'s SwiftUI view.
    var nativeCapture: ((Entry) -> CaptureLibraryItem?)? = nil

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSScrollView {
        let scrollView = LibraryFadingScrollView()
        scrollView.hasVerticalScroller = true
        scrollView.drawsBackground = false
        scrollView.onWidthChange = { [weak coordinator = context.coordinator] width in
            coordinator?.listSheetState.detailWidth = width
            CaptureLibraryModel.shared.cardViewportWidth = width
            coordinator?.syncGridHeaderLeading()
        }
        let collection = LibraryCollectionView()
        collection.takesInitialFocus = takesInitialFocus
        collection.autoresizingMask = [.width]
        collection.setAccessibilityLabel(accessibilityLabel)
        collection.backgroundColors = [.clear]
        collection.setDraggingSourceOperationMask(.copy, forLocal: false)
        collection.isSelectable = true
        collection.allowsMultipleSelection = true
        collection.allowsEmptySelection = true
        collection.configureLayout(layout)
        collection.dataSource = context.coordinator
        collection.delegate = context.coordinator
        collection.canPerformCommand = { [weak coordinator = context.coordinator] in coordinator?.parent.isBusy == false }
        collection.command = { [weak coordinator = context.coordinator] action in
            guard let coordinator, !coordinator.parent.isBusy else { return }
            if action == .edit { coordinator.selectionChanged() }
            coordinator.parent.onAction(action)
        }
        collection.returnPressed = { [weak coordinator = context.coordinator] in
            guard let coordinator, !coordinator.parent.isBusy else { return }
            if let onReturn = coordinator.parent.onReturn { onReturn() }
            else { coordinator.parent.onAction(.rename) }
        }
        collection.selectFirstCapture = { [weak coordinator = context.coordinator] in
            guard let coordinator, let collection = coordinator.collection,
                  let first = coordinator.order.paths.first else { return }
            collection.selectItems(at: [first], scrollPosition: .nearestVerticalEdge)
            coordinator.selectionChanged()
        }
        collection.contextMenuProvider = { [weak coordinator = context.coordinator] event in
            coordinator?.menu(for: event)
        }
        collection.mouseSelectionHandler = { [weak coordinator = context.coordinator] event in
            coordinator?.handleMouseSelection(event)
        }
        scrollView.documentView = collection
        context.coordinator.collection = collection
        return scrollView
    }

    func updateNSView(_ scrollView: NSScrollView, context: Context) {
        let coordinator = context.coordinator
        let old = coordinator.parent
        coordinator.parent = self
        guard let collection = coordinator.collection else { return }
        let floatingChrome = FloatingGlassChrome.isEnabled(in: context.environment)
        if let fading = scrollView as? LibraryFadingScrollView {
            fading.fadesBottom = layout == .list && floatingChrome
        }
        if coordinator.headerPlates != context.environment.overGlassPicture || coordinator.glassHeaderPlates != floatingChrome {
            coordinator.headerPlates = context.environment.overGlassPicture
            coordinator.glassHeaderPlates = floatingChrome
            for case let header as LibrarySectionHeader in collection.visibleSupplementaryViews(ofKind: NSCollectionView.elementKindSectionHeader) {
                header.setPlate(shown: coordinator.headerPlates, glass: coordinator.glassHeaderPlates)
            }
        }
        let footerInset: CGFloat = floatingChrome
            ? (layout == .list ? LibraryListMetrics.floatingFooterInset : 40)
            : 0
        if let flow = collection.collectionViewLayout as? LibraryCollectionLayout,
           flow.floatingFooterInset != footerInset {
            // The floating footer pills (32 pt tall + 8 pt bottom inset) sit over the collection; list mode also fades 54 pt above them.
            flow.floatingFooterInset = footerInset
            flow.invalidateLayout()
        }
        coordinator.updateNativeStyle(context.environment)
        coordinator.updating = true
        defer { coordinator.updating = false }
        if old.revision != revision || old.layout != layout || old.sections != sections || coordinator.initialLoad {
            // The same entries in the same order, such as after a new title or tag, only need
            // their cards redrawn: a reload rebuilds every card and blanks its thumbnail (sd-mtnc).
            let inPlace = !coordinator.initialLoad && old.layout == layout && old.sections == sections && old.items.map(\.id) == items.map(\.id)
            coordinator.initialLoad = false
            coordinator.order = LibraryDisplayOrder(sectionCounts: sections.isEmpty ? [items.count] : sections.map(\.count))
            (collection.collectionViewLayout as? LibraryCollectionLayout)?.order = coordinator.order
            coordinator.indices = Dictionary(items.enumerated().map { ($0.element.id, $0.offset) }, uniquingKeysWith: { first, _ in first })
            coordinator.rebuildRowYOffsets()
            if inPlace {
                for path in collection.indexPathsForVisibleItems() {
                    if let item = collection.item(at: path) { coordinator.configure(item, at: path) }
                }
            } else {
                if let flow = collection.collectionViewLayout as? LibraryCollectionLayout {
                    flow.displayLayout = layout
                    flow.hasSections = !sections.isEmpty
                    flow.headerReferenceSize = sections.isEmpty ? .zero : NSSize(width: 1, height: layout == .list ? 26 : 28)
                }
                collection.reloadData()
                collection.collectionViewLayout?.invalidateLayout()
            }
        }
        if let flow = collection.collectionViewLayout as? LibraryCollectionLayout, flow.cardWidth != cardWidth {
            flow.cardWidth = cardWidth
            flow.invalidateLayout()
            coordinator.syncGridHeaderLeading()
        }
        let paths = Set(selection.compactMap { id in
            coordinator.indices[id].map { coordinator.order.paths[$0] }
        })
        if collection.selectionIndexPaths != paths { collection.selectionIndexPaths = paths }
        if coordinator.listSheetState.selectedIDs != selection {
            coordinator.listSheetState.selectedIDs = selection
        }
    }

    static func dismantleNSView(_ scrollView: NSScrollView, coordinator: Coordinator) {
        if let collection = coordinator.collection {
            collection.dataSource = nil
            collection.delegate = nil
        }
        coordinator.collection = nil
        scrollView.documentView = nil
    }

    final class Coordinator: NSObject, NSCollectionViewDataSource, NSCollectionViewDelegate, NSCollectionViewDelegateFlowLayout {
        var parent: CaptureLibraryCollection
        weak var collection: LibraryCollectionView?
        var updating = false
        var initialLoad = true
        /// A picture or custom color is under the headers, so each title takes a plate.
        var headerPlates = false
        var glassHeaderPlates = true
        var order = LibraryDisplayOrder(sectionCounts: [])
        var indices: [String: Int] = [:]
        var rowYOffsets: [CGFloat] = []
        let listSheetState = LibraryListSheetState()
        private var selectionAnchorID: String?
        private var pendingRange: (anchor: String, end: String)?
        private var menuItems: [LibraryMenuItem] = []
        /// The card the menu was opened on.
        private weak var menuCard: NSView?
        /// How native cards draw here; follows the theme, appearance and accessibility settings.
        private(set) var nativeStyle = LibraryNativeCardStyle(theme: .classicLight, dark: false)
        private var environment: EnvironmentValues?
        private var styleGeneration = 0

        init(_ parent: CaptureLibraryCollection) { self.parent = parent }

        /// Reads the native cards' style from SwiftUI's environment, and again when the theme's settings change, which
        /// reach the cards through `WindowAppearanceStore` rather than the environment.
        func updateNativeStyle(_ environment: EnvironmentValues) {
            self.environment = environment
            styleGeneration += 1
            let current = styleGeneration
            let style = withObservationTracking { LibraryNativeCardStyle(environment: environment) } onChange: { [weak self] in
                Task { @MainActor [weak self] in
                    guard let self, styleGeneration == current, let environment = self.environment else { return }
                    updateNativeStyle(environment)
                }
            }
            guard style != nativeStyle else { return }
            nativeStyle = style
            for case let item as LibraryNativeCaptureItem in collection?.visibleItems() ?? [] { item.restyle(style) }
        }

        private func nativeCapture(at index: Int) -> CaptureLibraryItem? {
            guard parent.layout == .grid, let native = parent.nativeCapture, parent.items.indices.contains(index) else { return nil }
            return native(parent.items[index])
        }

        private func select(_ id: String) {
            guard let collection, let index = indices[id] else { return }
            collection.window?.makeFirstResponder(collection)
            collection.selectionIndexPaths = [order.paths[index]]
            selectionChanged()
        }

        func rebuildRowYOffsets() {
            var offsets = Array(repeating: CGFloat(0), count: parent.items.count)
            guard parent.layout == .list else {
                rowYOffsets = offsets
                return
            }
            var y: CGFloat = 0
            var currentSection = -1
            for (flatIndex, path) in order.paths.enumerated() where parent.items.indices.contains(flatIndex) {
                if path.section != currentSection {
                    currentSection = path.section
                    y = 0
                }
                offsets[flatIndex] = y
                let pos = order.sectionPosition(at: path)
                y += LibraryListMetrics.cellHeight(contentHeight: parent.listRowHeight(parent.items[flatIndex]), position: pos)
            }
            rowYOffsets = offsets
        }

        func numberOfSections(in collectionView: NSCollectionView) -> Int {
            max(1, parent.sections.count)
        }

        func syncGridHeaderLeading() {
            guard parent.layout == .grid, let collection,
                  let flow = collection.collectionViewLayout as? LibraryCollectionLayout else { return }
            let leading = flow.gridLeadingInset
            for case let header as LibrarySectionHeader in collection.visibleSupplementaryViews(ofKind: NSCollectionView.elementKindSectionHeader) {
                header.setGridLeading(leading)
            }
        }

        func collectionView(_ collectionView: NSCollectionView, viewForSupplementaryElementOfKind kind: NSCollectionView.SupplementaryElementKind,
                            at indexPath: IndexPath) -> NSView {
            let header = collectionView.makeSupplementaryView(ofKind: kind, withIdentifier: LibrarySectionHeader.identifier, for: indexPath) as! LibrarySectionHeader
            let section = parent.sections[indexPath.section]
            let gridLeading = (collectionView.collectionViewLayout as? LibraryCollectionLayout)?.gridLeadingInset ?? LibraryGridMetrics.edgeMargin
            header.configure(title: section.title, count: section.count, listMode: parent.layout == .list,
                             showsPlate: headerPlates, usesGlass: glassHeaderPlates, gridLeading: gridLeading)
            return header
        }

        func collectionView(_ collectionView: NSCollectionView, numberOfItemsInSection section: Int) -> Int {
            parent.sections.isEmpty ? parent.items.count : parent.sections[section].count
        }

        func collectionView(_ collectionView: NSCollectionView, layout collectionViewLayout: NSCollectionViewLayout,
                            sizeForItemAt indexPath: IndexPath) -> NSSize {
            guard let flow = collectionViewLayout as? LibraryCollectionLayout else { return .zero }
            guard flow.displayLayout == .list else { return flow.itemSize }
            let contentHeight = order.index(at: indexPath)
                .flatMap { parent.items.indices.contains($0) ? parent.listRowHeight(parent.items[$0]) : nil }
                ?? LibraryListMetrics.captureRowHeight
            let pos = order.sectionPosition(at: indexPath)
            return NSSize(width: flow.listRowWidth, height: LibraryListMetrics.cellHeight(contentHeight: contentHeight, position: pos))
        }

        func collectionView(_ collectionView: NSCollectionView, itemForRepresentedObjectAt indexPath: IndexPath) -> NSCollectionViewItem {
            let native = order.index(at: indexPath).flatMap(nativeCapture(at:)) != nil
            let cell = collectionView.makeItem(withIdentifier: native ? LibraryNativeCaptureItem.identifier : LibraryCollectionItem.identifier,
                                               for: indexPath)
            configure(cell, at: indexPath)
            return cell
        }

        func collectionView(_ collectionView: NSCollectionView, pasteboardWriterForItemAt indexPath: IndexPath) -> NSPasteboardWriting? {
            guard !parent.isBusy, let index = order.index(at: indexPath), parent.items.indices.contains(index) else { return nil }
            do { return try parent.dragWriter?(parent.items[index]) }
            catch {
                CaptureLibraryModel.shared.errorMessage = error.localizedDescription
                return nil
            }
        }

        func collectionView(_ collectionView: NSCollectionView, draggingSession session: NSDraggingSession,
                            willBeginAt screenPoint: NSPoint, forItemsAt indexPaths: Set<IndexPath>) {
            CaptureLibraryModel.shared.isDraggingCards = true
            (collectionView as? LibraryCollectionView)?.setPressed(nil)
        }

        func collectionView(_ collectionView: NSCollectionView, draggingSession session: NSDraggingSession,
                            endedAt screenPoint: NSPoint, dragOperation operation: NSDragOperation) {
            CaptureLibraryModel.shared.isDraggingCards = false
        }

        func configure(_ item: NSCollectionViewItem, at indexPath: IndexPath) {
            guard let index = order.index(at: indexPath), parent.items.indices.contains(index) else { return }
            if let native = item as? LibraryNativeCaptureItem {
                guard let capture = nativeCapture(at: index) else { return }
                let id = parent.items[index].id
                native.configure(capture, style: nativeStyle, size: (collection?.collectionViewLayout as? LibraryCollectionLayout)?.itemSize,
                                 select: { [weak self] in self?.select(id) })
                return
            }
            guard let cell = item as? LibraryCollectionItem else { return }
            let entry = parent.items[index]
            let draw = parent.cell
            let previousID = order.previousIndexInSection(before: indexPath)
                .flatMap { parent.items.indices.contains($0) ? parent.items[$0].id : nil }
            let rowContext = LibraryListRowContext(
                position: order.sectionPosition(at: indexPath),
                entryID: entry.id,
                previousID: previousID,
                rowYOffset: rowYOffsets.indices.contains(index) ? rowYOffsets[index] : 0,
                sheetState: listSheetState
            )
            cell.configure { [weak self] selected, onTitleFrame in
                AnyView(draw(entry, selected, onTitleFrame)
                    .environment(\.libraryListRowContext, rowContext)
                    .environment(\.selectLibraryCell) { [weak self] in self?.select(entry.id) })
            }
        }

        func collectionView(_ collectionView: NSCollectionView, didSelectItemsAt indexPaths: Set<IndexPath>) {
            selectionChanged()
        }

        func collectionView(_ collectionView: NSCollectionView, didDeselectItemsAt indexPaths: Set<IndexPath>) {
            selectionChanged()
        }

        func collectionView(_ collectionView: NSCollectionView, didEndDisplaying item: NSCollectionViewItem, forRepresentedObjectAt indexPath: IndexPath) {
            (item as? any LibraryCellItem)?.clearContent()
        }

        func collectionView(_ collectionView: NSCollectionView, willDisplay item: NSCollectionViewItem, forRepresentedObjectAt indexPath: IndexPath) {
            configure(item, at: indexPath)
        }

        fileprivate func selectionChanged() {
            guard !updating, let collection else { return }
            let ids = Set(collection.selectionIndexPaths.compactMap {
                order.index(at: $0).map { parent.items[$0].id }
            })
            parent.selection = ids
            if listSheetState.selectedIDs != ids { listSheetState.selectedIDs = ids }
            if ids.count == 1 { selectionAnchorID = ids.first }
        }

        func handleMouseSelection(_ event: NSEvent) {
            guard let collection else { return }
            let path = collection.indexPathForItem(at: collection.convert(event.locationInWindow, from: nil))
            if event.type == .leftMouseDown {
                pendingRange = nil
                let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
                guard flags.contains(.shift), flags.isDisjoint(with: [.command, .control, .option]),
                      let path, let index = order.index(at: path) else { return }
                let anchor = selectionAnchorID.flatMap { indices[$0] }
                    .map { order.paths[$0] }
                    .flatMap { collection.selectionIndexPaths.contains($0) ? $0 : nil }
                    ?? collection.selectionIndexPaths.min()
                if let anchor, let start = order.index(at: anchor) {
                    pendingRange = (parent.items[start].id, parent.items[index].id)
                }
            } else if event.type == .leftMouseUp {
                let range = pendingRange
                pendingRange = nil
                guard let path, let index = order.index(at: path) else {
                    selectionAnchorID = nil
                    return
                }
                let clickedID = parent.items[index].id
                guard let range else {
                    selectionAnchorID = collection.selectionIndexPaths.contains(path) ? clickedID : nil
                    return
                }
                // Keep native click/keyboard focus, but select a linear range in
                // display order. Resolve IDs again in case a refresh reordered items.
                guard clickedID == range.end, let start = indices[range.anchor], let end = indices[range.end] else { return }
                collection.selectionIndexPaths = Set((min(start, end)...max(start, end)).map {
                    order.paths[$0]
                })
                selectionAnchorID = range.anchor
                selectionChanged()
            }
        }

        func menu(for event: NSEvent) -> NSMenu? {
            guard let collection else { return nil }
            if let path = collection.indexPathForItem(at: collection.convert(event.locationInWindow, from: nil)) {
                if !collection.selectionIndexPaths.contains(path) {
                    collection.selectionIndexPaths = [path]
                    selectionChanged()
                }
                menuCard = collection.item(at: path)?.view
                menuItems = parent.menu(collection.selectionIndexPaths.count)
            } else {
                menuCard = nil
                menuItems = parent.backgroundMenu()
            }
            guard !menuItems.isEmpty else { return nil }
            let menu = NSMenu()
            menu.autoenablesItems = false
            for (index, entry) in menuItems.enumerated() {
                if entry.startsGroup { menu.addItem(.separator()) }
                let item = NSMenuItem(title: entry.title, action: #selector(performMenuItem(_:)), keyEquivalent: "")
                item.target = self
                item.tag = index
                item.isEnabled = !parent.isBusy && entry.isEnabled
                item.state = entry.isChecked ? .on : .off
                item.subtitle = entry.subtitle
                menu.addItem(item)
            }
            return menu
        }

        @objc private func performMenuItem(_ sender: NSMenuItem) {
            guard menuItems.indices.contains(sender.tag), !parent.isBusy else { return }
            let entry = menuItems[sender.tag]
            if let performOnCard = entry.performOnCard {
                if let menuCard { performOnCard(menuCard) }
            } else {
                entry.perform()
            }
        }
    }
}

final class LibraryCollectionView: NSCollectionView, NSUserInterfaceValidations {
    var takesInitialFocus = false
    var selectFirstCapture: (() -> Void)?
    var returnPressed: (() -> Void)?
    var command: ((CaptureLibraryAction) -> Void)?
    var contextMenuProvider: ((NSEvent) -> NSMenu?)?
    var mouseSelectionHandler: ((NSEvent) -> Void)?

    func configureLayout(_ displayLayout: CaptureLibraryLayout) {
        let flow = LibraryCollectionLayout()
        flow.displayLayout = displayLayout
        // Installing a layout initializes AppKit's data-source/reuse machinery.
        // Registering first loses the class registration and makes the first
        // dequeue fall back to a nonexistent CaptureLibraryCell nib.
        collectionViewLayout = flow
        register(LibrarySectionHeader.self, forSupplementaryViewOfKind: NSCollectionView.elementKindSectionHeader,
                 withIdentifier: LibrarySectionHeader.identifier)
        register(LibraryCollectionItem.self, forItemWithIdentifier: LibraryCollectionItem.identifier)
        register(LibraryNativeCaptureItem.self, forItemWithIdentifier: LibraryNativeCaptureItem.identifier)
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        pendingRename?.cancel()
        pendingRename = nil
        setPressed(nil)
        return contextMenuProvider?(event)
    }

    private weak var pressedItem: (any LibraryCellItem)?
    private var pressMonitor: Any?

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        if let pressMonitor { NSEvent.removeMonitor(pressMonitor) }
        pressMonitor = nil
        pendingRename?.cancel()
        pendingRename = nil
        setPressed(nil)
        super.viewWillMove(toWindow: newWindow)
        guard let newWindow else { return }
        if takesInitialFocus {
            newWindow.initialFirstResponder = self
        }
        pressMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .leftMouseUp, .leftMouseDragged, .keyDown]) { [weak self] event in
            guard let self else { return event }
            if event.type == .keyDown {
                guard let window = self.window, event.window === window, window.isKeyWindow,
                      !(window.firstResponder is NSText), window.attachedSheet == nil,
                      event.modifierFlags.intersection([.command, .option, .control, .shift]) == .command,
                      event.charactersIgnoringModifiers == "v", pasteDestination != nil else { return event }
                if !event.isARepeat { paste(nil) }
                return nil
            }
            return trackMouseEvent(event)
        }
    }

    func trackMouseEvent(_ event: NSEvent) -> NSEvent? {
        guard event.type == .leftMouseDown, let window, event.window === window else {
            setPressed(nil)
            return event
        }
        let point = convert(event.locationInWindow, from: nil)
        guard visibleRect.contains(point) else { return event }
        if event.modifierFlags.contains(.control) {
            // Handle this before the hosting view can select the card or fire its Save or Cloud button.
            guard let content = window.contentView, let parent = content.superview,
                  let hit = content.hitTest(parent.convert(event.locationInWindow, from: nil)),
                  hit.isDescendant(of: self), !(hit is NSText),
                  (hit as? NSTextField)?.isEditable != true else { return event }
            if let menu = menu(for: event) { NSMenu.popUpContextMenu(menu, with: event, for: self) }
            return nil
        }
        if (collectionViewLayout as? LibraryCollectionLayout)?.displayLayout == .grid,
           let path = indexPathForItem(at: point) {
            setPressed(item(at: path) as? any LibraryCellItem)
        }
        return event
    }

    func setPressed(_ item: (any LibraryCellItem)?) {
        guard item !== pressedItem else { return }
        pressedItem?.isPressed = false
        pressedItem = item
        item?.isPressed = true
    }

    private var pendingRename: DispatchWorkItem?
    private var beganDragging = false

    override func beginDraggingSession(with items: [NSDraggingItem], event: NSEvent, source: NSDraggingSource) -> NSDraggingSession {
        beganDragging = true
        pendingRename?.cancel()
        setPressed(nil)
        let files = items.flatMap { item -> [NSDraggingItem] in
            guard let group = item.item as? LibraryFileGroup else { return [item] }
            return group.urls.map { url in
                let file = NSDraggingItem(pasteboardWriter: url as NSURL)
                file.draggingFrame = item.draggingFrame
                file.imageComponentsProvider = item.imageComponentsProvider
                return file
            }
        }
        return super.beginDraggingSession(with: files, event: event, source: source)
    }

    /// Clicking the title of the one selected capture renames it, as in
    /// Finder. It waits out the double-click interval first, so a double
    /// click still opens the editor, and a click that selects a capture never does.
    override func mouseDown(with event: NSEvent) {
        guard visibleRect.contains(convert(event.locationInWindow, from: nil)) else { return }
        pendingRename?.cancel()
        pendingRename = nil
        beganDragging = false
        let clicked = indexPathForItem(at: convert(event.locationInWindow, from: nil))
        let wasOnlySelection = clicked.map { selectionIndexPaths == [$0] } ?? false
        window?.makeFirstResponder(self)
        mouseSelectionHandler?(event)
        super.mouseDown(with: event)
        if NSEvent.pressedMouseButtons & 1 == 0 { setPressed(nil) }
        guard !beganDragging else { return }
        if event.clickCount == 2 {
            guard let clicked else { return }
            selectionIndexPaths = [clicked]
            command?(.edit)
            return
        }
        guard event.clickCount == 1, wasOnlySelection, let clicked,
              let cell = item(at: clicked) as? any LibraryCellItem,
              cell.titleContains(event.locationInWindow) else { return }
        // Only if that capture is still the one selected when it fires, and
        // the keyboard is still here: clicking into Search in the meantime
        // must not have its typing turned into a rename.
        let rename = DispatchWorkItem { [weak self] in
            guard let self, selectionIndexPaths == [clicked],
                  let window, window.isKeyWindow,
                  (window.firstResponder as? NSView)?.isDescendant(of: self) == true else { return }
            command?(.rename)
        }
        pendingRename = rename
        DispatchQueue.main.asyncAfter(deadline: .now() + NSEvent.doubleClickInterval, execute: rename)
    }

    override func mouseUp(with event: NSEvent) {
        super.mouseUp(with: event)
        mouseSelectionHandler?(event)
    }

    override func keyDown(with event: NSEvent) {
        pendingRename?.cancel()
        pendingRename = nil
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        // AppKit moves an existing selection with arrows, but needs a starting item.
        if takesInitialFocus, selectionIndexPaths.isEmpty, (123...126).contains(event.keyCode),
           flags.isDisjoint(with: [.command, .control, .option, .shift]) {
            selectFirstCapture?()
            return
        }
        if flags.contains(.command), event.charactersIgnoringModifiers == "c" { command?(.copy); return }
        if flags.contains([.command, .shift]), event.charactersIgnoringModifiers?.lowercased() == "c" { command?(.copyOriginal); return }
        if flags.isDisjoint(with: [.control, .option]), event.keyCode == 51 { command?(.trash); return }
        if !flags.contains(.command), !flags.contains(.control), !flags.contains(.option) {
            if event.keyCode == 49 { command?(.preview); return }
            if event.keyCode == 36 || event.keyCode == 76 { returnPressed?(); return }
        }
        super.keyDown(with: event)
    }

    func validateUserInterfaceItem(_ item: NSValidatedUserInterfaceItem) -> Bool {
        if item.action == #selector(copy(_:)) { return !selectionIndexPaths.isEmpty && canPerformCommand?() == true }
        if item.action == #selector(paste(_:)) { return pasteDestination != nil && canPerformCommand?() == true }
        return responds(to: item.action)
    }

    private var pasteDestination: CaptureLibraryFilter? {
        switch CaptureLibrarySidebarSelection.current {
        case .kind(let filter): filter
        case .clipboard, .tag: .all
        default: nil
        }
    }

    @objc func paste(_ sender: Any?) {
        guard let pasteDestination else { return }
        CaptureLibraryModel.shared.importMedia(LibraryMediaInput.pasted(from: .general), into: pasteDestination)
    }

    var canPerformCommand: (() -> Bool)?

    @objc func copy(_ sender: Any?) { command?(.copy) }
}

struct LibraryCollectionSection: Equatable {
    let title: String
    let count: Int
}

private final class LibrarySectionHeader: NSView, NSCollectionViewElement {
    static let identifier = NSUserInterfaceItemIdentifier("LibrarySectionHeader")

    let title = NSTextField(labelWithString: "")
    /// Liquid Glass capsule behind the section title over wallpapers/custom backgrounds.
    let glassPlate = CapsuleGlassView()
    /// Opaque pill fallback under Reduce Transparency or Increase Contrast.
    let opaquePlate = NSBox()
    private var leadingConstraint: NSLayoutConstraint?

    override init(frame: NSRect) {
        super.init(frame: frame)
        title.font = .boldSystemFont(ofSize: NSFont.systemFontSize)
        title.translatesAutoresizingMaskIntoConstraints = false

        glassPlate.isHidden = true
        glassPlate.translatesAutoresizingMaskIntoConstraints = false

        opaquePlate.boxType = .custom
        opaquePlate.borderWidth = 0
        opaquePlate.fillColor = WorkspaceChrome.nsBackground
        opaquePlate.isHidden = true
        opaquePlate.translatesAutoresizingMaskIntoConstraints = false

        addSubview(glassPlate)
        addSubview(opaquePlate)
        addSubview(title)
        let leading = title.leadingAnchor.constraint(equalTo: leadingAnchor, constant: LibraryGridMetrics.edgeMargin)
        leadingConstraint = leading
        NSLayoutConstraint.activate([
            leading,
            title.bottomAnchor.constraint(equalTo: bottomAnchor),
            glassPlate.leadingAnchor.constraint(equalTo: title.leadingAnchor, constant: -10),
            glassPlate.trailingAnchor.constraint(equalTo: title.trailingAnchor, constant: 10),
            glassPlate.topAnchor.constraint(equalTo: title.topAnchor, constant: -3),
            glassPlate.bottomAnchor.constraint(equalTo: title.bottomAnchor, constant: 3),
            opaquePlate.leadingAnchor.constraint(equalTo: glassPlate.leadingAnchor),
            opaquePlate.trailingAnchor.constraint(equalTo: glassPlate.trailingAnchor),
            opaquePlate.topAnchor.constraint(equalTo: glassPlate.topAnchor),
            opaquePlate.bottomAnchor.constraint(equalTo: glassPlate.bottomAnchor),
        ])
    }

    override func layout() {
        super.layout()
        if opaquePlate.bounds.height > 0 {
            opaquePlate.cornerRadius = opaquePlate.bounds.height / 2
        }
    }

    func setPlate(shown: Bool, glass: Bool) {
        glassPlate.isHidden = !(shown && glass)
        opaquePlate.isHidden = !(shown && !glass)
    }

    func setGridLeading(_ leading: CGFloat) {
        if leadingConstraint?.constant != leading {
            leadingConstraint?.constant = leading
        }
    }

    func configure(title text: String, count: Int, listMode: Bool, showsPlate: Bool, usesGlass: Bool, gridLeading: CGFloat) {
        setPlate(shown: showsPlate, glass: usesGlass)
        if listMode {
            leadingConstraint?.constant = LibraryListMetrics.sheetHorizontalMargin + 6
            let baseFont = NSFont.systemFont(ofSize: 11.5, weight: .semibold)
            let countFont = NSFont.monospacedDigitSystemFont(ofSize: 11.5, weight: .medium)
            let attributed = NSMutableAttributedString(
                string: text,
                attributes: [.font: baseFont, .foregroundColor: NSColor.secondaryLabelColor]
            )
            attributed.append(NSAttributedString(
                string: " · \(count.formatted())",
                attributes: [.font: countFont, .foregroundColor: NSColor.tertiaryLabelColor]
            ))
            title.attributedStringValue = attributed
        } else {
            leadingConstraint?.constant = gridLeading
            title.font = .boldSystemFont(ofSize: NSFont.systemFontSize)
            title.textColor = .labelColor
            title.stringValue = text
        }
    }

    required init?(coder: NSCoder) { nil }
}

final class LibraryCollectionLayout: NSCollectionViewFlowLayout {
    var order = LibraryDisplayOrder(sectionCounts: [])
    var displayLayout: CaptureLibraryLayout = .grid
    var hasSections = false
    /// Preferred width from the Library's card size slider.
    var cardWidth: CGFloat = 220
    /// Extra scroll room at the bottom when the floating footer pills sit over the collection, so the last row
    /// clears them when scrolled to the end.
    var floatingFooterInset: CGFloat = 0
    /// The width the cells were last sized for.
    private var preparedWidth: CGFloat?

    override var collectionViewContentSize: NSSize {
        var size = super.collectionViewContentSize
        if floatingFooterInset > 0, size.height > 0 {
            size.height += floatingFooterInset
        }
        return size
    }

    private var availableWidth: CGFloat {
        max(200, collectionView?.enclosingScrollView?.contentSize.width ?? 800)
    }

    var gridLeadingInset: CGFloat {
        LibraryGridMetrics(width: availableWidth, cardWidth: cardWidth).leftInset
    }

    var listRowWidth: CGFloat {
        max(1, availableWidth - 2 * LibraryListMetrics.sheetHorizontalMargin)
    }

    override func prepare() {
        let width = availableWidth
        preparedWidth = width
        if displayLayout == .grid {
            let metrics = LibraryGridMetrics(width: width, cardWidth: cardWidth)
            itemSize = CGSize(width: metrics.cellWidth, height: metrics.cardHeight)
            minimumInteritemSpacing = LibraryGridMetrics.gap
            minimumLineSpacing = LibraryGridMetrics.gap
            sectionInset = NSEdgeInsets(top: LibraryGridMetrics.edgeMargin, left: metrics.leftInset,
                                        bottom: LibraryGridMetrics.edgeMargin, right: metrics.rightInset)
        } else {
            // Grouped sheets: 0 pt line spacing connects rows seamlessly into one sheet per section.
            minimumInteritemSpacing = 0
            minimumLineSpacing = 0
            sectionInset = NSEdgeInsets(
                top: hasSections ? 6 : 12,
                left: LibraryListMetrics.sheetHorizontalMargin,
                bottom: 14,
                right: LibraryListMetrics.sheetHorizontalMargin
            )
            itemSize = CGSize(width: listRowWidth, height: LibraryListMetrics.captureRowHeight)
        }
        super.prepare()
    }

    // Reused rows may be added out of order after scrolling back up. Keep the lower card above the upper shadow.
    override func layoutAttributesForElements(in rect: NSRect) -> [NSCollectionViewLayoutAttributes] {
        let attributes = super.layoutAttributesForElements(in: rect)
        if displayLayout == .grid {
            for item in attributes where item.representedElementCategory == .item {
                if let path = item.indexPath { item.zIndex = order.index(at: path) ?? 0 }
            }
        }
        return attributes
    }

    override func layoutAttributesForItem(at indexPath: IndexPath) -> NSCollectionViewLayoutAttributes? {
        let item = super.layoutAttributesForItem(at: indexPath)
        if displayLayout == .grid { item?.zIndex = order.index(at: indexPath) ?? 0 }
        return item
    }

    /// Compared with the width the cells were sized for, not the collection
    /// view's own bounds: by the time a window resize asks, those already
    /// have the new size.
    override func shouldInvalidateLayout(forBoundsChange newBounds: NSRect) -> Bool {
        availableWidth != preparedWidth
    }

    /// The flow layout keeps the item sizes it measured, so a new `itemSize`
    /// from `prepare()` only took effect on the next data reload.
    override func invalidationContext(forBoundsChange newBounds: NSRect) -> NSCollectionViewLayoutInvalidationContext {
        let context = super.invalidationContext(forBoundsChange: newBounds)
        (context as? NSCollectionViewFlowLayoutInvalidationContext)?.invalidateFlowLayoutDelegateMetrics = true
        return context
    }
}

final class LibraryCollectionItem: NSCollectionViewItem, LibraryCellItem {
    static let identifier = NSUserInterfaceItemIdentifier("CaptureLibraryCell")
    /// Draws the entry for a selection state; nil while the cell is unused.
    private var content: ((Bool, @escaping (CGRect) -> Void) -> AnyView)?
    private var host: NSHostingView<AnyView>?
    /// Where the title is drawn, in the cell's own (flipped) coordinates.
    private var titleFrame: CGRect = .zero

    func titleContains(_ windowPoint: NSPoint) -> Bool {
        titleFrame.contains(view.convert(windowPoint, from: nil))
    }

    override func loadView() {
        let host = NSHostingView(rootView: AnyView(EmptyView()))
        host.sizingOptions = []
        host.clipsToBounds = false
        self.host = host
        view = host
    }

    var isPressed = false { didSet { if isPressed != oldValue { updateContent() } } }

    /// A write that leaves the selection as it was doesn't rebuild the cell, which would only cost work mid-animation.
    override var isSelected: Bool { didSet { if isSelected != oldValue { updateContent() } } }

    func configure(_ content: @escaping (Bool, @escaping (CGRect) -> Void) -> AnyView) {
        titleFrame = .zero
        self.content = content
        updateContent()
    }

    func clearContent() {
        content = nil
        isPressed = false
        titleFrame = .zero
        updateContent()
    }

    override func prepareForReuse() {
        super.prepareForReuse()
        clearContent()
    }

    private func updateContent() {
        _ = view
        let cell = content?(isSelected) { [weak self] frame in self?.titleFrame = frame }
        host?.rootView = AnyView(cell.environment(\.libraryCellPressed, isPressed))
    }
}

extension EnvironmentValues {
    @Entry var selectLibraryCell: () -> Void = {}
}

struct LibraryCellContent: View {
    @Environment(\.selectLibraryCell) private var selectCell
    @Environment(\.libraryListRowContext) private var listContext
    let item: CaptureLibraryItem?
    let selected: Bool
    var layout: CaptureLibraryLayout = .grid
    var inSavedPage: Bool = false
    var onTitleFrame: (CGRect) -> Void = { _ in }
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isHovering = false

    var body: some View {
        Group {
            if let item {
                let upload = CloudLibraryModel.shared.upload(for: item.cloudURL)
                let cardMarks = LibraryCardMarks(
                    captureLink: item.cloudURL,
                    upload: upload,
                    tall: item.isTall,
                    recordingLength: item.isVideo ? item.durationText : nil
                )
                Group {
                    if layout == .list {
                        listRow(item, cardMarks: cardMarks)
                            .modifier(LibraryListRowChrome(selected: selected, hovering: isHovering, dividerLeadingInset: 78))
                    } else {
                        LibraryGridCard(marks: cardMarks,
                            cloudAction: { LibraryCaptureCell.cloudAction(for: item) },
                            cloudEnabled: item.cloudURL != nil || CloudUploader.shared.isConfigured) {
                            CaptureLibraryThumbnail(item: item, showsTopOfTall: true)
                        } caption: {
                            LibraryGridCaption(date: item.createdAt, sourceIcon: ClipboardHistoryModel.shared.libraryCardIcon(item.source?.bundleIdentifier),
                                               saveAction: { CaptureLibraryModel.shared.toggleSaved(item) }, isSaved: item.isSaved,
                                               saveDisabled: CaptureLibraryModel.shared.isBusy, capture: item) {
                                if LibraryCaptureCell.isRenaming(item) {
                                    CaptureNameField(id: item.id, location: .card, font: DS.TypeScale.cardTitle,
                                                     placeholder: item.gridTitle)
                                } else {
                                    Text(item.gridTitle).onGeometryChange(for: CGRect.self) {
                                        $0.frame(in: .named(Self.cellSpace))
                                    } action: { onTitleFrame($0) }
                                }
                            }
                        }
                        .modifier(LibraryCardSurface(layout: .grid, selected: selected, hovering: isHovering))
                    }
                }
                .onHover { isHovering = $0 }
                .onChange(of: item.id) { _, _ in isHovering = false }
                .animation(reduceMotion ? nil : .hover, value: selected)
                .animation(reduceMotion ? nil : .hover, value: isHovering)
                .accessibilityElement(children: LibraryCaptureCell.isRenaming(item) ? .contain : .ignore)
                .accessibilityLabel(LibraryCaptureCell.spokenLabel(for: item))
                .accessibilityAddTraits(selected ? [.isSelected] : [])
                .accessibilityAction { selectCell() }
                .accessibilityActions {
                    ForEach(Array(LibraryCaptureCell.accessibilityActions(for: item, select: selectCell).enumerated()), id: \.offset) { _, action in
                        Button(action.name, action: action.perform)
                    }
                }
            } else { Color.clear }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .coordinateSpace(.named(Self.cellSpace))
    }

    private static let cellSpace = "LibraryCell"

    private func listRow(_ item: CaptureLibraryItem, cardMarks: LibraryCardMarks) -> some View {
        let density = listContext.density
        let rowMarks = LibraryListRowMarks(
            cardMarks: cardMarks,
            hasDraft: item.hasDraft,
            hasEdits: item.hasEdits,
            canMoveToSaved: !item.isSaved && !CaptureLibraryModel.shared.isBusy,
            isSaved: item.isSaved,
            canShareToCloud: item.cloudURL == nil && CloudUploader.shared.isConfigured,
            tags: item.tags,
            density: density
        )
        let dateText = density.usesCompactDate ? LibraryListMetrics.compactDate(item.createdAt) : item.dateTitle

        return LibraryListRowLayout(leadingWidth: 56) {
            LibraryListThumbnailFrame(width: 56, height: 36, cornerPill: rowMarks.cornerPill) {
                CaptureLibraryThumbnail(item: item, showsTopOfTall: true)
            }
        } line1: {
            HStack(spacing: 5) {
                if LibraryCaptureCell.isRenaming(item) {
                    CaptureNameField(id: item.id, location: .card, font: DS.TypeScale.body, placeholder: item.gridTitle)
                } else {
                    Text(item.gridTitle)
                        .font(DS.TypeScale.body)
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .onGeometryChange(for: CGRect.self) { $0.frame(in: .named(Self.cellSpace)) } action: { onTitleFrame($0) }
                }
                if let status = rowMarks.line1Status {
                    LibraryListLine1Status(status: status)
                }
                if item.session != nil {
                    AgentPromptCardMark(item: item, size: 15).id(item.id).fixedSize()
                }
            }
        } line2: {
            HStack(spacing: 5) {
                if let icon = ClipboardHistoryModel.shared.appIcon(item.source?.bundleIdentifier) {
                    Image(nsImage: icon).resizable().frame(width: 12, height: 12)
                }
                Text(captureLine2Text(item, density: density))
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                LibraryListTagChips(visibleTags: rowMarks.visibleTags, overflowCount: rowMarks.overflowTagCount)
            }
        } extraLine: {
            if let hit = CaptureLibraryModel.shared.searchHits[item.id] {
                hit.compact.highlighted.font(.system(size: 11)).lineLimit(1)
            }
        } trailing: {
            LibraryListRightRail(
                marks: rowMarks,
                density: density,
                hovering: isHovering,
                dateText: dateText,
                onMoveToSaved: !CaptureLibraryModel.shared.isBusy ? { CaptureLibraryModel.shared.toggleSaved(item) } : nil,
                onCloudAction: (item.cloudURL != nil || CloudUploader.shared.isConfigured)
                    ? { LibraryCaptureCell.cloudAction(for: item) } : nil
            )
        }
    }

    private func captureLine2Text(_ item: CaptureLibraryItem, density: LibraryListRowDensity) -> String {
        var parts: [String] = []
        if inSavedPage {
            parts.append(item.isVideo ? "Recording" : "Screenshot")
            if let app = item.source?.appName, !app.isEmpty { parts.append(app) }
        } else {
            parts.append(item.source?.appName ?? (item.isVideo ? "Recording" : "Screenshot"))
        }
        if density.showsLine2Specs, item.pixelWidth > 0, item.pixelHeight > 0 {
            parts.append(item.dimensions)
        }
        return parts.joined(separator: " · ")
    }

}

/// A recording's Agent Prompt circle, at the right of its card's title, where
/// the white ground makes it stand out: a green ring and percent while
/// exporting, sparkles in a green circle for the prompt Rex's ⌃⌥⌘P sends, in an
/// outline for one it doesn't (a click makes it the one), amber once the recording
/// was edited since (a click exports again).
struct AgentPromptCardMark: View {
    let item: CaptureLibraryItem
    var size: CGFloat = 19
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// Clicks that copied the Read line; each one shows "Copied" for a moment.
    @State private var copies = 0
    @State private var showsCopied = false
    @State private var rexAnchor = RexAnchor()
    /// The message to go with the Read line; it stays after a send that failed.
    @State private var rexMessage = ""

    var body: some View {
        let model = CaptureLibraryModel.shared
        let progress = model.agentPromptExport.flatMap { $0.id == item.id ? $0.progress : nil }
        let state = AgentPromptIndex.shared.state(for: item)
        Group {
            if let progress {
                HStack(spacing: 4) {
                    Text("\(Int((progress * 100).rounded()))%")
                        .font(.system(size: 11, weight: .semibold).monospacedDigit())
                        .contentTransition(.numericText())
                    StudioProgressRing(progress: progress, size: min(size, 17), tint: CardMark.green, lineWidth: 2.5)
                }
                .foregroundStyle(CardMark.green)
                .help("Exporting bug report")
            } else if let state {
                Button {
                    model.useAgentPrompt(item)
                    // Making another recording's prompt current also copies its Read line.
                    if state != .stale {
                        copies += 1
                        AccessibilityNotification.Announcement("Copied").post()
                        // With Rex installed, the same click offers its agents: the line can go straight to one.
                        if Rex.installed != nil { showRexAgents() }
                    }
                } label: {
                    HStack(spacing: 4) {
                        if showsCopied {
                            Text("Copied")
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(CardMark.green)
                                .transition(.opacity)
                        }
                        AgentPromptGlyph(state: state, size: size)
                            .symbolEffect(.bounce, value: reduceMotion ? nil : state)
                            .symbolEffect(.bounce, value: reduceMotion ? 0 : copies)
                            .contentShape(Circle())
                            .background(RexAnchorProbe(anchor: rexAnchor))
                    }
                }
                .buttonStyle(.plain)
                .task(id: copies) {
                    guard copies > 0 else { return }
                    withAnimation(.easeOut(duration: 0.15)) { showsCopied = true }
                    try? await Task.sleep(for: .seconds(1.5))
                    withAnimation(.easeOut(duration: 0.3)) { showsCopied = false }
                }
                .disabled(model.isBusy)
                .help(state.help)
                // The mark springs in when an export finishes; Reduce Motion fades it.
                .transition(reduceMotion ? .opacity : .scale(scale: 0.3).combined(with: .opacity))
            }
        }
        .animation(reduceMotion ? .easeOut(duration: 0.15) : .spring(duration: 0.45, bounce: 0.55), value: progress == nil)
        // Also when an export finishes in Studio, or a click makes it current.
        .animation(reduceMotion ? .easeOut(duration: 0.15) : .spring(duration: 0.45, bounce: 0.55), value: state)
    }

    /// The same click offers Rex's agents under the circle: the Read line can go straight to one.
    private func showRexAgents() {
        let model = CaptureLibraryModel.shared
        RexAgentPanel.shared.show(on: rexAnchor.view, destination: .app) {
            LibraryRexAgentList(message: $rexMessage) { agent in
                RexAgentPanel.shared.close()
                model.sendAgentPrompt(item, message: rexMessage, to: agent) { rexMessage = "" }
            }
        }
    }
}

/// Sparkles say "AI" where a tick read as "done" and matched the cloud badge's
/// "shared" tick. The circle, not just the colour, tells the states apart:
/// filled for the prompt Rex sends, an outline for an older one. An edited
/// recording keeps the refresh arrow, since a click exports it again.
private struct AgentPromptGlyph: View {
    let state: AgentPromptIndex.State
    let size: CGFloat

    var body: some View {
        if state == .stale {
            Image(systemName: "arrow.clockwise.circle.fill")
                .font(.system(size: size, weight: .medium))
                .foregroundStyle(.orange)
        } else {
            let isCurrent = state == .current
            Image(systemName: "sparkles")
                .font(.system(size: 10, weight: .bold))
                .foregroundStyle(isCurrent ? Color.white : Color.secondary)
                .frame(width: size, height: size)
                .background(Circle().fill(isCurrent ? CardMark.green : Color.clear))
                .overlay(Circle().strokeBorder(isCurrent ? Color.clear : Color.secondary, lineWidth: 1.5))
        }
    }
}

extension AgentPromptIndex.State {
    var help: String {
        switch self {
        case .current: "Agent Prompt ready: ⌃⌥⌘P in Rex sends it. Click to copy a line that asks any agent to read it."
        case .available: "Agent Prompt saved. Click to make it the one ⌃⌥⌘P in Rex sends."
        case .stale: "Edited since its bug report. Click to export it again."
        }
    }

    var accessibilityAction: String {
        switch self {
        case .current: "Copy Agent Prompt"
        case .available: "Use Agent Prompt"
        case .stale: "Export Bug Report Again"
        }
    }

    var accessibilityDescription: String {
        switch self {
        case .current: "agent prompt ready"
        case .available: "agent prompt saved"
        case .stale: "bug report out of date"
        }
    }
}

/// A capture card's cloud badge. A click shares it, or copies its link once
/// it's up; the right-click menu has the same actions.
/// The cloud badge on Library and Uploads cards: a grey outline cloud until
/// it's shared, a green cloud with a tick once it is, and a plain tick for
/// a moment after a click copies the link.
struct CardCloudBadge: View {
    let isShared: Bool
    let action: () -> Void
    @State private var copied = ActionFeedback(announce: { _ in })
    @CurrentTheme private var theme

    var body: some View {
        Button {
            action()
            if isShared { copied.show(ActionFeedback.linksCopied(1)) }
        } label: {
            Image(systemName: copied.isShowing ? "checkmark" : isShared ? "checkmark.icloud.fill" : "icloud.and.arrow.up")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(isShared ? CardMark.green : theme.marks.idle.color)
                .frame(width: 24, height: 24)
                .cardMark(Circle())
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .actionFeedback(copied, label: isShared ? "Copy cloud link" : "Share to Cloud",
                        help: isShared ? "Shared to the cloud. Click to copy its link." : nil)
    }
}

extension View {
    func cardMark<S: InsettableShape>(_ shape: S) -> some View { modifier(CardMarkGround(shape: shape)) }

    /// A small pill of dark text on that ground, such as a video's length. nil: the theme's mark ink.
    func cardPill(_ tint: Color? = nil) -> some View { modifier(CardPill(tint: tint)) }
}

private struct CardMarkGround<S: InsettableShape>: ViewModifier {
    let shape: S
    @CurrentTheme private var theme

    func body(content: Content) -> some View {
        content.environment(\.colorScheme, theme.marks.isDark ? .dark : .light)
            .background { shape.fill(theme.marks.fill.color).shadow(color: .black.opacity(0.25), radius: 1.5, y: 1) }
            .overlay { shape.strokeBorder(theme.marks.isDark ? Color.white.opacity(0.18) : Color.black.opacity(0.15), lineWidth: 0.5) }
    }
}

private struct CardPill: ViewModifier {
    let tint: Color?
    @CurrentTheme private var theme

    func body(content: Content) -> some View {
        content.font(DS.TypeScale.badge)
            .padding(.horizontal, 6).padding(.vertical, 3)
            .foregroundStyle(tint ?? theme.marks.ink.color)
            .cardMark(Capsule())
    }
}

extension View {
    func libraryCardChip(radius: CGFloat, height: CGFloat, usesTextWell: Bool) -> some View {
        modifier(LibraryCardChip(usesTextWell: usesTextWell, radius: radius, height: height))
    }

    /// A caption's app icon with the picture's raised edge: a shade under its own shape, a light edge on top. A light
    /// icon (`IconLightness`) also gets a hairline ring around its shape, or a white one vanishes on a light card.
    func libraryRaisedIcon(ringed: Bool = false) -> some View { modifier(LibraryRaisedIcon(ringed: ringed)) }
}

private struct LibraryCardChip: ViewModifier {
    let usesTextWell: Bool
    let radius: CGFloat
    let height: CGFloat
    @Environment(\.colorScheme) private var colorScheme
    @CurrentTheme private var theme

    func body(content: Content) -> some View {
        let dark = colorScheme == .dark
        let shape = RoundedRectangle(cornerRadius: radius, style: .circular)
        let strength: Double = usesTextWell ? 0.45 : 1
        let well = (usesTextWell ? theme.card.textWell : theme.card.well).color
        if case .stock = theme.card.recipe {
            stock(content, dark: dark, shape: shape, strength: strength, well: well)
        } else {
            // A straight cut: the picture meets the label with no bevel, wash or shadow.
            content.clipShape(shape).background { shape.fill(well) }
        }
    }

    @ViewBuilder private func stock(_ content: Content, dark: Bool, shape: RoundedRectangle, strength: Double, well: Color) -> some View {
        // Limit the wash to its reach on the 220 pt reference card as the picture grows.
        let wash = 0.16 * min(1, 143 / height)
        content
            .clipShape(shape)
            .overlay {
                ZStack {
                    shape.strokeBorder(
                        LinearGradient(stops: [.init(color: .white.opacity(dark ? 0.35 : 0.75), location: 0),
                                               .init(color: .white.opacity(dark ? 0.12 : 0.25), location: 0.06),
                                               .init(color: .black.opacity(dark ? 0.25 : 0.10), location: 0.94),
                                               .init(color: .black.opacity(dark ? 0.45 : 0.22), location: 1)],
                                       startPoint: .top, endPoint: .bottom),
                        lineWidth: 1.5)
                    LinearGradient(stops: [.init(color: .white.opacity(0.22), location: 0), .init(color: .white.opacity(0), location: wash),
                                           .init(color: .black.opacity(0), location: 1 - wash), .init(color: .black.opacity(0.12), location: 1)],
                                   startPoint: .top, endPoint: .bottom)
                        .clipShape(shape)
                    shape.strokeBorder(dark ? Color.white.opacity(0.10) : Color.black.opacity(0.20), lineWidth: 0.5)
                }
                .opacity(strength)
                .allowsHitTesting(false)
            }
            .background {
                // Transparent pixels reveal the picture well inside the lighter stock face.
                ZStack {
                    shape.fill(well).shadow(color: .black.opacity((dark ? 0.40 : 0.12) * strength), radius: 3, y: 3)
                    shape.fill(well).shadow(color: .black.opacity((dark ? 0.55 : 0.20) * strength), radius: 0.75, y: 1)
                }
            }
    }
}

private struct LibraryRaisedIcon: ViewModifier {
    let ringed: Bool
    @Environment(\.colorScheme) private var colorScheme

    func body(content: Content) -> some View {
        let dark = colorScheme == .dark
        content
            // The ring: a shadow with no offset and almost no blur traces the icon's own outline.
            .shadow(color: .black.opacity(ringed ? (dark ? 0.6 : 0.45) : 0), radius: 0.35)
            .shadow(color: .black.opacity(dark ? 0.85 : 0.42), radius: 0.25, y: 0.6)
            .shadow(color: .white.opacity(dark ? 0.30 : 0.85), radius: 0, y: -0.4)
    }
}

/// A Library card's border: a 2 pt accent ring when selected, grey while
/// the window isn't key, as Finder does; a hairline otherwise (design pass
/// choice 4). Shared by capture, upload and comment cards.
struct LibraryCardBorder: View {
    let selected: Bool
    var shape = RoundedRectangle(cornerRadius: DS.Radius.sheet, style: .continuous)
    @Environment(\.appearsActive) private var appearsActive

    var body: some View {
        shape.strokeBorder(color, lineWidth: selected ? 2 : 0.5)
    }

    private var color: Color {
        guard selected else { return Color.primary.opacity(0.08) }
        return appearsActive ? .accentColor : Color.secondary
    }
}

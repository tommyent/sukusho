//
//  StageTraySheet.swift
//  Screendrop
//
//  The Stage Tray's files as a contact sheet: four pictures to a row, with
//  their names. AppKit's collection view brings what Finder does with a click,
//  ⌘-click, ⇧-click, ⌘A, a box and a drag.
//

import AppKit
import SwiftUI

struct StageTraySheet: NSViewRepresentable {
    /// The sheet draws this far outside its frame, for the ring and the × at a picture's corner.
    static let bleed: CGFloat = 8
    static let columns = 4
    static let spacing = CGSize(width: DS.Space.m, height: DS.Space.ml)
    static let nameHeight: CGFloat = 18

    let entries: [StageTray.Entry]
    let missing: Set<StageTray.Entry.ID>
    let found: Set<StageTray.Entry.ID>
    let selection: Set<StageTray.Entry.ID>
    let isDragOver: Bool

    /// One file gets a large picture beside the empty place; more get four to a row.
    static func pictureSize(count: Int, isDragOver: Bool) -> CGSize {
        count == 1 && !isDragOver ? CGSize(width: 172, height: 128) : CGSize(width: 82, height: 62)
    }

    /// The empty place shows unless the last row is full; a drag always has one to go to.
    static func showsSlot(count: Int, isDragOver: Bool) -> Bool { isDragOver || count % columns != 0 }

    /// Files past the third row are cut off at the sheet's own edge, not in the room for a ring.
    static func bottomBleed(count: Int, isDragOver: Bool) -> CGFloat {
        count + (showsSlot(count: count, isDragOver: isDragOver) ? 1 : 0) > 3 * columns ? 0 : bleed
    }

    /// Three rows at most, and then half of the next picture, to say there are more.
    static func height(count: Int, isDragOver: Bool) -> CGFloat {
        let picture = pictureSize(count: count, isDragOver: isDragOver)
        let row = picture.height + nameHeight
        let places = count + (showsSlot(count: count, isDragOver: isDragOver) ? 1 : 0)
        let rows = count == 1 && !isDragOver ? 1 : max(1, (places + columns - 1) / columns)
        guard rows > 3 else { return CGFloat(rows) * row + CGFloat(rows - 1) * spacing.height }
        return 3 * (row + spacing.height) + picture.height / 2
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSScrollView {
        let sheet = StageTraySheetView()
        let layout = NSCollectionViewFlowLayout()
        layout.minimumInteritemSpacing = Self.spacing.width
        layout.minimumLineSpacing = Self.spacing.height
        layout.sectionInset = NSEdgeInsets(top: Self.bleed, left: Self.bleed, bottom: Self.bleed, right: Self.bleed)
        sheet.collectionViewLayout = layout
        sheet.isSelectable = true
        sheet.allowsMultipleSelection = true
        sheet.backgroundColors = [.clear]
        sheet.register(StageTrayItem.self, forItemWithIdentifier: StageTrayItem.identifier)
        sheet.dataSource = context.coordinator
        sheet.delegate = context.coordinator
        sheet.setAccessibilityLabel("Files in the Stage Tray")
        let scroll = NSScrollView()
        scroll.drawsBackground = false
        scroll.documentView = sheet
        scroll.hasVerticalScroller = true
        scroll.scrollerStyle = .overlay
        scroll.autohidesScrollers = true
        scroll.automaticallyAdjustsContentInsets = false
        context.coordinator.sheet = sheet
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        context.coordinator.show(self)
    }

    final class Coordinator: NSObject, NSCollectionViewDataSource, NSCollectionViewDelegateFlowLayout {
        weak var sheet: StageTraySheetView?
        private var shown: StageTraySheet?
        private let slot = BackdropView(rootView: StageTraySlot(isLarge: false, isHot: false))
        /// The files being dragged out, dimmed in their places.
        private var away: [NSView] = []

        func show(_ new: StageTraySheet) {
            guard let sheet else { return }
            let old = shown
            shown = new
            if old?.entries.map(\.id) != new.entries.map(\.id) || old?.isDragOver != new.isDragOver {
                let added = old.map { new.entries.count > $0.entries.count } ?? false
                sheet.reloadData()
                sheet.layoutSubtreeIfNeeded()
                if added || new.isDragOver, new.entries.count > 0 {
                    sheet.scrollToItems(at: [IndexPath(item: new.entries.count - 1, section: 0)], scrollPosition: .bottom)
                }
            } else if old?.entries != new.entries || old?.missing != new.missing || old?.found != new.found {
                for case let item as StageTrayItem in sheet.visibleItems() { fill(item) }
            }
            let paths = Set(new.entries.enumerated().filter { new.selection.contains($0.element.id) }.map { IndexPath(item: $0.offset, section: 0) })
            if sheet.selectionIndexPaths != paths { sheet.selectionIndexPaths = paths }
            placeSlot(new, in: sheet)
        }

        private func placeSlot(_ new: StageTraySheet, in sheet: NSCollectionView) {
            let count = new.entries.count
            guard count > 0, StageTraySheet.showsSlot(count: count, isDragOver: new.isDragOver) else {
                slot.removeFromSuperview()
                return
            }
            let size = StageTraySheet.pictureSize(count: count, isDragOver: new.isDragOver)
            let isLarge = count == 1 && !new.isDragOver
            let columns = isLarge ? 2 : StageTraySheet.columns
            slot.rootView = StageTraySlot(isLarge: isLarge, isHot: new.isDragOver)
            slot.frame = CGRect(x: StageTraySheet.bleed + CGFloat(count % columns) * (size.width + StageTraySheet.spacing.width),
                                y: StageTraySheet.bleed + CGFloat(count / columns) * (size.height + StageTraySheet.nameHeight + StageTraySheet.spacing.height),
                                width: size.width, height: size.height)
            if slot.superview !== sheet { sheet.addSubview(slot) }
        }

        func collectionView(_ collectionView: NSCollectionView, numberOfItemsInSection section: Int) -> Int { shown?.entries.count ?? 0 }

        func collectionView(_ collectionView: NSCollectionView, itemForRepresentedObjectAt indexPath: IndexPath) -> NSCollectionViewItem {
            let item = collectionView.makeItem(withIdentifier: StageTrayItem.identifier, for: indexPath)
            if let item = item as? StageTrayItem, let shown {
                item.entry = shown.entries[indexPath.item]
                fill(item)
            }
            return item
        }

        private func fill(_ item: StageTrayItem) {
            guard let shown, let entry = shown.entries.first(where: { $0.id == item.entry?.id }) else { return }
            item.entry = entry
            item.isMissing = shown.missing.contains(entry.id)
            item.isFound = shown.found.contains(entry.id)
            item.pictureSize = StageTraySheet.pictureSize(count: shown.entries.count, isDragOver: shown.isDragOver)
            item.show()
        }

        func collectionView(_ collectionView: NSCollectionView, layout: NSCollectionViewLayout, sizeForItemAt indexPath: IndexPath) -> NSSize {
            guard let shown else { return .zero }
            let size = StageTraySheet.pictureSize(count: shown.entries.count, isDragOver: shown.isDragOver)
            return NSSize(width: size.width, height: size.height + StageTraySheet.nameHeight)
        }

        func collectionView(_ collectionView: NSCollectionView, didSelectItemsAt indexPaths: Set<IndexPath>) { noteSelection() }
        func collectionView(_ collectionView: NSCollectionView, didDeselectItemsAt indexPaths: Set<IndexPath>) { noteSelection() }

        private func noteSelection() {
            guard let sheet, let shown else { return }
            StageTray.shared.selection = Set(sheet.selectionIndexPaths.filter { $0.item < shown.entries.count }.map { shown.entries[$0.item].id })
        }

        /// A missing file has nothing to drag.
        func collectionView(_ collectionView: NSCollectionView, pasteboardWriterForItemAt indexPath: IndexPath) -> NSPasteboardWriting? {
            guard let shown, !shown.missing.contains(shown.entries[indexPath.item].id) else { return nil }
            return shown.entries[indexPath.item].url as NSURL
        }

        func collectionView(_ collectionView: NSCollectionView, draggingSession session: NSDraggingSession, willBeginAt screenPoint: NSPoint,
                            forItemsAt indexPaths: Set<IndexPath>) {
            guard let shown else { return }
            sheet?.dragged = indexPaths.map { shown.entries[$0.item].url }
            showAway(indexPaths)
        }

        /// AppKit hides the pictures it drags, so these stand behind them.
        func showAway(_ indexPaths: Set<IndexPath>) {
            away.forEach { $0.removeFromSuperview() }
            away = []
            guard let sheet, let shown else { return }
            let size = StageTraySheet.pictureSize(count: shown.entries.count, isDragOver: shown.isDragOver)
            for path in indexPaths {
                guard let frame = sheet.layoutAttributesForItem(at: path)?.frame else { continue }
                let view = BackdropView(rootView: StageTrayCell(entry: shown.entries[path.item], isMissing: false, isFound: true,
                                                               isSelected: true, size: size, isAway: true))
                view.sizingOptions = []
                view.frame = frame
                sheet.addSubview(view, positioned: .below, relativeTo: nil)
                away.append(view)
            }
        }

        func collectionView(_ collectionView: NSCollectionView, draggingSession session: NSDraggingSession, endedAt screenPoint: NSPoint,
                            dragOperation operation: NSDragOperation) {
            showAway([])
            guard let sheet else { return }
            if !operation.isEmpty { StageTray.shared.noteDraggedOut(sheet.dragged) }
            sheet.dragged = []
            // Moved with Command: follow them, or say they are gone.
            StageTray.shared.refresh()
        }
    }
}

/// The shelf's cards float over the app in front, so a press there works at once instead of only making the card key.
final class ShelfHostingView<Content: View>: NSHostingView<Content> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

/// Drawn behind the pictures, and no part of the selection: clicks and boxes go to the sheet.
private final class BackdropView<Content: View>: NSHostingView<Content> {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

struct StageTraySlot: View {
    let isLarge: Bool
    let isHot: Bool

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: DS.Radius.m, style: .continuous)
        VStack(spacing: DS.Space.xs) {
            Image(systemName: "plus").font(.system(size: isLarge ? 16 : 14, weight: .medium))
            if isLarge { Text("Drop more files here").font(DS.TypeScale.label) }
        }
        .foregroundStyle(isHot ? Palette.label : Palette.secondaryLabel)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(isHot ? Palette.accent.opacity(0.24) : .clear, in: shape)
        .overlay(shape.strokeBorder(isHot ? Palette.accent : Palette.strongHairline, style: StrokeStyle(lineWidth: 1.5, dash: [4, 3])))
        .accessibilityHidden(true)
    }
}

/// The keys Finder has, and drags that copy.
final class StageTraySheetView: NSCollectionView {
    /// The files of the drag that left from here.
    var dragged: [URL] = [] { didSet { offered = [] } }
    /// Where this drag has said what it allows.
    private var offered: Set<NSDraggingContext.RawValue> = []

    static func first(in view: NSView) -> StageTraySheetView? {
        (view as? StageTraySheetView) ?? view.subviews.lazy.compactMap { first(in: $0) }.first
    }

    override var acceptsFirstResponder: Bool { true }

    /// The first click on a picture selects it, though the tray isn't the key window then.
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func keyDown(with event: NSEvent) {
        let tray = StageTray.shared
        switch event.charactersIgnoringModifiers {
        case "\u{7F}", "\u{F728}": tray.remove(tray.selection)
        case " ": ShakeToUpload.shared.previewTray()
        case "\u{1B}": ShakeToUpload.shared.escape()
        case "\r", "\u{3}": nextResponder?.keyDown(with: event)
        default: super.keyDown(with: event)
        }
    }

    /// Finder moves on one disk whenever it may, so the drag offers a copy only, and a move only while Command is down.
    /// AppKit asks at every move, but takes away from its first answer and never adds to it, so that one has both.
    func operations(modifiers: NSEvent.ModifierFlags, in context: NSDraggingContext) -> NSDragOperation {
        if ignoresModifiers { return .copy }
        if offered.insert(context.rawValue).inserted { return [.copy, .move] }
        return modifiers.contains(.command) ? .move : .copy
    }

    /// A Photos library's own files are never moved out of it, whatever is held.
    var ignoresModifiers: Bool { dragged.contains(where: ShelfFileSave.isInPhotosLibrary) }

    override func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
        operations(modifiers: NSEvent.modifierFlags, in: context)
    }

    override func ignoreModifierKeys(for session: NSDraggingSession) -> Bool { ignoresModifiers }
}

final class StageTrayItem: NSCollectionViewItem {
    static let identifier = NSUserInterfaceItemIdentifier("StageTrayItem")

    var entry: StageTray.Entry?
    var isMissing = false
    var isFound = false
    var pictureSize = CGSize.zero
    private let host = ShelfHostingView<StageTrayCell?>(rootView: nil)

    override func loadView() {
        host.sizingOptions = []
        view = host
    }

    override var isSelected: Bool { didSet { show() } }
    override var highlightState: NSCollectionViewItem.HighlightState { didSet { show() } }

    func show() {
        guard let entry else { return }
        let isOn = highlightState == .forSelection || (isSelected && highlightState != .forDeselection)
        host.rootView = StageTrayCell(entry: entry, isMissing: isMissing, isFound: isFound, isSelected: isOn, size: pictureSize)
    }
}

struct StageTrayCell: View {
    let entry: StageTray.Entry
    let isMissing: Bool
    let isFound: Bool
    let isSelected: Bool
    let size: CGSize
    var isAway = false
    /// The file under the pointer, by name: the cell can show another one while the pointer rests.
    @State private var hovered: StageTray.Entry.ID?

    /// The × is for the file the pointer is on, and stays at a missing one.
    static func showsRemove(on entry: StageTray.Entry.ID, hovered: StageTray.Entry.ID?, isMissing: Bool, isAway: Bool) -> Bool {
        isMissing || (hovered == entry && !isAway)
    }

    private var name: String { entry.url.lastPathComponent }

    var body: some View {
        VStack(spacing: DS.Space.xs) {
            picture
                .frame(width: size.width, height: size.height)
                .overlay {
                    if isSelected {
                        RoundedRectangle(cornerRadius: DS.Radius.m + 1, style: .continuous)
                            .strokeBorder(Palette.accent, lineWidth: 2.5)
                            .padding(-1.5)
                    }
                }
                .opacity(isAway ? 0.45 : 1)
                .overlay(alignment: .topLeading) {
                    if Self.showsRemove(on: entry.id, hovered: hovered, isMissing: isMissing, isAway: isAway) { removeButton.offset(x: -6, y: -6) }
                }
            Text(name)
                .font(DS.TypeScale.label)
                .foregroundStyle(isMissing ? Palette.secondaryLabel : Palette.label)
                .lineLimit(1)
                .truncationMode(.middle)
                .frame(width: size.width, height: StageTraySheet.nameHeight - DS.Space.xs)
        }
        .onHover { hovered = $0 ? entry.id : nil }
        .help(isMissing ? "\(name) can’t be found" : name)
        .accessibilityElement(children: .ignore)
        .accessibilityHidden(isAway)
        .accessibilityLabel(isMissing ? "\(name), can’t be found" : name)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .accessibilityAction(named: "Remove") { StageTray.shared.remove([entry.id]) }
    }

    @ViewBuilder private var picture: some View {
        if isMissing {
            let shape = RoundedRectangle(cornerRadius: DS.Radius.m, style: .continuous)
            Image(systemName: "questionmark")
                .font(.system(size: 15, weight: .medium))
                .foregroundStyle(Palette.secondaryLabel)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .overlay(shape.strokeBorder(Palette.strongHairline, style: StrokeStyle(lineWidth: 1, dash: [4, 3])))
        } else {
            ShelfPicture(url: isFound ? entry.url : nil, size: size)
        }
    }

    private var removeButton: some View {
        Button { StageTray.shared.remove([entry.id]) } label: {
            Image(systemName: "xmark")
                .font(.system(size: 8, weight: .bold))
                .foregroundStyle(.white)
                .frame(width: 18, height: 18)
                .background(Color(white: 0.23), in: Circle())
                .overlay(Circle().strokeBorder(.white.opacity(0.75), lineWidth: 1))
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .help("Remove from the tray")
    }
}

/// A file's picture, or its icon when it has none.
struct ShelfPicture: View {
    /// Nil draws the empty place.
    let url: URL?
    let size: CGSize
    @State private var image: CGImage?
    @State private var icon: NSImage?

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: min(DS.Radius.m, size.height / 6), style: .continuous)
        Group {
            if let image {
                Image(decorative: image, scale: 2).resizable().aspectRatio(contentMode: .fill)
            } else if let icon {
                Image(nsImage: icon).resizable().aspectRatio(contentMode: .fit).padding(DS.Space.xs)
            } else {
                Color.clear
            }
        }
        .frame(width: size.width, height: size.height)
        .background(Palette.selectedFill)
        .clipShape(shape)
        .overlay(shape.strokeBorder(Palette.hairline, lineWidth: 0.5))
        // Read off the main actor: the file may be behind a macOS prompt.
        .task(id: url) {
            image = nil
            icon = nil
            guard let url else { return }
            image = await ShelfOptimization.thumbnail(of: url, maxPixelSize: Int(max(size.width, size.height) * 3))
            if image == nil { icon = NSWorkspace.shared.icon(forFile: url.path) }
        }
        .accessibilityHidden(true)
    }
}

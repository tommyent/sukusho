import AppKit
import SwiftUI

/// The Clipboard, Snippets and mixed Saved page share the captures grid's responder and selection.
struct LibraryClipCollection: View {
    let cards: [LibrarySavedCard]
    let cardWidth: CGFloat
    let layout: CaptureLibraryLayout
    let sections: [LibraryCollectionSection]
    let isSavedPage: Bool
    @State private var clipboard = ClipboardHistoryModel.shared
    @State private var library = CaptureLibraryModel.shared

    private var selection: Binding<Set<String>> {
        Binding {
            var ids = Set(clipboard.librarySelectionIDs.map { "clip:\($0)" })
            if isSavedPage { ids.formUnion(library.selection.map { "capture:\($0)" }) }
            return ids
        } set: { ids in
            let chosen = LibraryDisplayOrder.selected(cards, ids: ids)
            clipboard.librarySelectionIDs = Set(chosen.compactMap(\.clipID))
            if isSavedPage { library.selection = Set(chosen.compactMap(\.captureID)) }
        }
    }

    private var chosen: [LibrarySavedCard] {
        let ids = selection.wrappedValue
        return LibraryDisplayOrder.selected(cards, ids: ids)
    }

    var body: some View {
        var revision = Hasher()
        revision.combine(clipboard.contentRevision)
        revision.combine(library.contentRevision)
        revision.combine(cards.map(\.id))
        return CaptureLibraryCollection(items: cards, revision: revision.finalize(), layout: layout, cardWidth: cardWidth,
            selection: selection, isBusy: library.isBusy,
            accessibilityLabel: isSavedPage ? "Saved" : clipboard.showsSnippets ? "Snippets" : "Clipboard",
            sections: sections,
            listRowHeight: { $0.clipEntry != nil ? LibraryListMetrics.clipRowHeight : LibraryListMetrics.captureRowHeight },
            cell: { card, selected, titleFrame in
                switch card {
                case .capture(let item):
                    AnyView(LibraryCellContent(item: item, selected: selected, layout: layout, inSavedPage: isSavedPage, onTitleFrame: titleFrame))
                case .clip(let entry):
                    AnyView(clipView(entry, selected: selected))
                }
            }, menu: { _ in menu() }, backgroundMenu: {
                [LibraryMenuItem(title: "Refresh") {
                    clipboard.refresh()
                    if isSavedPage { ScreenshotHistoryStore.shared.reload(); library.refresh() }
                }]
            }, dragWriter: { try $0.dragWriter() }, onReturn: {
                if let entry = chosen.first?.clipEntry, chosen.count == 1 {
                    perform(entry.kind == .snippet ? .rename : .edit)
                } else {
                    perform(chosen.contains { $0.clipID != nil } ? .copy : .rename)
                }
            // Native card off, as in LibraryCaptureCollection; `nativeCapture: { $0.captureItem }` turns it back on.
            }, onAction: perform)
            .onChange(of: selection.wrappedValue) { _, _ in
                if QuickLookPreviewPresenter.followsLibrary { QuickLookPreviewPresenter.follow(urls: chosen.flatMap(\.previewURLs)) }
            }
    }

    @ViewBuilder private func clipView(_ entry: ClipboardEntry, selected: Bool) -> some View {
        if layout == .list {
            ClipboardListRow(entry: entry, model: clipboard, isSelected: selected, inSavedPage: isSavedPage)
        } else {
            ClipboardCard(entry: entry, model: clipboard, isSelected: selected)
        }
    }

    private func perform(_ action: CaptureLibraryAction) {
        let selected = chosen
        guard !selected.isEmpty else { return }
        switch action {
        case .preview:
            if !QuickLookPreviewPresenter.isShown { ClipboardHistoryModel.clearQuickLookFiles() }
            QuickLookPreviewPresenter.toggleLibrarySelection(selected.flatMap(\.previewURLs))
        case .trash:
            library.deleteSelection(selected)
        case .edit:
            guard selected.count == 1 else { return }
            switch selected[0] {
            case .clip(let entry):
                if entry.canEditImage { clipboard.openInEditor(entry) }
                else { library.copySelection(selected) }
            case .capture: library.perform(.edit)
            }
        case .rename:
            if selected.count == 1, let entry = selected[0].clipEntry, entry.kind == .snippet {
                clipboard.snippetAwaitingName = entry.id
            } else if selected.allSatisfy({ $0.captureID != nil }) {
                library.perform(.rename)
            }
        case .share: library.shareSelection(selected)
        case .export: library.export(selected)
        case .copy, .copyOriginal:
            library.copySelection(selected, original: action == .copyOriginal)
        default:
            if selected.allSatisfy({ $0.captureID != nil }) { library.perform(action) }
        }
    }

    func menu() -> [LibraryMenuItem] {
        let selected = chosen
        if !selected.isEmpty, selected.allSatisfy({ $0.captureID != nil }) {
            return library.menuItems(selected: selected.count)
        }
        var actions: Set<CaptureLibraryAction> = [.preview, .copy, .export, .share]
        if selected.count == 1, let entry = selected[0].clipEntry {
            if entry.canEditImage { actions.insert(.edit) }
            if entry.kind == .image { actions.insert(.copyOriginal) }
            if entry.kind == .snippet { actions.insert(.rename) }
        }
        var items = CaptureLibraryAction.menu(selected: selected.count, allowing: actions, perform: perform)
        // Beside Share…, as for captures: pictures as pictures, a text as the message.
        if Rex.installed != nil, selected.allSatisfy({ $0.clipEntry != nil }),
           let send = ClipboardRexSend(selected.compactMap(\.clipEntry)),
           let share = items.firstIndex(where: { $0.title == CaptureLibraryAction.share.rawValue }) {
            items.insert(LibraryMenuItem(title: "Send to Rex…", isEnabled: !send.isTooLong,
                                         subtitle: send.isTooLong ? "Too long for Rex: over 256 KB" : nil, performOnCard: { card in
                LibraryRexAgents.show(on: card) { library.sendClipsToRex(send, to: $0) }
            }) {}, at: share + 1)
        }
        if selected.count == 1, case .clip(let entry) = selected[0] {
            if entry.kind == .image {
                items += [LibraryMenuItem(title: "Optimize", startsGroup: true) { clipboard.optimize(entry) },
                          LibraryMenuItem(title: "Convert to WebP…") { clipboard.convert(entry, to: .webP) },
                          LibraryMenuItem(title: "Convert to JPEG…") { clipboard.convert(entry, to: .jpeg) }]
            }
            if entry.kind == .text {
                if let copy = items.firstIndex(where: { $0.title == CaptureLibraryAction.copy.rawValue }) {
                    items.insert(LibraryMenuItem(title: "Copy as Plain Text") { library.copySelection([.clip(entry)], plain: true) }, at: copy + 1)
                }
                items.append(LibraryMenuItem(title: "Save as Snippet") { clipboard.saveAsSnippet(entry) })
            }
        }
        // A mixed selection's captures change with its clips (bug 14), in one Undo step.
        let clips = selected.compactMap(\.clipEntry)
        let captures = selected.compactMap(\.captureItem).map {
            LinkedCapture(id: $0.id, path: $0.fileURL.standardizedFileURL.path, savedAt: $0.savedAt)
        }
        let adds = !ClipboardList.starChange(clips, captures: captures, saving: true).isEmpty
        if adds {
            items.append(LibraryMenuItem(title: LibrarySaveStar.title(isSaved: false), startsGroup: true) {
                clipboard.moveToSaved(clips, captures: captures)
            })
        }
        if !ClipboardList.starChange(clips, captures: captures, saving: false).isEmpty {
            items.append(LibraryMenuItem(title: LibrarySaveStar.title(isSaved: true), startsGroup: !adds) {
                clipboard.removeFromSaved(clips, captures: captures)
            })
        }
        if CloudUploader.shared.isConfigured {
            items.append(LibraryMenuItem(title: "Share to Cloud…", isEnabled: CloudLibraryModel.shared.fileUploads == nil) {
                library.prepareClipUpload(selected)
            })
        }
        let links = selected.flatMap { $0.clipEntry?.cloudLinks ?? $0.captureItem?.cloudURL.map { [$0] } ?? [] }
        if !links.isEmpty {
            items.append(LibraryMenuItem(title: links.count == 1 ? "Copy Link" : "Copy Links") { CloudShareLinks.copy(links, feedback: CaptureLibraryModel.shared.actionFeedback) })
        }
        let shots = ClipboardList.screenshotLinks(clips, offered: links)
        if !shots.isEmpty {
            items.append(LibraryMenuItem(title: shots.count == 1 ? "Copy Screenshot’s Link" : "Copy Screenshots’ Links") {
                CloudShareLinks.copy(shots, feedback: CaptureLibraryModel.shared.actionFeedback)
            })
        }
        items.append(LibraryMenuItem(title: "Delete…", startsGroup: true) { perform(.trash) })
        return items
    }
}

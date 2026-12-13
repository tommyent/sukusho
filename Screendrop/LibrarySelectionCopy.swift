import AppKit

extension CaptureLibraryModel {
    /// Preserve display order through preparation. One selection publishes once, including mixed Saved cards.
    func copySelection(_ cards: [LibrarySavedCard], original: Bool = false, plain: Bool = false) {
        // `run` takes no operation while another one runs, so this copy is asked for only when it isn't busy.
        guard !cards.isEmpty, !isBusy else { return }
        // The copy's turn is taken now, as it is asked for, before the task starts and the clip cards are read:
        // anything copied from here on, a repeat of the clipboard's image included, is newer, and this copy doesn't
        // land after it (Astra, round 4).
        let turn = OptimizedImageCopy.shared.takeTurn()
        run("Copying…") {
            defer { OptimizedImageCopy.shared.finish(turn) }
            try await self.copy(cards, original: original, plain: plain, turn: turn)
        }
    }

    /// Copy as `copySelection` makes it, for a caller that waits for it, such as the ⌃⌘V popup's ★ Saved: true when
    /// it reached the clipboard, false when something newer was copied meanwhile.
    @discardableResult
    func copy(_ cards: [LibrarySavedCard], original: Bool = false, plain: Bool = false,
              turn: OptimizedImageCopy.Turn) async throws -> Bool {
        if cards.count == 1, case .capture(let item) = cards[0], !item.isVideo {
            let copied = try await ScreenshotFileActions.copyImageToClipboard(from: item.fileURL, original: original,
                                                                            turn: turn) { saving, bytes in
                self.actionFeedback.show("Copied · \(saving) · \(ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file))")
            }
            // Not when something newer reached the clipboard while the image was read: nothing was copied.
            guard copied else { return false }
            self.actionFeedback.show(original ? "Copied Original" : "Copied")
            return true
        }
        var captures: [CaptureLibraryItem] = []
        var clipItems: [String: [NSPasteboardItem]] = [:]
        for card in cards {
            switch card {
            case .capture(let capture): captures.append(capture)
            case .clip(let clip):
                // A clip's original is its first version, as in the ⌃⌘V popup.
                let entry = original ? ClipboardHistoryModel.shared.original(clip) : clip
                let rich = try await ClipboardMonitor.shared.store?.richText(for: entry.id) ?? [:]
                clipItems[card.id] = try await ClipboardWriter.libraryItems(for: entry, richText: rich, plain: plain,
                    includeTIFF: ScreendropPreferences.copyTIFF && cards.count == 1)
            }
        }
        // Read before the write, as `ClipboardWriter.write` does.
        let replays = cards.compactMap { card in
            card.clipEntry.flatMap { entry in
                clipItems[card.id].flatMap {
                    ClipboardPasteboardReader.archiveCopy(entry, items: $0, historyDirectory: ScreenshotHistoryStore.historyDirectory)
                }
            }
        }
        let videos = Set(captures.filter(\.isVideo).map(\.fileURL))
        let optimize = !original && OptimizePreferences.whenCopying
        // Nil, with nothing written, when something newer was copied meanwhile.
        let copied = try await OptimizedImageCopy.shared.copyAll(captures.map(\.fileURL), turn: turn, ready: { url in
            if videos.contains(url) { return .original(try await RecordingDeliverable.resolve(for: url)) }
            return optimize ? try await ScreenshotFileActions.optimizedForCopy(url) : .original(url)
        }, write: { files, publish in
            // The files come in the captures' order, as the payload below relies on.
            let names = Dictionary(zip(files, captures).map { ($0, $1.copiedFileName(for: $0)) }, uniquingKeysWith: { first, _ in first })
            try ClipboardFiles.withClipboardSnapshots(of: files, name: { names[$0] ?? $0.lastPathComponent }) { snapshots in
                var files = snapshots.makeIterator()
                var payload: [NSPasteboardWriting] = []
                for card in cards {
                    switch card {
                    case .capture:
                        guard let url = files.next() else { throw CocoaError(.fileReadUnknown) }
                        payload.append(url as NSURL)
                    case .clip:
                        guard let items = clipItems[card.id] else { throw CocoaError(.fileReadUnknown) }
                        payload.append(contentsOf: items)
                    }
                }
                // Written only if nothing was copied while the snapshots were made; otherwise it throws, and the
                // snapshots go (Astra, round 5).
                try publish(payload)
            }
        })
        guard let copied else { return false }
        copied.forEach { $0.discard() }
        if cards.contains(where: { $0.clipEntry?.isArchived == true }), let store = ClipboardMonitor.shared.store {
            for replay in replays { try await store.record(replay) }
            ClipboardHistoryModel.shared.refresh()
        }
        self.actionFeedback.show(cards.count == 1 ? (original ? "Copied Original" : "Copied") : "\(cards.count) Items Copied")
        return true
    }
}

extension CaptureLibraryItem {
    /// Library Copy names a recording after its card, as the Library drag does; a screenshot keeps its file's name.
    func copiedFileName(for file: URL) -> String {
        isVideo ? CaptureLibraryFiles.fileName(name, ext: file.pathExtension) : file.lastPathComponent
    }
}

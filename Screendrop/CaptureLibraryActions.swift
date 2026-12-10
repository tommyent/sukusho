import AppKit
import SwiftUI
import UniformTypeIdentifiers

extension CaptureLibraryModel {
    func perform(_ action: CaptureLibraryAction) {
        guard !isBusy else { return }
        let selected = selectedItems
        guard !selected.isEmpty else { return }
        switch action {
        case .preview:
            QuickLookPreviewPresenter.toggleLibrarySelection(selected.map(\.fileURL))
        case .edit:
            guard selected.count == 1, let item = selected.first else { return }
            QuickLookPreviewPresenter.dismiss()
            if item.isVideo { PreviewPanelPresenter.shared.onEditVideo?(item.session?.directoryURL ?? item.fileURL) }
            else { PreviewPanelPresenter.shared.onAnnotate?(item.fileURL) }
        case .rename:
            guard selected.count == 1, let item = selected.first else { return }
            beginRename(item, at: .card)
        case .copy, .copyOriginal:
            copySelection(selected.map(LibrarySavedCard.capture), original: action == .copyOriginal)
        case .export:
            export(selected.map(LibrarySavedCard.capture))
        case .share:
            shareSelection(selected.map(LibrarySavedCard.capture))
        case .reveal:
            NSWorkspace.shared.activateFileViewerSelecting(selected.map(\.ownedURL))
        case .trash:
            deleteSelection(selected.map(LibrarySavedCard.capture))
        }
    }

    /// Adds a tag to every selected capture, or removes it from every one.
    /// A tag matching an existing one apart from case takes that spelling,
    /// so "Bug" and "bug" stay one tag. Recordings keep their tags in their
    /// own project, screenshots in the Library history.
    func setTag(_ tag: String, applied: Bool) {
        let trimmed = tag.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !isBusy else { return }
        let name = tags.first { $0.caseInsensitiveCompare(trimmed) == .orderedSame } ?? trimmed
        var historyIDs = Set<UUID>()
        for item in selectedItems {
            if let session = item.session {
                try? session.updateProjectMetadata { metadata in
                    var tags = (metadata.tags ?? []).filter { $0.caseInsensitiveCompare(name) != .orderedSame }
                    if applied { tags.append(name) }
                    metadata.tags = tags.isEmpty ? nil : tags
                }
            } else {
                historyIDs.formUnion(item.historyIDs)
            }
        }
        ScreenshotHistoryStore.shared.setTag(name, applied: applied, ids: historyIDs)
        refresh()
    }

    func beginRename(_ item: CaptureLibraryItem, at location: CaptureRenameSession.Location) {
        guard !isBusy else { return }
        if let edit = renameSession {
            guard edit.id != item.id else {
                // Moving between the card and the inspector keeps what was typed.
                renameSession?.location = location
                return
            }
            commitRename(edit.id, at: edit.location)
        }
        // Starts from the custom name; an unnamed capture starts empty, its date as the placeholder.
        renameSession = CaptureRenameSession(id: item.id, location: location, draft: savedNames[item.id] ?? item.customName ?? "")
    }

    /// Saves the draft for the capture the session was opened on, whatever
    /// that field is showing by now. Only the field that owns the session can
    /// end it, so a field going away can't end an edit that has moved to the
    /// other field or to another capture.
    func commitRename(_ id: String, at location: CaptureRenameSession.Location) {
        guard let edit = renameSession, edit.id == id, edit.location == location else { return }
        renameSession = nil
        let name = edit.draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let item = items.first(where: { $0.id == id }),
              name != (savedNames[id] ?? item.customName ?? "") else { return }
        // An empty name clears the custom one, and the date shows again.
        if let session = item.session {
            RecordingProjectStore.shared.rename(session, to: name)
        } else if let historyID = item.historyIDs.first {
            ScreenshotHistoryStore.shared.rename(id: historyID, to: name)
        }
        savedNames[id] = name
        refresh()
    }

    func cancelRename(_ id: String, at location: CaptureRenameSession.Location) {
        guard renameSession?.id == id, renameSession?.location == location else { return }
        renameSession = nil
    }

    func deleteSelection(_ cards: [LibrarySavedCard], in window: NSWindow? = nil,
                         finished: @escaping () -> Void = {}) {
        guard !isBusy, let window = window ?? NSApp.keyWindow, window.attachedSheet == nil, !cards.isEmpty else { finished(); return }
        let captureCount = cards.count { $0.captureID != nil }
        let prompt = LibraryDeletionPrompt(captures: captureCount, entries: cards.compactMap(\.clipEntry))
        let alert = NSAlert()
        alert.messageText = prompt.title
        alert.informativeText = prompt.message
        if cards.compactMap(\.captureItem).contains(where: { AgentPromptIndex.shared.state(for: $0) != nil }) {
            alert.informativeText += " Associated bug reports will also move to Trash."
        }
        alert.addButton(withTitle: "Cancel")
        alert.addButton(withTitle: prompt.action).hasDestructiveAction = true
        alert.beginSheetModal(for: window) { response in
            if response == .alertSecondButtonReturn { self.deleteConfirmed(cards) }
            finished()
        }
    }

    /// After the prompt; internal for the checks, which can't answer a sheet.
    func deleteConfirmed(_ cards: [LibrarySavedCard]) {
        guard !isBusy else {
            errorMessage = "Wait for the current Library operation to finish, then try deleting again."
            return
        }
        // Clips go for good, as the prompt says; Undo brings back the captures only.
        ClipboardHistoryModel.shared.delete(cards.compactMap(\.clipEntry))
        moveToTrash(cards.compactMap(\.captureItem))
    }

    /// Moves captures to the Trash with their History rows and a recording's bug report. Edit › Undo Move to Trash
    /// brings them back (bug 16). A Redo's move fills in `batch`, whose Undo is registered already.
    private func moveToTrash(_ targets: [CaptureLibraryItem], redone batch: TrashedBatch? = nil) {
        guard !targets.isEmpty else { batch?.moved = true; return }
        run("Moving to Trash…") {
            QuickLookPreviewPresenter.dismiss()
            var removedIDs: Set<UUID> = []
            var removedEntries: Set<String> = []
            var trashed: [TrashedCapture] = []
            var failures: [String] = []
            for item in targets {
                guard !CaptureLibraryOpenEditors.isEditing(item.ownedURL) else {
                    failures.append("\(item.title): close its editor before moving it to Trash.")
                    continue
                }
                do {
                    let promptRecordingID = item.session.flatMap { RecordingAgentPromptWriter.FileIdentity($0.directoryURL) }
                    var capture = TrashedCapture(item: item, files: try await CaptureLibraryFiles.trash(item))
                    removedIDs.formUnion(item.historyIDs)
                    removedEntries.insert(item.id)
                    if let session = item.session {
                        ScreenshotPreviewStack.shared.dismissRecordingSession(session.directoryURL)
                        if let promptRecordingID { capture.prompt = AgentPromptIndex.shared.trash(for: promptRecordingID) }
                    } else {
                        let cards = ScreenshotPreviewStack.shared.items.filter { $0.url.standardizedFileURL == item.fileURL.standardizedFileURL }
                        for card in cards { ScreenshotPreviewStack.shared.dismiss(id: card.id) }
                    }
                    trashed.append(capture)
                } catch { failures.append("\(item.title): \(error.localizedDescription)") }
            }
            await CaptureLibraryThumbnails.shared.remove(for: targets.filter { removedEntries.contains($0.id) }.map(\.ownedURL))
            let rows = ScreenshotHistoryStore.shared.removeTrashedItems(ids: removedIDs)
            self.selection.subtract(removedEntries)
            RecordingProjectStore.shared.reload()
            self.refresh()
            if !failures.isEmpty { self.errorMessage = failures.joined(separator: "\n\n") }
            if let batch { (batch.captures, batch.rows, batch.moved) = (trashed, rows, true) }
            else { self.registerTrashUndo(TrashedBatch(captures: trashed, rows: rows, moved: true)) }
        }
    }

    private func registerTrashUndo(_ batch: TrashedBatch) {
        guard !batch.captures.isEmpty, let undo = savedUndoManager else { return }
        undo.registerUndo(withTarget: self) { model in MainActor.assumeIsolated { model.undoTrash(batch) } }
        undo.setActionName("Move to Trash")
    }

    /// Undo and Redo of a Trash register what reverses them at once, while the manager is undoing or redoing (registered
    /// later, it would take that for a new action and drop the Redos after it), and do their work in order as soon as
    /// they can: an Undo once its Trash has moved, a Redo once the Library is free, as after an upload or an export.
    /// Neither is lost meanwhile.
    private func undoTrash(_ batch: TrashedBatch) {
        let back = PutBackCaptures()
        savedUndoManager?.registerUndo(withTarget: self) { model in MainActor.assumeIsolated { model.redoTrash(back) } }
        savedUndoManager?.setActionName("Move to Trash")
        afterTrashSteps(ready: { batch.moved }) {
            back.items = self.putBack(batch.captures, rows: batch.rows)
            back.done = true
        }
    }

    private func redoTrash(_ back: PutBackCaptures) {
        let batch = TrashedBatch()
        savedUndoManager?.registerUndo(withTarget: self) { model in MainActor.assumeIsolated { model.undoTrash(batch) } }
        savedUndoManager?.setActionName("Move to Trash")
        afterTrashSteps(ready: { back.done && !self.isBusy }) { self.moveToTrash(back.items, redone: batch) }
    }

    private func afterTrashSteps(ready: @escaping () -> Bool, _ step: @escaping () -> Void) {
        trashSteps.append((ready, step))
        runTrashSteps()
    }

    /// The waiting Undos and Redos of Move to Trash that can run now, in order; again whenever a Library operation ends.
    func runTrashSteps() {
        while let next = trashSteps.first, next.ready() {
            trashSteps.removeFirst()
            next.step()
        }
    }

    /// Undo of Move to Trash: each capture back where it was, with its edits, its History row as it was (name, tags,
    /// star and cloud link) and a recording's bug report, as far as the Trash still has them; says what it hasn't.
    /// Returns the captures that came back, which Redo moves to the Trash again.
    private func putBack(_ trashed: [TrashedCapture], rows: [ScreenshotHistoryItem]) -> [CaptureLibraryItem] {
        var back: [CaptureLibraryItem] = []
        var problems: [String] = []
        for capture in trashed {
            let missing = CaptureLibraryFiles.putBack(capture.files)
            guard FileManager.default.fileExists(atPath: capture.item.ownedURL.path) else {
                problems.append("\(capture.item.title): it’s no longer in the Trash, so it couldn’t be put back.")
                continue
            }
            back.append(capture.item)
            if !missing.isEmpty {
                let names = missing.map(\.lastPathComponent).joined(separator: ", ")
                problems.append("\(capture.item.title): came back without \(names), which the Trash no longer has.")
            }
            if let prompt = capture.prompt, !AgentPromptIndex.shared.putBack(prompt) {
                problems.append("\(capture.item.title): its bug report is no longer in the Trash.")
            }
        }
        let ids = Set(back.flatMap(\.historyIDs))
        ScreenshotHistoryStore.shared.restoreTrashedItems(rows.filter { ids.contains($0.id) })
        RecordingProjectStore.shared.reload()
        refresh()
        if !problems.isEmpty { errorMessage = problems.joined(separator: "\n\n") }
        return back
    }

    /// A right-click between the cards, on any Library page: Sort By, as the
    /// toolbar's sort menu offered it, then Refresh.
    func backgroundMenuItems(refresh: @escaping () -> Void) -> [LibraryMenuItem] {
        CaptureLibrarySort.allCases.map { order in
            LibraryMenuItem(title: order.title, isChecked: sortOrder == order) { self.sortOrder = order }
        } + [LibraryMenuItem(title: "Refresh", startsGroup: true, perform: refresh)]
    }

    func moveToSaved() { moveToSaved(selectedItems) }

    func moveToSaved(_ items: [CaptureLibraryItem]) {
        if let undo = saveCaptures(items) { registerSavedUndo(undo) }
    }

    func removeFromSaved(_ items: [CaptureLibraryItem]) {
        if let undo = unsaveCaptures(items) { registerSavedUndo(saved: false, undo) }
    }

    /// Stars captures, and screenshots by their History rows (`screenshots`: a clip's capture, which the Library may not
    /// have scanned yet). Returns what Undo and Redo apply, nil when nothing changed, for the caller to register: a star
    /// change that reaches clips too is one Undo.
    func saveCaptures(_ items: [CaptureLibraryItem], screenshots: Set<UUID> = []) -> (@MainActor (Bool) -> Void)? {
        guard !isBusy else { return nil }
        let targets = items.filter { !$0.isSaved }
        let requested = CaptureSavedTargets(ids: Set(targets.flatMap(\.historyIDs)).union(screenshots),
                                            projects: Set(targets.compactMap { $0.session?.projectMetadataURL }))
        let date = Date(timeIntervalSince1970: Date.now.timeIntervalSince1970.rounded(.down))
        do {
            let changed = try ScreenshotHistoryStore.shared.changeSaved(requested, from: nil, to: date)
            guard !changed.isEmpty else { return nil }
            refresh()
            return { [weak self] saved in
                do {
                    _ = try ScreenshotHistoryStore.shared.changeSaved(changed, from: saved ? nil : date, to: saved ? date : nil)
                } catch { self?.errorMessage = error.localizedDescription }
                self?.refresh()
            }
        } catch { errorMessage = error.localizedDescription }
        return nil
    }

    /// Takes the star off captures, and off screenshots by their History rows, as `saveCaptures` puts it on.
    func unsaveCaptures(_ items: [CaptureLibraryItem], screenshots: Set<UUID> = []) -> (@MainActor (Bool) -> Void)? {
        guard !isBusy else { return nil }
        let store = ScreenshotHistoryStore.shared
        let saved = items.filter(\.isSaved)
        // A recording's own mark is its project's when it has one: then it's the item's date.
        let projects = saved.reduce(into: [URL: Date]()) { projects, item in
            if let project = item.session?.projectMetadataURL, let date = item.savedAt { projects[project] = date }
        }
        var changed: [Date: CaptureSavedTargets] = [:]
        let ids = Set(saved.flatMap(\.historyIDs)).union(screenshots)
        for (date, targets) in CaptureSavedTargets.byDate(rows: store.items, ids: ids, projects: projects) {
            do {
                let done = try store.changeSaved(targets, from: date, to: nil)
                if !done.isEmpty { changed[date] = done }
            } catch { errorMessage = error.localizedDescription }
        }
        refresh()
        guard !changed.isEmpty else { return nil }
        return { [weak self] saved in
            for (date, targets) in changed {
                do { _ = try store.changeSaved(targets, from: saved ? nil : date, to: saved ? date : nil) }
                catch { self?.errorMessage = error.localizedDescription }
            }
            self?.refresh()
        }
    }

    /// The star on a card or in the inspector.
    func toggleSaved(_ item: CaptureLibraryItem) {
        if item.isSaved { removeFromSaved([item]) } else { moveToSaved([item]) }
    }

    /// The captures' right-click menu: the shared actions, then the
    /// selected capture's cloud actions, which moved here from the
    /// inspector's bar, then Move to Trash.
    func menuItems(selected count: Int) -> [LibraryMenuItem] {
        var items = CaptureLibraryAction.menu(selected: count, perform: perform)
        // A recording's copy is never optimized, so its original is its Copy.
        if selectedItems.allSatisfy(\.isVideo) { items.removeAll { $0.title == CaptureLibraryAction.copyOriginal.rawValue } }
        if count == 1, let item = selectedItems.first, item.isVideo,
           let export = items.firstIndex(where: { $0.title == CaptureLibraryAction.export.rawValue }) {
            let session = item.session
            let folder = session.flatMap(AgentPromptIndex.shared.folder(for:))
            let recording = RecordingMenuItem.menu(hasSession: session != nil, hasBugReport: folder != nil,
                                                   rexInstalled: Rex.installed != nil)
            items.insert(contentsOf: recording.map { entry in
                switch entry {
                case .exportGIF: LibraryMenuItem(title: entry.rawValue, isEnabled: !isBusy) { self.exportGIF(item) }
                case .exportBugReport: LibraryMenuItem(title: entry.rawValue, isEnabled: !isBusy) { self.exportAgentPrompt(item) }
                case .sendToRex:
                    LibraryMenuItem(title: entry.rawValue, isEnabled: !isBusy, performOnCard: { card in
                        LibraryRexAgents.show(on: card) { self.sendBugReport(item, to: $0) }
                    }) {}
                case .exportGuide:
                    LibraryMenuItem(title: entry.rawValue, isEnabled: !isBusy) { if let session { self.exportGuide(session) } }
                case .showBugReport:
                    LibraryMenuItem(title: entry.rawValue) { if let folder { NSWorkspace.shared.activateFileViewerSelecting([folder]) } }
                }
            }, at: export + 1)
        }
        if count == 1, let item = selectedItems.first,
           item.hasEdits || item.hasDraft || ScreenshotHistoryStore.keepsDifferentOriginal(for: item.fileURL),
           let rename = items.firstIndex(where: { $0.title == CaptureLibraryAction.rename.rawValue }) {
            items.insert(LibraryMenuItem(title: "Revert to Original…", isEnabled: !isBusy) { self.requestRevert(item) }, at: rename + 1)
        }
        // Beside Share…, with Rex installed, for pictures only: a recording's is after Export Bug Report, above.
        let pictures = selectedItems
        if Rex.installed != nil, !pictures.isEmpty, pictures.allSatisfy({ !$0.isVideo }),
           let share = items.firstIndex(where: { $0.title == CaptureLibraryAction.share.rawValue }) {
            items.insert(LibraryMenuItem(title: "Send to Rex…", performOnCard: { card in
                LibraryRexAgents.show(on: card) { self.sendToRex(pictures, to: $0) }
            }) {}, at: share + 1)
        }
        let trash = items.removeLast()
        items += optimizeMenuItems()
        let selected = selectedItems
        if selected.contains(where: { !$0.isSaved }) {
            items.append(LibraryMenuItem(title: LibrarySaveStar.title(isSaved: false), isEnabled: !isBusy, startsGroup: true) {
                self.moveToSaved()
            })
        }
        if selected.contains(where: \.isSaved) {
            items.append(LibraryMenuItem(title: LibrarySaveStar.title(isSaved: true), isEnabled: !isBusy,
                                         startsGroup: !selected.contains { !$0.isSaved }) { self.removeFromSaved(selected) })
        }
        items += cloudMenuItems()
        items.append(trash)
        return items
    }

    /// Asks first, since there's no Undo here. A capture open in an editor
    /// is brought forward instead, to revert there with File › Revert To.
    func requestRevert(_ item: CaptureLibraryItem) {
        if CaptureLibraryOpenEditors.isEditing(item.ownedURL) {
            perform(.edit)
        } else {
            pendingRevert = item
        }
    }

    /// The capture as captured, or a recording as a new one opens. Its name,
    /// tags and cloud link stay, and an uploaded copy isn't touched.
    func revertPendingItem() {
        guard let item = pendingRevert else { return }
        pendingRevert = nil
        run("Reverting…") {
            let recordingIsOpen = item.session.map {
                StudioProjectRegistry.shared.hasLoadedEditor(for: $0.directoryURL)
            } ?? false
            guard !recordingIsOpen, !CaptureLibraryOpenEditors.isEditing(item.ownedURL) else {
                throw CocoaError(.fileWriteNoPermission, userInfo: [
                    NSLocalizedDescriptionKey: "Close the capture's editor before reverting it."
                ])
            }
            if let session = item.session {
                try session.removeEdits()
                RecordingProjectStore.shared.reload()
            } else {
                try ScreenshotHistoryStore.shared.revertToOriginal(displayURL: item.fileURL)
            }
            self.refresh()
        }
    }

    private func cloudMenuItems() -> [LibraryMenuItem] {
        let selected = selectedItems
        if selected.count > 1 {
            guard CloudUploader.shared.isConfigured,
                  CloudGalleryAPI.canShare(count: selected.count, includesRecording: selected.contains(where: \.isVideo)) else { return [] }
            let supported = CloudLibraryModel.shared.supportsGalleries
            return [
                LibraryMenuItem(title: "Share to Cloud…", isEnabled: !isBusy && supported, startsGroup: true,
                                subtitle: supported ? nil : "Update your Worker to share galleries") {
                    self.pendingGallery = selected
                },
            ]
        }
        guard selected.count == 1, let item = selected.first else { return [] }
        if let link = item.cloudURL {
            return [
                LibraryMenuItem(title: "Copy Link", startsGroup: true) { self.copyLink(item) },
                LibraryMenuItem(title: "Open Shared Capture", isEnabled: URL(string: link) != nil) {
                    CloudShareLinks.open(link)
                },
                LibraryMenuItem(title: "Delete from Cloud…", isEnabled: !isBusy) { self.pendingCloudDelete = item },
            ]
        }
        guard CloudUploader.shared.isConfigured else { return [] }
        return [
            LibraryMenuItem(title: "Share to Cloud…", isEnabled: !isBusy, startsGroup: true) {
                self.pendingCloudUpload = item
            },
        ]
    }

    func copyLink(_ item: CaptureLibraryItem) {
        guard let link = item.cloudURL else { return }
        CloudShareLinks.copy([link], feedback: actionFeedback)
    }

    func upload(_ item: CaptureLibraryItem, options: CloudUploadOptions) {
        guard !isBusy else { return }
        run("Uploading…") {
            let source = LibraryUploadSource.capture(item, url: item.fileURL)
            defer { self.uploadingItemID = nil }
            let result: CloudUploadResult
            do {
                result = try await source.upload(options: options, title: options.trimmedTitleOrNil) {
                    self.uploadingItemID = $0
                }
            } catch is CancellationError {
                return
            }
            CloudShareLinks.copy(result.url, options: options, omittingNarration: result.omitsNarration,
                                 feedback: self.actionFeedback)
            self.refresh()
        }
    }

    /// Several images behind one link. Each image goes up fresh, even one shared before;
    /// a card without a link gets its image's page, which links back to the gallery.
    func shareGallery(_ items: [CaptureLibraryItem], options: CloudUploadOptions) {
        guard !isBusy, let share = CloudGalleryShare.configured() else { return }
        let total = items.count
        run("Uploading 1 of \(total)…") {
            let dock = DockExportProgressCoordinator.shared.start()
            defer { DockExportProgressCoordinator.shared.finish(dock) }
            let shared = try await share.share(
                items.map { CloudGalleryShare.Image(fileURL: $0.fileURL, title: $0.title) },
                settings: .init(title: options.trimmedTitleOrNil, expiresAt: options.expiry.date(), password: options.password,
                                socialEnabled: options.socialEnabled, allowAnonymousComments: options.allowAnonymousComments)
            ) { index in
                self.operationTitle = "Uploading \(index + 1) of \(total)…"
                DockExportProgressCoordinator.shared.update(dock, progress: Double(index) / Double(total))
            }
            for (item, uploaded) in zip(items, shared.items) where item.cloudURL == nil {
                if let id = item.historyIDs.first { ScreenshotHistoryStore.shared.setLibraryCloudURL(id: id, cloudURL: uploaded.url) }
            }
            CloudShareLinks.copy([shared.gallery.url])
            self.showLinkCopied(shared.gallery.url)
            CloudLibraryModel.shared.refresh()
            self.refresh()
        }
    }

    /// The status bar's "Link Copied", as the editors show after sharing.
    private func showLinkCopied(_ link: String) {
        copiedLink = link
        Task {
            try? await Task.sleep(for: .seconds(8))
            if self.copiedLink == link { self.copiedLink = nil }
        }
    }

    func deleteCloudCopy(_ item: CaptureLibraryItem) {
        guard let link = item.cloudURL, !isBusy else { return }
        run("Deleting cloud copy…") {
            try await CloudUploader.shared.deleteFromCloud(link: link)
            for id in item.historyIDs { ScreenshotHistoryStore.shared.setLibraryCloudURL(id: id, cloudURL: nil) }
            // The Uploads page lists it again, without the upload or with its gallery shrunk; a clip's link to it goes too.
            CloudLibraryModel.shared.refresh()
            CloudLibraryModel.shared.refreshCommentsAndLikes()
            self.refresh()
        }
    }

    func export(_ items: [LibrarySavedCard]) {
        let panel = NSOpenPanel()
        panel.title = "Export"
        panel.message = "Choose a folder for \(items.count == 1 ? "this item" : "these \(items.count) items")."
        panel.prompt = "Export"
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.begin { response in
            guard response == .OK, let directory = panel.url else { return }
            self.run("Exporting…") {
                var exported: [URL] = []
                var failures: [String] = []
                for item in items {
                    do {
                        for value in try await item.transferValues() {
                            exported.append(try await Task.detached(priority: .userInitiated) { try value.write(to: directory) }.value)
                        }
                        if let capture = item.captureItem, capture.isVideo { ScreenshotPreviewStack.shared.dismissVideo(for: capture.ownedURL) }
                    } catch { failures.append(error.localizedDescription) }
                }
                if !exported.isEmpty { NSWorkspace.shared.activateFileViewerSelecting(exported) }
                if !failures.isEmpty { self.errorMessage = failures.joined(separator: "\n\n") }
                self.refresh()
            }
        }
    }

    /// A recording as a GIF, with the GIF settings last confirmed in the
    /// Studio's export options (sd-ahk).
    private func exportGIF(_ item: CaptureLibraryItem) {
        let panel = NSSavePanel()
        panel.title = "Export as GIF"
        panel.allowedContentTypes = [.gif]
        panel.nameFieldStringValue = (item.name as NSString).deletingPathExtension + ".gif"
        panel.canCreateDirectories = true
        panel.begin { response in
            guard response == .OK, let destination = panel.url else { return }
            self.run("Exporting GIF…") {
                let movie = try await RecordingDeliverable.resolve(for: item.fileURL)
                let settings = RecordingExportPreferences.lastSettings
                // Written beside the destination, then renamed over it, so a failure leaves no half GIF.
                let staging = destination.deletingLastPathComponent().appendingPathComponent(".\(UUID().uuidString).gif")
                defer { try? FileManager.default.removeItem(at: staging) }
                try await RecordingGIFExport.write(movie: movie, to: staging, frameRate: settings.effectiveGIFFrameRate,
                                                   width: settings.effectiveGIFWidth)
                try ScreenshotFileActions.installExport(from: staging, at: destination)
                ScreenshotPreviewStack.shared.dismissVideo(for: item.ownedURL)
                NSWorkspace.shared.activateFileViewerSelecting([destination])
            }
        }
    }

    private func exportAgentPrompt(_ item: CaptureLibraryItem) {
        guard !isBusy, let session = item.session else { return }
        run("Exporting bug report…") { _ = try await self.writeAgentPrompt(session, id: item.id) }
    }

    private func exportGuide(_ session: RecordingSession) {
        run("Exporting guide…") { _ = try await RecordingStepsExport.exportGuide(session: session) }
    }

    /// A Bug report take, as soon as it stops (the Library may not be open), or an agent's
    /// export, which leaves Finder alone. An export failure appears in `errorMessage`.
    func exportBugReport(_ session: RecordingSession, reveals: Bool = true,
                         shouldPublish: @escaping @MainActor @Sendable () -> Bool = { true }) async -> URL? {
        // One Library operation at a time, as from its menus: Trash or another export waits, and the status bar shows it.
        while isBusy {
            guard shouldPublish(), !Task.isCancelled else { return nil }
            try? await Task.sleep(for: .milliseconds(250))
        }
        guard shouldPublish(), !Task.isCancelled else { return nil }
        operationTitle = "Exporting bug report…"
        defer { operationTitle = nil }
        do {
            return try await writeAgentPrompt(session, id: "recording:" + session.directoryURL.standardizedFileURL.path,
                                              reveals: reveals, shouldPublish: shouldPublish)
        } catch is AgentApprovalEnded {
            return nil
        } catch {
            errorMessage = error.localizedDescription
            return nil
        }
    }

    private func writeAgentPrompt(_ session: RecordingSession, id: String, reveals: Bool = true, copiesReadLine: Bool = true,
                                  shouldPublish: @escaping @MainActor @Sendable () -> Bool = { true }) async throws -> URL {
        let document = try RecordingSessionRenderer.documentForDelivery(for: session)
        let export = AgentPromptExportProgress(id: id)
        agentPromptExport = export
        defer { if agentPromptExport === export { agentPromptExport = nil } }
        let folder = try await RecordingAgentPromptExport.write(session: session, document: document,
                                                                to: RecordingAgentPromptWriter.centralDirectory(),
                                                                shouldPublish: shouldPublish) { progress in
            Task { @MainActor in export.progress = progress }
        }
        guard shouldPublish() else { throw AgentApprovalEnded() }
        RecordingAgentPromptExport.finished(folder, reveals: reveals, copiesReadLine: copiesReadLine)
        savedAgentPrompt = folder
        // Outside the operation, so the Library isn't busy while the mark shows.
        Task {
            try? await Task.sleep(for: .seconds(8))
            if self.savedAgentPrompt == folder { self.savedAgentPrompt = nil }
        }
        return folder
    }

    /// The circle on a recording's card: a stale prompt exports again, another
    /// recording's becomes the one ⌃⌥⌘P sends, and the current one's Read line is copied.
    func useAgentPrompt(_ item: CaptureLibraryItem) {
        guard !isBusy, let session = item.session, let state = AgentPromptIndex.shared.state(for: item) else { return }
        switch state {
        case .stale: exportAgentPrompt(item)
        case .available:
            do { try AgentPromptIndex.shared.makeCurrent(session) } catch { errorMessage = error.localizedDescription }
        case .current:
            if let folder = AgentPromptIndex.shared.folder(for: session) { RecordingAgentPromptExport.copyReadLine(folder) }
        }
    }

    /// Why a Send to Rex can't start now: one thing at a time, and the Library is at work on another.
    var rexBusy: String? { operationTitle.map { "The Library is busy: \($0)" } }

    /// The right-click menu's Send to Rex…: a copy of each picture, in the Library's order, and the message
    /// into the agent's prompt, then Return there, or once the agent is ready.
    func sendToRex(_ pictures: [CaptureLibraryItem], to agent: RexAgent) {
        guard Rex.installed != nil, !pictures.isEmpty else { return }
        let message = rexMessage.trimmingCharacters(in: .whitespacesAndNewlines)
        run("Sending to Rex…") {
            do {
                // The agent gets copies of its own, never the Library's files, kept until the send goes.
                let copies = try ClipboardFiles.withClipboardSnapshots(of: pictures.map(\.fileURL)) { $0 }
                try await RexOutbox.shared.submit(RexHeldSend(agent: agent, pictures: copies, message: message))
            } catch {
                throw Rex.Failure("Couldn’t send to Rex: \(error.localizedDescription)")
            }
            self.rexMessage = ""
        }
    }

    /// The Clipboard's Send to Rex… (sd-h6o3): image clips as copies of their own, as the Library's pictures go, and a
    /// text clip as the message, with what was typed in the list after it.
    func sendClipsToRex(_ send: ClipboardRexSend, to agent: RexAgent) {
        guard Rex.installed != nil else { return }
        let message = send.message(typed: rexMessage.trimmingCharacters(in: .whitespacesAndNewlines))
        run("Sending to Rex…") {
            do {
                var pictures: [URL] = []
                if case .pictures(let clips) = send { pictures = try clips.map { try $0.imageSnapshot() } }
                try await RexOutbox.shared.submit(RexHeldSend(agent: agent, pictures: pictures, message: message))
            } catch {
                throw Rex.Failure("Couldn’t send to Rex: \(error.localizedDescription)")
            }
            self.rexMessage = ""
        }
    }

    /// A recording's right-click Send to Rex… (sd-zgar): its bug report's Read line, as the circle sends it, and the
    /// list's message. Where it has no bug report yet, or one older than its last edit, the report is exported first,
    /// without Finder, and without the clipboard, which keeps what the owner copied (Sol's review).
    func sendBugReport(_ item: CaptureLibraryItem, to agent: RexAgent) {
        guard Rex.installed != nil, let session = item.session else { return }
        let message = rexMessage.trimmingCharacters(in: .whitespacesAndNewlines)
        let current = AgentPromptIndex.shared.folder(for: session)
        let exports = RecordingMenuItem.exportsBeforeSending(hasBugReport: current != nil,
                                                             stale: AgentPromptIndex.shared.state(for: item) == .stale)
        run(exports ? "Exporting bug report…" : "Sending to Rex…") {
            let folder = exports ? try await self.writeAgentPrompt(session, id: item.id, reveals: false, copiesReadLine: false) : current
            guard let folder else { return }
            self.operationTitle = "Sending to Rex…"
            do {
                try await RexOutbox.shared.submit(RexHeldSend(agent: agent, prompt: folder, message: message))
            } catch {
                throw Rex.Failure("Couldn’t send to Rex: \(error.localizedDescription)")
            }
            self.rexMessage = ""
        }
    }

    /// The circle's list: sends the recording's Read line, and a message with it, to an agent in a Rex pane, now
    /// or once the agent is ready. `sent` runs once it is there or held, so the message stays for another try
    /// after a failure.
    func sendAgentPrompt(_ item: CaptureLibraryItem, message: String, to agent: RexAgent, sent: @escaping @MainActor () -> Void) {
        guard Rex.installed != nil, let session = item.session,
              let folder = AgentPromptIndex.shared.folder(for: session) else { return }
        run("Sending to Rex…") {
            do {
                try await RexOutbox.shared.submit(RexHeldSend(
                    agent: agent, prompt: folder, message: message.trimmingCharacters(in: .whitespacesAndNewlines)))
            } catch {
                throw Rex.Failure("Couldn’t send to Rex: \(error.localizedDescription)")
            }
            sent()
        }
    }

    func run(_ title: String, operation: @escaping @MainActor () async throws -> Void) {
        guard !isBusy else { return }
        operationTitle = title
        Task {
            defer {
                operationTitle = nil
                runTrashSteps()
            }
            do { try await operation() }
            catch { errorMessage = error.localizedDescription }
        }
    }
}

nonisolated enum CaptureLibraryFiles {
    static func export(_ source: URL, name: String, to directory: URL) throws -> URL {
        try export(name: name, ext: source.pathExtension, to: directory) {
            try FileManager.default.copyItem(at: source, to: $0)
        }
    }

    static func fileName(_ name: String, ext: String, suffix: Int = 0) -> String {
        let safe = name.replacingOccurrences(of: "/", with: "-").replacingOccurrences(of: ":", with: "-")
        let stem = (safe as NSString).pathExtension.lowercased() == ext.lowercased()
            ? (safe as NSString).deletingPathExtension : safe
        let base = stem.isEmpty || stem == "." || stem == ".." ? "Untitled" : stem
        let result = suffix == 0 ? base : "\(base) \(suffix)"
        return ext.isEmpty ? result : result + "." + ext
    }

    static func export(name: String, ext: String, to directory: URL, write: (URL) throws -> Void) throws -> URL {
        for suffix in 0..<10_000 {
            let destination = directory.appendingPathComponent(fileName(name, ext: ext, suffix: suffix))
            if FileManager.default.fileExists(atPath: destination.path) { continue }
            try write(destination)
            return destination
        }
        throw CocoaError(.fileWriteFileExists)
    }

    @MainActor private(set) static var movingToTrash: Set<URL> = []

    /// Moves one file or folder to the Trash and returns where it went. Every Trash of a capture, from the Library or
    /// a preview card, and of its bug report goes through this. Checks point it at a folder of their own, as they swap
    /// `FailureAlert.presenter`.
    @MainActor static var moveToTrash: @Sendable (URL) throws -> URL? = { url in
        var destination: NSURL?
        try FileManager.default.trashItem(at: url, resultingItemURL: &destination)
        return destination.map { $0 as URL }
    }

    /// Where each file of a capture was, and where the Trash put it, the capture's own image or package first.
    typealias Moved = [(original: URL, trashed: URL)]

    @MainActor @discardableResult
    static func trash(_ item: CaptureLibraryItem, moveToTrash: (@Sendable (URL) throws -> URL?)? = nil) async throws -> Moved {
        let key = item.fileURL.standardizedFileURL
        guard movingToTrash.insert(key).inserted else { throw POSIXError(.EBUSY) }
        defer { movingToTrash.remove(key) }
        let move = moveToTrash ?? Self.moveToTrash
        let urls = item.ownedFileURLs
        return try await Task.detached(priority: .userInitiated) { try moveFiles(urls, moveToTrash: move) }.value
    }

    /// Moves every one of these that exists to the Trash, or none. Earlier moves are rolled back if any sidecar can't
    /// be moved, so the caller keeps the row until every existing part of the capture is safely in Trash.
    @discardableResult
    static func moveFiles(_ urls: [URL], moveToTrash: (URL) throws -> URL?) throws -> Moved {
        var moved: Moved = []
        do {
            for url in urls where FileManager.default.fileExists(atPath: url.path) {
                if let destination = try moveToTrash(url) { moved.append((url, destination)) }
            }
        } catch {
            for (original, trashed) in moved.reversed() { try? FileManager.default.moveItem(at: trashed, to: original) }
            throw error
        }
        return moved
    }

    /// Undo of a Trash: moves the files back where they were, those the Trash still has; none when the first, the
    /// capture's own image or package, isn't there, so no edit comes back without its picture. A file already put
    /// back, from Finder, counts as back. Returns the places still empty.
    static func putBack(_ moved: Moved) -> [URL] {
        let files = FileManager.default
        if let first = moved.first, files.fileExists(atPath: first.original.path) || files.fileExists(atPath: first.trashed.path) {
            for (original, trashed) in moved where !files.fileExists(atPath: original.path) {
                try? files.moveItem(at: trashed, to: original)
            }
        }
        return moved.map(\.original).filter { !files.fileExists(atPath: $0.path) }
    }
}

/// What one Move to Trash moved, for its Undo. A Redo's is registered before its move and filled in when it ends.
final class TrashedBatch {
    var captures: [TrashedCapture]
    var rows: [ScreenshotHistoryItem]
    var moved: Bool

    init(captures: [TrashedCapture] = [], rows: [ScreenshotHistoryItem] = [], moved: Bool = false) {
        (self.captures, self.rows, self.moved) = (captures, rows, moved)
    }
}

/// What an Undo of Move to Trash put back, for its Redo, filled in once it has.
final class PutBackCaptures {
    var items: [CaptureLibraryItem] = []
    var done = false
}

/// A capture the Library's Move to Trash moved, with what Undo needs to bring it back.
struct TrashedCapture {
    let item: CaptureLibraryItem
    let files: CaptureLibraryFiles.Moved
    var prompt: AgentPromptIndex.TrashedPrompt? = nil
}

/// A Library action must not move a package out from under an editor that can
/// autosave into it. Reference counts also cover multiple windows for one file.
@MainActor
enum CaptureLibraryOpenEditors {
    private static var urls: [URL: Int] = [:]
    static func add(_ url: URL) { urls[url.standardizedFileURL, default: 0] += 1 }
    static func remove(_ url: URL) {
        let key = url.standardizedFileURL
        let count = (urls[key] ?? 0) - 1
        if count <= 0 { urls.removeValue(forKey: key) } else { urls[key] = count }
        // The last editor on this capture closed: its image can be optimized now.
        if count <= 0 { CaptureOptimizer.editingChanged(key, closed: true) }
    }
    static func contains(_ url: URL) -> Bool {
        let path = url.standardizedFileURL.path
        return urls.keys.contains { $0.path == path || $0.path.hasPrefix(path + "/") }
    }

    /// Whether an editor has this file open, or the package it lives in: a
    /// recording's card points at a file inside the package Studio opened.
    static func isEditing(_ url: URL) -> Bool {
        let path = url.standardizedFileURL.path
        return contains(url) || urls.keys.contains { path.hasPrefix($0.path + "/") }
    }
}

struct CaptureLibraryEditorRegistration: ViewModifier {
    let url: URL?
    @State private var registered: URL?
    func body(content: Content) -> some View {
        content
            .onAppear { update(url) }
            .onChange(of: url) { _, new in update(new) }
            .onDisappear { update(nil) }
    }
    private func update(_ new: URL?) {
        guard registered != new else { return }
        let released = registered
        registered = new
        if let new {
            CaptureLibraryOpenEditors.add(new)
            ClipboardHistoryModel.editorOpened(new)
        }
        if let released {
            CaptureLibraryOpenEditors.remove(released)
            // A clipboard image's copy lives only as long as an editor has it open (Astra R5-2).
            ClipboardHistoryModel.clearEditCopies()
        }
    }
}

/// An in-place edit of one capture's name, on its card or in the inspector.
struct CaptureRenameSession: Equatable {
    enum Location { case card, inspector }
    let id: String
    var location: Location
    var draft: String
}

/// Edits a capture's name in place while the model's rename session is on
/// this field. Return or clicking away saves; Esc cancels.
struct CaptureNameField: View {
    let id: String
    let location: CaptureRenameSession.Location
    let font: Font
    /// Shown while the field is empty: the date the capture falls back to.
    let placeholder: String
    @FocusState private var isFocused: Bool

    private var model: CaptureLibraryModel { .shared }

    var body: some View {
        TextField("Name", text: Binding(
            get: { ownsSession ? model.renameSession?.draft ?? "" : "" },
            set: { if ownsSession { model.renameSession?.draft = $0 } }
        ), prompt: Text(placeholder))
        .textFieldStyle(.plain)
        .font(font)
        .focused($isFocused)
        .onSubmit { model.commitRename(id, at: location) }
        .onExitCommand { model.cancelRename(id, at: location) }
        .onChange(of: isFocused) { _, focused in
            if !focused { model.commitRename(id, at: location) }
        }
        .onAppear {
            // Only while this field still owns the session: Esc or a reused
            // card can end it before focus arrives.
            DispatchQueue.main.async {
                if ownsSession { isFocused = true }
            }
        }
    }

    private var ownsSession: Bool {
        model.renameSession?.id == id && model.renameSession?.location == location
    }
}

/// The right-click menu's Send to Rex…: the list of agents, on the card the menu was opened on.
enum LibraryRexAgents {
    static func show(on card: NSView?, send: @escaping (RexAgent) -> Void) {
        RexAgentPanel.shared.show(on: card, destination: .app) {
            LibraryRexAgentList { agent in
                RexAgentPanel.shared.close()
                send(agent)
            }
        }
    }
}

/// The inspector's Send to Rex: the Rex app's icon, as the editor's toolbar shows it, opening the same list as the
/// right-click menu's Send to Rex… under itself, and sending the same way.
struct LibraryRexButton: View {
    let pictures: [CaptureLibraryItem]
    let diameter: CGFloat
    @State private var anchor = RexAnchor()

    var body: some View {
        Button {
            LibraryRexAgents.show(on: anchor.view) { CaptureLibraryModel.shared.sendToRex(pictures, to: $0) }
        } label: {
            RexToolbarLabel()
                .frame(width: diameter, height: diameter)
                .contentShape(Circle())
                .background(RexAnchorProbe(anchor: anchor))
        }
        .buttonStyle(.plain)
        .help(pictures.count == 1 ? "Send to Rex" : "Send \(pictures.count) pictures to Rex")
    }
}

/// The list with the Library's own busy reason, read as it changes, and its message, or `message` for the Agent
/// Prompt circle's own.
struct LibraryRexAgentList: View {
    @Bindable private var model = CaptureLibraryModel.shared
    var message: Binding<String>?
    let send: (RexAgent) -> Void

    var body: some View {
        RexAgentPicker(message: message ?? $model.rexMessage, busy: model.rexBusy, onSend: send)
    }
}

/// The system Share sheet for Library items, opened from a right-click
/// menu, so it appears beside the pointer.
enum LibrarySharing {
    static func show(_ items: [Any]) {
        guard !items.isEmpty, let window = NSApp.keyWindow, let view = window.contentView else { return }
        let point = view.convert(window.convertPoint(fromScreen: NSEvent.mouseLocation), from: nil)
        let picker = NSSharingServicePicker(items: items)
        picker.show(relativeTo: NSRect(origin: point, size: .zero), of: view, preferredEdge: .minY)
    }

}

extension LibraryUploadSource where Capture == CaptureLibraryItem {
    func upload(options: CloudUploadOptions, title: String?, started: (UUID) -> Void = { _ in }) async throws -> CloudUploadResult {
        let history = ScreenshotHistoryStore.shared
        let target = try await identity { item in
            if let id = item.historyIDs.first { return id }
            if let session = item.session {
                let file = await history.importRecordingSession(session)
                if let id = history.item(for: file)?.id { return id }
            }
            throw CocoaError(.fileNoSuchFile, userInfo: [NSFilePathErrorKey: item.fileURL.path])
        }
        started(target.id)
        let result = try await CloudUploader.shared.upload(itemID: target.id, fileURL: url, title: title, titleIsSuggested: options.titleIsSuggested,
            socialEnabled: options.socialEnabled, expiresAt: options.expiry.date(), allowAnonymousComments: options.allowAnonymousComments,
            password: options.password, asFile: target.asFile, encrypt: options.encrypted)
        if case .capture(let item, _) = self {
            history.setLibraryCloudURL(id: target.id, cloudURL: result.url)
            if item.isVideo { ScreenshotPreviewStack.shared.dismissVideo(for: item.ownedURL) }
        }
        return result
    }
}

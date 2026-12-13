//
//  ScreenshotPreviewStack.swift
//  Screendrop
//

import AppKit
import Observation
import SwiftUI
import UniformTypeIdentifiers

@MainActor
@Observable
final class ScreenshotPreviewStack {
    static let shared = ScreenshotPreviewStack()

    private(set) var items: [ScreenshotPreviewItem] = []
    var hoveredItemID: ScreenshotPreviewItem.ID?
    var draggingItemID: ScreenshotPreviewItem.ID?
    var dismissingItemIDs: Set<ScreenshotPreviewItem.ID> = []
    private(set) var compressingItemIDs: Set<ScreenshotPreviewItem.ID> = []
    /// Recordings currently being flattened into a shareable deliverable.
    private(set) var preparingItemIDs: Set<ScreenshotPreviewItem.ID> = []
    private(set) var compressionResultBadges: [ScreenshotPreviewItem.ID: ScreenshotCompressionResult] = [:]
    /// The saving ("↓32%") a card shows for a moment after the copy made on capture was swapped for the
    /// optimized one.
    private(set) var optimizedNotes: [ScreenshotPreviewItem.ID: String] = [:]
    /// How long that note stays before it fades.
    static let optimizedNoteDuration: Duration = .seconds(2.5)
    var isExiting = false

    /// Items the user has explicitly engaged with via a high-intent action
    /// (Quick Look or opening an editor). Auto-close is cancelled for these,
    /// until the last editor closes (`editorsClosed`), so we never yank a
    /// capture out from under the user while they are working with it.
    private var engagedItemIDs: Set<ScreenshotPreviewItem.ID> = []
    private var autoCloseClock = PreviewAutoCloseClock<ScreenshotPreviewItem.ID>()

    /// When true the overlay is tucked into a small "peek" tab at the bottom
    /// edge instead of showing the full stack. The overlay window itself stays
    /// visible the whole time - this only changes what it renders. Used while an
    /// editor is open and when the user scrolls the stack down to hide it.
    var isCollapsed = false

    /// Screen-space (SwiftUI `.global`) frames of the currently interactive
    /// elements (cards, or the peek tab). The overlay's hosting view reads these
    /// to pass mouse events through every other (transparent) region so the
    /// always-on panel never blocks the windows beneath it.
    var interactiveRects: [CGRect] = []

    @ObservationIgnored private var overlayExitTask: Task<Void, Never>?
    @ObservationIgnored private var compressionTasks: [ScreenshotPreviewItem.ID: Task<Void, Never>] = [:]
    @ObservationIgnored private var compressionBadgeTasks: [ScreenshotPreviewItem.ID: Task<Void, Never>] = [:]
    @ObservationIgnored private var optimizedNoteTasks: [ScreenshotPreviewItem.ID: Task<Void, Never>] = [:]
    private var visibleCapacity: Int?
    @ObservationIgnored private var pendingImageTasks: [ScreenshotPreviewItem.ID: Task<Void, Never>] = [:]

    var hasPendingImageSaves: Bool { !pendingImageTasks.isEmpty }

    func waitForPendingImageSaves() async {
        for task in Array(pendingImageTasks.values) {
            await task.value
        }
    }

    var itemIDs: [ScreenshotPreviewItem.ID] {
        items.map(\.id)
    }

    var hoveredItem: ScreenshotPreviewItem? {
        guard let hoveredItemID else { return nil }
        return items.first { $0.id == hoveredItemID }
    }

    /// Items in the stack whose only copy is lost when the app quits: not
    /// saved, and not kept in the Library (a capture that failed to import
    /// stays in the temporary directory).
    var unsavedItems: [ScreenshotPreviewItem] {
        let library = ScreendropStorage.applicationSupportDirectory.standardizedFileURL.path + "/"
        return items.filter { $0.autoSavedURL == nil && !$0.url.standardizedFileURL.path.hasPrefix(library) }
    }

    /// Whether the image went on the clipboard: false when something newer got there while it was read. The turn is
    /// the one a card's Copy took when it was clicked, if it was one (`OptimizedImageCopy.takeTurn`).
    @ObservationIgnored private let copyImage: (URL, OptimizedImageCopy.Turn?) async throws -> Bool
    @ObservationIgnored private let presentFailure: @MainActor (String, Error) -> Void
    @ObservationIgnored private let presentAutomaticFailure: @MainActor (String, Error) -> Void

    init(
        copyImage: @escaping (URL, OptimizedImageCopy.Turn?) async throws -> Bool = {
            try await ScreenshotFileActions.copyImageToClipboard(from: $0, turn: $1)
        },
        presentFailure: @escaping @MainActor (String, Error) -> Void = {
            FailureAlert.present(message: $0, error: $1)
        },
        presentAutomaticFailure: @escaping @MainActor (String, Error) -> Void = { title, error in
            guard !(error is CancellationError) else { return }
            CaptureTextFeedbackPresenter.shared.showFailed(
                title,
                detail: error.localizedDescription,
                displayID: ActiveDisplayResolver.activeDisplayID(preferPointer: true)
            )
        }
    ) {
        self.copyImage = copyImage
        self.presentFailure = presentFailure
        self.presentAutomaticFailure = presentAutomaticFailure
    }

    /// Tuck the overlay into the peek tab (no-op when there's nothing to show).
    func collapse() {
        guard !items.isEmpty, !isExiting else { return }
        isCollapsed = true
    }

    /// Expand the overlay back into the full stack.
    func expand() {
        guard !isExiting else { return }
        isCollapsed = false
    }

    /// The last editor closed: the stack leaves its tab, and the cards it was held for count down again, or they would
    /// stay until closed by hand (sd-8cr3).
    func editorsClosed() {
        expand()
        let held = engagedItemIDs
        engagedItemIDs.removeAll()
        held.forEach(scheduleAutoClose)
    }

    func add(url: URL) async {
        QuickLookPreviewPresenter.dismiss()

        if AfterCaptureActions.isEnabled(.showOverlay, for: .screenshot),
           let image = await CaptureLibraryThumbnails.shared.image(at: url) {
            var item = ScreenshotPreviewItem(url: url, previewImage: NSImage(cgImage: image, size: CGSize(width: image.width, height: image.height)))
            if AfterCaptureActions.isEnabled(.save, for: .screenshot) {
                item.autoSavedURL = await saveToDefaultLocationAsync(from: url)
            }
            prepareForInsertedPreview()
            items.insert(item, at: 0)
            await runAfterCaptureActions(type: .screenshot, url: url, itemID: item.id)
            scheduleAutoClose(id: item.id)
        } else {
            if AfterCaptureActions.isEnabled(.save, for: .screenshot) {
                _ = await saveToDefaultLocationAsync(from: url)
            }
            await runAfterCaptureActions(type: .screenshot, url: url, itemID: UUID())
        }
    }

    /// Shows a composed capture (such as a scrolling capture) and plays its sound
    /// as soon as an in-memory thumbnail is ready, while encoding PNG, importing into
    /// History, auto-saving, and copying run off the main actor.
    @discardableResult
    func addComposedCapture(_ image: CGImage, scale: CGFloat, displayID: CGDirectDisplayID?,
                            source: CaptureSource?, playSound: Bool) async -> URL? {
        QuickLookPreviewPresenter.dismiss()

        let destinationURL: URL
        do {
            destinationURL = try ScreenshotHistoryStore.shared.prepareUniqueHistoryURL(extension: "png")
        } catch {
            FailureAlert.present(message: "Scrolling capture couldn't be saved", error: error)
            return nil
        }

        let stagingURL = destinationURL.deletingLastPathComponent()
            .appendingPathComponent(".\(SukushoFileNames.prefix)-\(UUID().uuidString).png")
        let showsOverlay = AfterCaptureActions.isEnabled(.showOverlay, for: .screenshot)
        let thumb = showsOverlay
            ? await Task.detached(priority: .userInitiated) { ScreenshotManager.makePreviewThumbnail(of: image, maxPixelSize: 640) }.value
            : nil

        if playSound {
            CaptureFeedbackSound.play()
        }

        let itemID: UUID
        if showsOverlay, let previewCG = thumb ?? Optional(image) {
            let item = ScreenshotPreviewItem(
                url: destinationURL,
                previewImage: NSImage(cgImage: previewCG, size: CGSize(width: previewCG.width, height: previewCG.height))
            )
            itemID = item.id
            preparingItemIDs.insert(itemID)
            prepareForInsertedPreview()
            items.insert(item, at: 0)
            PreviewPanelPresenter.shared.show(displayID: displayID)
        } else {
            itemID = UUID()
        }

        pendingImageTasks[itemID] = Task { [weak self] in
            let savedOK = await Task.detached(priority: .userInitiated) {
                autoreleasepool {
                    guard ScreenshotManager.writePNG(image, to: stagingURL, scale: scale) != nil else { return false }
                    guard rename(stagingURL.path, destinationURL.path) == 0 else {
                        try? FileManager.default.removeItem(at: stagingURL)
                        return false
                    }
                    return true
                }
            }.value

            guard let self else { return }
            defer { self.pendingImageTasks[itemID] = nil }

            guard savedOK else {
                ScreenshotHistoryStore.shared.releaseReservedHistoryURL(destinationURL)
                self.preparingItemIDs.remove(itemID)
                if showsOverlay { self.removeImmediately(id: itemID) }
                FailureAlert.present(message: "Scrolling capture couldn't be saved", error: CocoaError(.fileWriteUnknown))
                return
            }

            ScreenshotHistoryStore.shared.registerImportedScreenshot(
                at: destinationURL,
                pixelSize: CGSize(width: image.width, height: image.height),
                source: source
            )
            if let thumb {
                await CaptureLibraryThumbnails.shared.seed(thumb, for: destinationURL)
            }
            self.preparingItemIDs.remove(itemID)

            if AfterCaptureActions.isEnabled(.save, for: .screenshot) {
                let savedURL = await self.saveToDefaultLocationAsync(from: destinationURL)
                if let index = self.items.firstIndex(where: { $0.id == itemID }) {
                    self.items[index].autoSavedURL = savedURL
                }
            }
            await self.runAfterCaptureActions(type: .screenshot, url: destinationURL, itemID: itemID)
            if self.items.contains(where: { $0.id == itemID }) {
                self.scheduleAutoClose(id: itemID)
            }
        }
        return destinationURL
    }

    /// Runs the non-save after-capture actions (copy / upload / annotate / pin /
    /// open editor). Save is handled by the caller so it can track the
    /// auto-saved URL on the preview item.
    private func runAfterCaptureActions(type: AfterCaptureType, url: URL, itemID: UUID) async {
        if AfterCaptureActions.isEnabled(.copy, for: type) {
            switch type {
            case .screenshot:
                await copyAfterCapture(url, itemID: itemID)
            case .recording:
                Task { _ = await copyVideoURLToClipboard(url, itemID: itemID) }
            }
        }

        if AfterCaptureActions.isEnabled(.upload, for: type) {
            autoUpload(itemID: itemID, url: url)
        }

        switch type {
        case .screenshot:
            if AfterCaptureActions.isEnabled(.annotate, for: type) {
                markEngaged(id: itemID)
                PreviewPanelPresenter.shared.onAnnotate?(url)
            }
            if AfterCaptureActions.isEnabled(.pin, for: type) {
                PinnedScreenshotPresenter.shared.pin(url: url)
            }
        case .recording:
            if AfterCaptureActions.isEnabled(.openVideoEditor, for: type) {
                markEngaged(id: itemID)
                PreviewPanelPresenter.shared.onEditVideo?(url)
            }
        }
    }

    private func autoUpload(itemID: UUID, url: URL) {
        guard CloudUploader.shared.isConfigured else { return }
        Task {
            do {
                // Automatic, unattended upload - no popover, just the
                // remembered comments/likes and expiry defaults.
                let result = try await CloudUploader.shared.upload(
                    itemID: itemID,
                    fileURL: url,
                    socialEnabled: CloudUploadPreferences.lastSocialEnabled,
                    expiresAt: CloudUploadPreferences.defaultExpiry.date()
                )
                CloudShareLinks.copy([result.url])
                ScreenshotHistoryStore.shared.setCloudURL(for: url, cloudURL: result.url)
            } catch {
                print("Auto cloud upload failed: \(error)")
            }
        }
    }

    func previewExistingImage(url: URL) async {
        guard let thumbnail = await CaptureLibraryThumbnails.shared.image(at: url) else {
            return
        }
        let image = NSImage(cgImage: thumbnail, size: CGSize(width: thumbnail.width, height: thumbnail.height))

        QuickLookPreviewPresenter.dismiss()

        if let index = items.firstIndex(where: { $0.url == url && $0.kind == .image }) {
            var item = items.remove(at: index)
            item.previewImage = image
            items.insert(item, at: 0)
            return
        }

        prepareForInsertedPreview()
        items.insert(ScreenshotPreviewItem(url: url, previewImage: image), at: 0)
    }

    func previewExistingVideo(url: URL) {
        QuickLookPreviewPresenter.dismiss()

        if let index = items.firstIndex(where: { $0.url == url && $0.kind == .video }) {
            let item = items.remove(at: index)
            items.insert(item, at: 0)
            return
        }

        let item = ScreenshotPreviewItem(
            url: url,
            previewImage: VideoPreviewImageLoader.placeholderImage(),
            kind: .video
        )
        let itemID = item.id
        prepareForInsertedPreview()
        items.insert(item, at: 0)

        Task {
            guard let thumbnail = await VideoPreviewImageLoader.thumbnail(at: url, maxPixelSize: 520),
                  let index = items.firstIndex(where: { $0.id == itemID }) else {
                return
            }
            items[index].previewImage = thumbnail
        }
    }

    func addVideo(url: URL) {
        QuickLookPreviewPresenter.dismiss()

        guard AfterCaptureActions.isEnabled(.showOverlay, for: .recording) else {
            if AfterCaptureActions.isEnabled(.save, for: .recording) {
                Task { _ = await saveVideoToDefaultLocation(from: url, itemID: nil) }
            }
            Task { await runAfterCaptureActions(type: .recording, url: url, itemID: UUID()) }
            return
        }

        let item = ScreenshotPreviewItem(
            url: url,
            previewImage: VideoPreviewImageLoader.placeholderImage(),
            kind: .video
        )
        let itemID = item.id

        // Saving an MP4 can involve a container rewrite, so the overlay is
        // shown first and the saved URL is attached when it lands rather than
        // holding the preview back behind file I/O.
        if AfterCaptureActions.isEnabled(.save, for: .recording) {
            Task {
                let savedURL = await saveVideoToDefaultLocation(from: url, itemID: itemID)
                guard let index = items.firstIndex(where: { $0.id == itemID }) else { return }
                items[index].autoSavedURL = savedURL
            }
        }

        prepareForInsertedPreview()
        items.insert(item, at: 0)
        Task { await runAfterCaptureActions(type: .recording, url: url, itemID: itemID) }
        scheduleAutoClose(id: itemID)

        Task {
            guard let thumbnail = await VideoPreviewImageLoader.thumbnail(at: url, maxPixelSize: 520),
                  let index = items.firstIndex(where: { $0.id == itemID }) else {
                return
            }

            items[index].previewImage = thumbnail
        }
    }

    /// Dismisses a preview card after the configured delay, unless the user is
    /// interacting with it (hovering, dragging, or uploading).
    private func scheduleAutoClose(id: ScreenshotPreviewItem.ID) {
        guard ScreendropPreferences.previewAutoCloseSeconds > 0 else { return }
        let seconds = ScreendropPreferences.previewAutoCloseSeconds
        autoCloseClock.start(id, seconds: Double(seconds), now: .now)
        Task {
            try? await Task.sleep(for: .seconds(Double(seconds)))
            autoCloseIfIdle(id: id)
        }
    }

    /// The pointer on the stack holds every card; leaving resumes each countdown (PreviewAutoCloseClock).
    func setStackHovered(_ isHovered: Bool) {
        if isHovered { autoCloseClock.pause(now: .now) } else { autoCloseClock.resume(now: .now) }
    }

    /// Marks an item as explicitly engaged (Quick Look / editor), cancelling its
    /// pending auto-close. Called from the high-intent action sites.
    func markEngaged(id: ScreenshotPreviewItem.ID) {
        engagedItemIDs.insert(id)
        autoCloseClock.forget(id)
    }

    private func autoCloseIfIdle(id: ScreenshotPreviewItem.ID) {
        // A high-intent action voids the transient-overlay contract: leave the
        // card on screen until the user dismisses it themselves.
        guard items.contains(where: { $0.id == id }), !engagedItemIDs.contains(id) else {
            autoCloseClock.forget(id)
            return
        }
        // Held while the stack is hovered, and then for the time it had left.
        if autoCloseClock.isPaused || (autoCloseClock.remaining(id, now: .now) ?? 0) > 0.05 {
            let wait = autoCloseClock.remaining(id, now: .now) ?? 0.5
            Task {
                try? await Task.sleep(for: .seconds(max(wait, 0.1)))
                autoCloseIfIdle(id: id)
            }
            return
        }

        // While Quick Look is on screen, don't auto-close *any* card. Removing a
        // background card collapses/tears down the floating overlay, which closes
        // the user's open Quick Look session. Defer until Quick Look is gone.
        if QuickLookPreviewPresenter.isShown
            || hoveredItemID == id
            || draggingItemID == id
            || compressingItemIDs.contains(id)
            || preparingItemIDs.contains(id)
            || CloudUploader.shared.uploadingItems.contains(id) {
            Task {
                try? await Task.sleep(for: .seconds(2))
                autoCloseIfIdle(id: id)
            }
            return
        }

        autoCloseClock.forget(id)
        dismiss(id: id)
    }

    func setHovered(_ id: ScreenshotPreviewItem.ID, isHovered: Bool) {
        if isHovered {
            hoveredItemID = id
        } else if hoveredItemID == id {
            hoveredItemID = nil
        }
    }

    func beginDrag(id: ScreenshotPreviewItem.ID) {
        QuickLookPreviewPresenter.dismiss()
        draggingItemID = id
    }

    func finishDrag(id: ScreenshotPreviewItem.ID) {
        if ScreendropPreferences.previewCloseAfterDragging {
            removeImmediately(id: id)
        } else {
            draggingItemID = nil
        }
    }

    func dismiss(id: ScreenshotPreviewItem.ID) {
        guard !isExiting else { return }
        guard items.contains(where: { $0.id == id }) else { return }
        guard !dismissingItemIDs.contains(id) else { return }

        // While the overlay is tucked into the peek tab the stack is off-screen,
        // so non-final removals happen silently behind the scenes. If this is
        // the last visible capture, animate the peek pill itself down first.
        guard !isCollapsed else {
            if isLastStableItem(id) {
                dismissOverlay()
                return
            }

            removeImmediately(id: id)
            return
        }

        QuickLookPreviewPresenter.dismiss()

        withAnimation(previewStackAnimation) {
            dismissingItemIDs.insert(id)
            if hoveredItemID == id {
                hoveredItemID = nil
            }

            if draggingItemID == id {
                draggingItemID = nil
            }
        }

        Task {
            try? await Task.sleep(for: .milliseconds(320))
            removeImmediately(id: id)
        }
    }

    /// Clears the whole stack by sliding the currently visible overlay surface
    /// below the screen before the panel tears down.
    func dismissAll() {
        dismissOverlay()
    }

    func setVisibleCapacity(_ capacity: Int) {
        guard capacity > 0, capacity < Int.max else { return }

        visibleCapacity = capacity
        dismissOverflowItems(visibleCapacity: capacity)
    }

    func dismissOverflowItems(visibleCapacity: Int) {
        guard visibleCapacity > 0 else { return }

        let stableItemCount = items.filter { !dismissingItemIDs.contains($0.id) }.count
        let overflowCount = stableItemCount - visibleCapacity
        dismissOldestStableItems(count: overflowCount)
    }

    private func prepareForInsertedPreview(preserving preservedID: ScreenshotPreviewItem.ID? = nil) {
        clearPendingOverlayExitForNewPreview()

        // A freshly captured (or re-previewed) item should always be visible,
        // so surface the full stack even if it was tucked into the peek tab.
        isCollapsed = false

        guard let visibleCapacity else { return }

        let stableItemCount = items.filter { !dismissingItemIDs.contains($0.id) }.count
        let overflowCount = stableItemCount + 1 - visibleCapacity
        dismissOldestStableItems(count: overflowCount, preserving: preservedID)
    }

    private func dismissOldestStableItems(count: Int, preserving preservedID: ScreenshotPreviewItem.ID? = nil) {
        guard count > 0 else { return }

        let overflowItems = items
            .reversed()
            .filter { !dismissingItemIDs.contains($0.id) && $0.id != preservedID }
            .prefix(count)

        for item in overflowItems {
            dismiss(id: item.id)
        }
    }

    func copyToClipboard(id: ScreenshotPreviewItem.ID, original: Bool = false) {
        guard !preparingItemIDs.contains(id), let item = items.first(where: { $0.id == id }) else { return }
        switch item.kind {
        case .image:
            // The copy's turn is taken now, as Copy is clicked, before the task starts: anything copied from here on
            // is newer, and this copy doesn't land after it (Astra, round 5).
            let turn = OptimizedImageCopy.shared.takeTurn()
            Task {
                defer { OptimizedImageCopy.shared.finish(turn) }
                guard await copyURLToClipboard(item.url, original: original, turn: turn, interactive: true) else { return }
                dismiss(id: id)
                showDone(original ? "Copied Original" : "Copied", detail: "The screenshot is on the clipboard.")
            }
        case .video:
            // Flattening can take a moment, so the card stays up showing
            // progress and only dismisses once the copy actually happened.
            Task {
                guard await copyVideoURLToClipboard(item.url, itemID: id) else { return }
                dismiss(id: id)
                showDone("Copied", detail: "The recording is on the clipboard.")
            }
        }
    }

    /// A card's Copy or Save closes it, so a toast says it worked, on the
    /// display the pointer clicked it on.
    private func showDone(_ title: String, detail: String) {
        CaptureTextFeedbackPresenter.shared.showDone(title, detail: detail,
                                                     displayID: ActiveDisplayResolver.activeDisplayID(preferPointer: true))
    }

    private func showSaved(_ file: URL) {
        showDone("Saved to \(FileManager.default.displayName(atPath: file.deletingLastPathComponent().path))",
                 detail: file.lastPathComponent)
    }

    func compress(id: ScreenshotPreviewItem.ID) {
        guard !preparingItemIDs.contains(id), let item = items.first(where: { $0.id == id }), item.kind == .image else { return }

        markEngaged(id: id)
        QuickLookPreviewPresenter.dismiss()
        compressionTasks[id]?.cancel()
        compressingItemIDs.insert(id)

        let sourceURL = item.url
        let quality = ScreenshotCompressionService.defaultJPEGQuality
        compressionTasks[id] = Task {
            do {
                try await Task.sleep(for: .milliseconds(120))
                let result = try await Task.detached(priority: .userInitiated) {
                    try ScreenshotCompressionService.compressToTemporaryJPEG(
                        sourceURL: sourceURL,
                        quality: quality
                    )
                }.value
                try Task.checkCancellation()

                compressionTasks[id] = nil
                compressingItemIDs.remove(id)
                await insertCompressedPreview(sourceID: id, result: result)
            } catch is CancellationError {
                compressionTasks[id] = nil
                compressingItemIDs.remove(id)
            } catch {
                compressionTasks[id] = nil
                compressingItemIDs.remove(id)
                presentFailure("The screenshot could not be compressed", error)
            }
        }
    }

    private func insertCompressedPreview(sourceID: ScreenshotPreviewItem.ID, result: ScreenshotCompressionResult) async {
        guard let thumbnail = await CaptureLibraryThumbnails.shared.image(at: result.outputURL), !Task.isCancelled else {
            return
        }
        let image = NSImage(cgImage: thumbnail, size: CGSize(width: thumbnail.width, height: thumbnail.height))

        var compressedItem = ScreenshotPreviewItem(url: result.outputURL, previewImage: image)
        let compressedID = compressedItem.id
        compressedItem.autoSavedURL = nil

        prepareForInsertedPreview(preserving: sourceID)

        let insertIndex = items.firstIndex { $0.id == sourceID } ?? 0
        withAnimation(previewStackAnimation) {
            items.insert(compressedItem, at: insertIndex)
            compressionResultBadges[compressedID] = result
        }
        scheduleCompressionBadgeRemoval(id: compressedID)
    }

    private func scheduleCompressionBadgeRemoval(id: ScreenshotPreviewItem.ID) {
        compressionBadgeTasks[id]?.cancel()
        compressionBadgeTasks[id] = Task {
            try? await Task.sleep(for: .seconds(2))
            guard !Task.isCancelled else { return }
            withAnimation(.easeOut(duration: 0.25)) {
                compressionResultBadges[id] = nil
            }
            compressionBadgeTasks[id] = nil
        }
    }

    /// Runs OCR on the item's image and copies the recognised text to the
    /// clipboard. No-op for videos or images without detectable text.
    func copyText(id: ScreenshotPreviewItem.ID) {
        guard !preparingItemIDs.contains(id), let item = items.first(where: { $0.id == id }), item.kind == .image else { return }
        CaptureTextFeedbackPresenter.shared.copyText(from: item.url)
    }

    /// Whether an editor has this capture open. Deleting it then would leave
    /// the editor saving into a file that is gone.
    func isOpenInEditor(id: ScreenshotPreviewItem.ID) -> Bool {
        guard let item = items.first(where: { $0.id == id }) else { return false }
        return CaptureLibraryOpenEditors.isEditing(item.url)
    }

    func deleteScreenshot(id: ScreenshotPreviewItem.ID) {
        guard !preparingItemIDs.contains(id), let item = items.first(where: { $0.id == id }), !isOpenInEditor(id: id) else { return }
        // Only the capture's own files: an export the card saved stays where it is, as the Library's Trash leaves
        // exports (bug 19). A move that fails keeps the capture, its row and its card, and says so.
        do {
            // The history store owns a Library capture's files, and moves them to the Trash.
            if try !ScreenshotHistoryStore.shared.delete(url: item.url) { try discard(item.url) }
        } catch {
            return presentFailure("The screenshot could not be moved to the Trash", error)
        }

        dismiss(id: id)
    }

    /// Finish the quick-action handoff for one recording, whether its card
    /// points at a screen master, a flattened deliverable, or a bare movie.
    /// This only removes the preview; Library continues to own the recording.
    func dismissVideo(for url: URL) {
        if RecordingSession.isSessionDirectory(url) {
            dismissRecordingSession(url)
        } else if let session = RecordingDeliverable.session(for: url) {
            dismissRecordingSession(session.directoryURL)
        } else {
            let standardizedURL = url.standardizedFileURL
            let ids = items.filter {
                $0.kind == .video && $0.url.standardizedFileURL == standardizedURL
            }.map(\.id)
            for id in ids { dismiss(id: id) }
        }
    }

    /// Dismisses cards for one recording package after a handoff, completed
    /// action, or deletion. Other captures in the stack remain available.
    func dismissRecordingSession(_ directoryURL: URL) {
        let packagePath = directoryURL.standardizedFileURL.path
        // The trailing separator keeps a sibling package with a longer name
        // from matching, and the card may point at either the screen master or
        // a flattened deliverable, so match the package rather than one file.
        let prefix = packagePath.hasSuffix("/") ? packagePath : packagePath + "/"
        let staleIDs = items
            .filter { $0.kind == .video && $0.url.standardizedFileURL.path.hasPrefix(prefix) }
            .map(\.id)

        for id in staleIDs {
            dismiss(id: id)
        }
    }

    func save(id: ScreenshotPreviewItem.ID, choosingLocation: Bool = false) {
        guard !preparingItemIDs.contains(id), let index = items.firstIndex(where: { $0.id == id }) else { return }
        let kind = items[index].kind
        // A save dialog, cancellation, or failure must not expire the preview.
        markEngaged(id: id)

        if !choosingLocation && ScreendropPreferences.saveButtonUsesConfiguredFolder {
            if let saved = items[index].autoSavedURL {
                dismiss(id: id)
                showSaved(saved)
                return
            }

            if kind == .video {
                let url = items[index].url
                Task {
                    guard let savedURL = await saveVideoToDefaultLocation(from: url, itemID: id) else { return }
                    if let index = items.firstIndex(where: { $0.id == id }) {
                        items[index].autoSavedURL = savedURL
                    }
                    dismiss(id: id)
                    showSaved(savedURL)
                }
                return
            }

            do {
                let saved = try ScreenshotFileActions.saveToDefaultLocation(from: items[index].url)
                items[index].autoSavedURL = saved
                dismiss(id: id)
                showSaved(saved)
            } catch {
                let alert = NSAlert()
                alert.alertStyle = .warning
                alert.messageText = "The screenshot could not be saved"
                alert.informativeText = error.localizedDescription
                alert.addButton(withTitle: "Choose Another Location…")
                alert.addButton(withTitle: "Retry")
                alert.addButton(withTitle: "Cancel")
                alert.buttons[2].keyEquivalent = "\u{1b}"
                NSApp.activate(ignoringOtherApps: true)
                switch alert.runModal() {
                case .alertFirstButtonReturn: save(id: id, choosingLocation: true)
                case .alertSecondButtonReturn: save(id: id)
                default: break
                }
            }
            return
        }

        let url = items[index].url
        let panel = NSSavePanel()
        // Video offers every container so the panel's format popup can switch
        // it; `VideoFileActions.save` converts to whatever the user picks.
        panel.allowedContentTypes = kind == .video
            ? VideoExportContainer.allCases.map(\.contentType)
            : [ScreenshotFileActions.exportContentType]
        panel.nameFieldStringValue = kind == .video ? VideoFileActions.exportFileName(for: url) : ScreenshotFileActions.exportFileName(for: url)
        panel.canCreateDirectories = true
        panel.title = kind == .video ? "Save Recording" : "Save Screenshot"

        panel.begin { [weak self] response in
            guard response == .OK, let destURL = panel.url else { return }
            Task { @MainActor in
                do {
                    if kind == .video {
                        let deliverableURL = try await self?.prepareDeliverable(from: url, itemID: id) ?? url
                        try await VideoFileActions.save(from: deliverableURL, to: destURL)
                    } else {
                        try ScreenshotFileActions.save(from: url, to: destURL)
                    }
                    // Record that this capture now lives on disk so the unsaved
                    // warning doesn't flag a screenshot the user just saved.
                    if let index = self?.items.firstIndex(where: { $0.id == id }) {
                        self?.items[index].autoSavedURL = destURL
                    }
                    self?.dismiss(id: id)
                } catch {
                    FailureAlert.present(message: "The capture could not be saved", error: error)
                }
            }
        }
    }

    /// Refreshes an existing card and its exported copy after a commit. Saves
    /// never add cards, and idle saves leave the clipboard alone.
    @discardableResult
    func applyAnnotation(originalURL: URL, historyURL: URL, updatesClipboard: Bool = true) async -> Bool {
        guard let id = items.first(where: { $0.url == originalURL })?.id,
              let thumbnail = await CaptureLibraryThumbnails.shared.image(at: historyURL),
              let index = items.firstIndex(where: { $0.id == id }) else {
            return false
        }
        let image = NSImage(cgImage: thumbnail, size: CGSize(width: thumbnail.width, height: thumbnail.height))

        QuickLookPreviewPresenter.dismiss()

        CloudUploader.shared.clearUploadState(for: id)
        items[index].url = historyURL
        items[index].previewImage = image
        await republishLatestVersion(at: index, updatesClipboard: updatesClipboard)
        return true
    }

    /// Re-copies the current image when requested and auto-copy is on, and
    /// overwrites an existing exported file in place. Auto Save controls whether
    /// a new export is created, not whether an earlier manual/automatic export
    /// should stay synchronized with the latest edit.
    private func republishLatestVersion(at index: Int, updatesClipboard: Bool) async {
        guard items.indices.contains(index) else { return }
        let item = items[index]

        if let existingURL = item.autoSavedURL {
            do {
                try ScreenshotFileActions.replaceExistingExport(from: item.url, at: existingURL)
            } catch {
                presentAutomaticFailure("Couldn’t update saved screenshot", error)
            }
        } else if ScreendropPreferences.autoSave {
            items[index].autoSavedURL = saveToDefaultLocation(from: item.url)
        }

        if updatesClipboard && ScreendropPreferences.autoCopy {
            _ = await copyURLToClipboard(item.url, interactive: false)
        }
    }

    private func removeImmediately(id: ScreenshotPreviewItem.ID) {
        guard !isExiting else { return }

        QuickLookPreviewPresenter.dismiss()
        items.removeAll { $0.id == id }
        dismissingItemIDs.remove(id)
        engagedItemIDs.remove(id)
        autoCloseClock.forget(id)
        clearCompressionState(for: id)

        if hoveredItemID == id {
            hoveredItemID = nil
        }

        if draggingItemID == id {
            draggingItemID = nil
        }

        // Intentionally leave `isCollapsed` untouched here. If the last card is
        // removed while collapsed (e.g. an auto-close timer fires in peek mode),
        // flipping it to `false` would animate the now-empty stack open right
        // before the panel tears down. The next capture re-expands the overlay
        // via `prepareForInsertedPreview()`, so there's nothing to reset.
    }

    private func dismissOverlay() {
        guard !items.isEmpty, !isExiting else { return }

        QuickLookPreviewPresenter.dismiss()
        overlayExitTask?.cancel()

        withAnimation(previewStackAnimation) {
            isCollapsed = true
            isExiting = true
            dismissingItemIDs.removeAll()
            hoveredItemID = nil
            draggingItemID = nil
        }

        overlayExitTask = Task {
            try? await Task.sleep(for: .milliseconds(420))
            guard !Task.isCancelled else { return }
            finishOverlayExit()
        }
    }

    private func isLastStableItem(_ id: ScreenshotPreviewItem.ID) -> Bool {
        let stableItemIDs = items
            .filter { !dismissingItemIDs.contains($0.id) }
            .map(\.id)

        return stableItemIDs.count == 1 && stableItemIDs.first == id
    }

    private func finishOverlayExit() {
        QuickLookPreviewPresenter.dismiss()
        items.removeAll()
        dismissingItemIDs.removeAll()
        engagedItemIDs.removeAll()
        autoCloseClock.forgetAll()
        clearAllCompressionState()
        hoveredItemID = nil
        draggingItemID = nil
        isCollapsed = false
        isExiting = false
        overlayExitTask = nil
    }

    private func clearPendingOverlayExitForNewPreview() {
        guard isExiting else { return }

        overlayExitTask?.cancel()
        overlayExitTask = nil
        items.removeAll()
        dismissingItemIDs.removeAll()
        engagedItemIDs.removeAll()
        autoCloseClock.forgetAll()
        clearAllCompressionState()
        hoveredItemID = nil
        draggingItemID = nil
        isCollapsed = false
        isExiting = false
    }

    /// A capture the user deleted: a temporary file goes, anything else
    /// moves to the Trash so it can be put back (design pass).
    private func discard(_ url: URL) throws {
        guard FileManager.default.fileExists(atPath: url.path) else { return }
        if url.path.hasPrefix(URL(fileURLWithPath: NSTemporaryDirectory()).path) {
            deleteFile(at: url)
        } else {
            _ = try CaptureLibraryFiles.moveToTrash(url)
        }
    }

    private func deleteFile(at url: URL) {
        guard FileManager.default.fileExists(atPath: url.path) else { return }

        do {
            try FileManager.default.removeItem(at: url)
            Task { await CaptureLibraryThumbnails.shared.remove(for: [url]) }
        } catch {
            print("Failed to delete screenshot: \(error)")
        }
    }

    /// The copy right after a capture. With Settings › Optimize › Optimize when copying on, as every image copy:
    /// the original is on the clipboard at once, the optimized file takes its place when it is ready, unless
    /// something else was copied meanwhile, and the capture's card, if it is still showing, says so for a
    /// moment.
    private func copyAfterCapture(_ url: URL, itemID: UUID) async {
        guard OptimizePreferences.whenCopying else {
            _ = await copyURLToClipboard(url, interactive: false)
            return
        }
        do {
            try await ScreenshotFileActions.copyImageToClipboard(from: url) { [weak self] saving, _ in
                self?.showOptimizedNote(saving, on: itemID)
            }
        } catch {
            presentAutomaticFailure("Couldn’t copy screenshot", error)
        }
    }

    private func showOptimizedNote(_ saving: String, on id: ScreenshotPreviewItem.ID) {
        // Only on a card that is still showing: no card, no word.
        guard items.contains(where: { $0.id == id }) else { return }
        withAnimation(.easeOut(duration: 0.2)) { optimizedNotes[id] = saving }
        optimizedNoteTasks[id]?.cancel()
        optimizedNoteTasks[id] = Task {
            try? await Task.sleep(for: Self.optimizedNoteDuration)
            guard !Task.isCancelled else { return }
            withAnimation(.easeOut(duration: 0.6)) { optimizedNotes[id] = nil }
            optimizedNoteTasks[id] = nil
        }
    }

    private func clearCompressionState(for id: ScreenshotPreviewItem.ID) {
        compressionTasks[id]?.cancel()
        compressionTasks[id] = nil
        compressionBadgeTasks[id]?.cancel()
        compressionBadgeTasks[id] = nil
        compressingItemIDs.remove(id)
        compressionResultBadges[id] = nil
        optimizedNoteTasks[id]?.cancel()
        optimizedNoteTasks[id] = nil
        optimizedNotes[id] = nil
    }

    private func clearAllCompressionState() {
        for task in compressionTasks.values {
            task.cancel()
        }
        for task in compressionBadgeTasks.values {
            task.cancel()
        }

        compressionTasks.removeAll()
        compressionBadgeTasks.removeAll()
        compressingItemIDs.removeAll()
        compressionResultBadges.removeAll()
        optimizedNoteTasks.values.forEach { $0.cancel() }
        optimizedNoteTasks.removeAll()
        optimizedNotes.removeAll()
    }

    private func copyURLToClipboard(
        _ url: URL,
        original: Bool = false,
        turn: OptimizedImageCopy.Turn? = nil,
        interactive: Bool
    ) async -> Bool {
        do {
            if original { return try await ScreenshotFileActions.copyImageToClipboard(from: url, original: true, turn: turn) }
            return try await copyImage(url, turn)
        } catch {
            if interactive {
                presentFailure("The screenshot could not be copied", error)
            } else {
                presentAutomaticFailure("Couldn’t copy screenshot", error)
            }
            return false
        }
    }

    private func saveToDefaultLocation(from url: URL) -> URL? {
        do {
            return try ScreenshotFileActions.saveToDefaultLocation(from: url)
        } catch {
            presentAutomaticFailure("Couldn’t auto-save screenshot", error)
            return nil
        }
    }

    private func saveToDefaultLocationAsync(from url: URL) async -> URL? {
        let destinationURL: URL
        do {
            destinationURL = try ScreenshotFileActions.prepareDefaultSaveURL(for: url, reserving: true)
        } catch {
            presentAutomaticFailure("Couldn’t auto-save screenshot", error)
            return nil
        }
        defer { ScreenshotFileActions.releaseReservedSaveURL(destinationURL) }
        let format = ScreendropPreferences.exportFormat
        let isPNG = format == .png
        let contentTypeIdentifier = format.contentType.identifier
        let quality = ScreendropPreferences.compressionQuality
        do {
            try await Task.detached(priority: .userInitiated) {
                try ScreenshotFileActions.save(
                    from: url,
                    to: destinationURL,
                    isPNG: isPNG,
                    contentTypeIdentifier: contentTypeIdentifier,
                    compressionQuality: quality
                )
            }.value
            return destinationURL
        } catch {
            presentAutomaticFailure("Couldn’t auto-save screenshot", error)
            return nil
        }
    }

    /// Copying and saving both hand the file to the user, so both resolve the
    /// session's deliverable first - the raw screen master has no cursor.
    private func copyVideoURLToClipboard(_ url: URL, itemID: ScreenshotPreviewItem.ID?) async -> Bool {
        do {
            let deliverableURL = try await prepareDeliverable(from: url, itemID: itemID)
            try VideoFileActions.copyToClipboard(from: deliverableURL)
            return true
        } catch {
            presentRecordingFailure("The recording could not be copied", error: error)
            return false
        }
    }

    private func saveVideoToDefaultLocation(from url: URL, itemID: ScreenshotPreviewItem.ID?) async -> URL? {
        do {
            let deliverableURL = try await prepareDeliverable(from: url, itemID: itemID)
            return try await VideoFileActions.saveToDefaultLocation(from: deliverableURL)
        } catch {
            presentRecordingFailure("The recording could not be saved", error: error)
            return nil
        }
    }

    /// Flattens the session behind `url`, showing the card's progress state
    /// while a render is actually needed.
    private func prepareDeliverable(
        from url: URL,
        itemID: ScreenshotPreviewItem.ID?
    ) async throws -> URL {
        guard RecordingDeliverable.needsRender(for: url) else {
            return try await RecordingDeliverable.resolve(for: url)
        }
        if let itemID {
            // A long render must not race the overlay's auto-close timer out
            // from under the progress it is showing.
            markEngaged(id: itemID)
            preparingItemIDs.insert(itemID)
        }
        defer { if let itemID { preparingItemIDs.remove(itemID) } }
        return try await RecordingDeliverable.resolve(for: url)
    }

    private func presentRecordingFailure(_ message: String, error: Error) {
        FailureAlert.present(
            message: message,
            error: error,
            detail: "Your recording is safe in its project."
        )
    }
}

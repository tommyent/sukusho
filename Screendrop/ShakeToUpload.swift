//
//  ShakeToUpload.swift
//  Screendrop
//
//  Settings › General › Shake while dragging files. While files are
//  dragged from another app, such as Finder, Mail or Safari, a shake of the
//  pointer brings up a small shelf under it. Dropping the files there shares
//  them as the Library's Files page does: Share Options first, unless the drop
//  lands on Upload Now or Option is held, and the links are copied. A drop on
//  Optimize or WebP keeps the files on the shelf while they are made smaller
//  (ShakeShelfOptimize.swift); they are shared, copied or saved from there.
//

import AppKit
import Carbon.HIToolbox
import os
import SwiftUI

#if DEBUG
private let shelfLog = Logger(subsystem: "com.tommyent.Sukusho.shelf", category: "drag")
#endif

/// Debug builds say what the shelf's window and its drop view are told, for a Mac where a drop goes wrong:
/// `log stream --info --debug --predicate 'subsystem == "com.tommyent.Sukusho.shelf"'`. Release builds say nothing.
private func shelfNote(_ message: @autoclosure () -> String) {
    #if DEBUG
    let text = message()
    shelfLog.notice("\(text, privacy: .public)")
    #endif
}

@MainActor
@Observable
final class ShakeToUpload {
    static let shared = ShakeToUpload()
    static let enabledKey = "shakeToUploadEnabled"

    enum Tile: CaseIterable {
        case share, upload, gallery, optimize, webP

        var title: String {
            switch self {
            case .share: "Share…"
            case .upload: "Upload Now"
            case .gallery: "Gallery…"
            case .optimize: "Optimize"
            case .webP: "WebP"
            }
        }

        var symbol: String {
            switch self {
            case .share: "square.and.arrow.up"
            case .upload: "icloud.and.arrow.up"
            case .gallery: "square.grid.2x2"
            case .optimize: "arrow.down.right.and.arrow.up.left"
            case .webP: "photo.badge.arrow.down"
            }
        }

        var spokenTitle: String {
            switch self {
            case .share: "Share with Share Options"
            case .upload: "Upload now with your saved Share Options"
            case .gallery: "Share as one gallery"
            case .optimize: "Optimize, keeping each file's format"
            case .webP: "Convert to WebP"
            }
        }
    }

    /// A drop target on the unified 2-row Drop Grid: Row 1 quick actions, Row 2 saved chains, or Stage Tray.
    enum ShelfTarget: Hashable {
        case quick(Tile)
        case chain(UUID)
        case stageTray
    }

    /// What the shelf does with the files it holds, once they are optimized.
    enum Finish {
        case share, upload, gallery, copy, save(replacing: Bool, askWhere: Bool = false), done
    }

    /// The files being optimized on the shelf, while it holds them.
    var holding: ShelfOptimization? { stage.holding }
    @ObservationIgnored private let stage = ShelfStage()

    /// The target tile a drag is over, for its highlight.
    private(set) var targeted: ShelfTarget?

    /// Whether a file drag is over the open Stage Tray.
    fileprivate(set) var isDragOverTray = false
    fileprivate(set) var trayDragCount = 0
    /// Drops on the open tray whose promised files are still on their way.
    private(set) var trayReceipts: [ShelfReceipt] = []
    private(set) var showsTraySteps = false
    @ObservationIgnored fileprivate private(set) var showsTray = false
    @ObservationIgnored private var stepsPanel: NSPanel?

    /// Whether the drop panel is currently visible (used by `MenuBarDropMonitor`).
    var isPanelOpen: Bool { panel != nil }

    /// Current Quartz-backed pointer position in AppKit screen coordinates.
    static var currentPointer: CGPoint { pointer }

    @ObservationIgnored private var monitor: Any?
    @ObservationIgnored private var detector = ShakeDetector()
    /// The drag pasteboard's count when the button went down: only a drag begun since then is this press's.
    @ObservationIgnored private var dragCountAtPress = 0
    /// Whether this press drags files; nil until a drag begins.
    @ObservationIgnored private var pressDragsFiles: Bool?
    @ObservationIgnored private var panel: NSPanel?
    /// The shelf, before a drop; Share Options, Stage Tray or run progress take its place after one.
    @ObservationIgnored fileprivate private(set) var showsShelf = false
    /// True when the panel is currently showing a `DropPipelineRun` (closing keeps background runs alive on the menu bar).
    @ObservationIgnored private var showsPipelineRun = false
    @ObservationIgnored private var dragEndTimer: Timer?
    @ObservationIgnored private var releasedAt: Date?
    /// A drop whose promised files are still on their way.
    @ObservationIgnored private var receipt: ShelfReceipt?
    /// Received files that go when the shelf is put away. An upload or a pipeline run that takes them over keeps them.
    @ObservationIgnored private var received: [URL] = []
    /// The app in front when the shelf opened: it gets Esc.
    @ObservationIgnored private var appInFront: NSRunningApplication?

    private init() {}

    /// Watches drags while the setting is on; call at launch and when it changes.
    func update() {
        let isOn = UserDefaults.standard.bool(forKey: Self.enabledKey)
        if isOn, monitor == nil {
            #if DEBUG
            // A scripted pointer in a test VM can't shake inside the real half second. For a live check:
            // defaults write <bundle id> shakeTestWindow -float 8, then relaunch. Debug builds only.
            if let seconds = UserDefaults.standard.object(forKey: "shakeTestWindow") as? Double { detector.window = seconds }
            // A scripted pointer can't shake at all (seen in the test VM). For a live check of the drop:
            // defaults write <bundle id> shelfOpensOnFileDrag -bool YES, then relaunch. The shelf then opens
            // as soon as files are dragged anywhere, without a shake. Debug builds only.
            if UserDefaults.standard.bool(forKey: "shelfOpensOnFileDrag") {
                var dragCount = NSPasteboard(name: .drag).changeCount
                let timer = Timer(timeInterval: 0.1, repeats: true) { _ in
                    MainActor.assumeIsolated {
                        let pasteboard = NSPasteboard(name: .drag)
                        guard NSEvent.pressedMouseButtons & 1 != 0 else {
                            dragCount = pasteboard.changeCount
                            return
                        }
                        // A drag empties its pasteboard first and fills it a moment later: wait for the files.
                        guard pasteboard.changeCount != dragCount, ShakeToUpload.shared.panel == nil,
                              ShelfDrag.carriesFiles(pasteboard.types ?? []) else { return }
                        dragCount = pasteboard.changeCount
                        ShakeToUpload.shared.showShelf()
                    }
                }
                RunLoop.main.add(timer, forMode: .common)
            }
            #endif
            // Copies of other apps' mouse events; macOS asks no permission for these.
            monitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .leftMouseDragged]) { event in
                let isPress = event.type == .leftMouseDown
                // A global event has no window, so this is in screen coordinates.
                let x = event.locationInWindow.x
                let time = event.timestamp
                MainActor.assumeIsolated { ShakeToUpload.shared.pointer(isPress: isPress, x: x, time: time) }
            }
            CloudLibraryModel.shared.checkWorkerVersion()
        } else if !isOn, let monitor {
            NSEvent.removeMonitor(monitor)
            self.monitor = nil
            dismiss()
        }
    }

    private func pointer(isPress: Bool, x: CGFloat, time: TimeInterval) {
        let pasteboard = NSPasteboard(name: .drag)
        if isPress {
            dragCountAtPress = pasteboard.changeCount
            pressDragsFiles = nil
            detector.reset()
            return
        }
        guard panel == nil else { return }
        // A drag writes the drag pasteboard as it begins; until then this is a plain drag, or not yet one.
        // It is emptied first and filled a moment later (seen in the test VM's log), so an empty one decides nothing.
        if pressDragsFiles == nil, pasteboard.changeCount != dragCountAtPress, let types = pasteboard.types, !types.isEmpty {
            pressDragsFiles = ShelfDrag.carriesFiles(types)
        }
        guard pressDragsFiles == true, detector.add(x: x, time: time) else { return }
        showShelf()
    }

    // MARK: - Shelf

    /// The sharing tiles need Cloud set up and no upload still running; Optimize and WebP are always there.
    var offersCloud: Bool {
        CloudUploader.shared.isConfigured && CloudLibraryModel.shared.fileUploads == nil
    }

    var offersTrayGallery: Bool {
        offersCloud && ShakeShelfFiles.canShareGallery(StageTray.shared.chosen.map(\.url),
                                                       workerSupportsGalleries: CloudLibraryModel.shared.supportsGalleries)
    }

    private func showShelf() {
        presentShelf(menuBarAnchor: nil)
    }

    /// Opens the unified Drop Grid directly below Sukusho's menu bar icon when dragged files enter it.
    func showShelfUnderMenuBar(anchor: CGRect) {
        guard panel == nil else { return }
        presentShelf(menuBarAnchor: anchor)
    }

    /// Opens (or refreshes) the floating progress/result panel for the active or last chained drop run.
    func showActivePipelineRun() {
        guard let run = DropZoneCoordinator.shared.activeRun else { return }
        let anchor = MenuBarDropMonitor.resultAnchor
        let targetPanel: NSPanel
        if let existing = panel {
            targetPanel = existing
        } else {
            let made = Self.makePanel(CGRect(x: 0, y: 0, width: 380, height: 240))
            panel = made
            targetPanel = made
        }
        showPipelineRun(run, in: targetPanel, menuBarAnchor: anchor)
    }

    private func presentShelf(menuBarAnchor: CGRect?) {
        // Read here only to say what is being dragged and which tiles fit it. What gets worked on is read
        // again from the drop itself (ShelfDropView).
        let drag = ShelfDrag(NSPasteboard(name: .drag))
        let files = drag.files
        guard !files.isEmpty else { return }
        // The tile shows what the tray holds, whether opened by shake or from the menu bar.
        StageTray.shared.refresh()
        let offersCloud = offersCloud
        let tiles = Tile.allCases.filter { tile in
            switch tile {
            case .share, .upload: offersCloud
            case .gallery: offersCloud && ShakeShelfFiles.canShareGallery(files, workerSupportsGalleries: CloudLibraryModel.shared.supportsGalleries)
            case .optimize, .webP: true
            }
        }
        // A chain that replaces originals is left out where there are none to replace; the others keep their order.
        let hasOriginals = !drag.isPromised && !ShelfFileSave.goToSaveFolder(files)
        let chains = DropPipelineStore.shared.shelfPipelines(offersCloud: offersCloud, limit: 3)
            .filter { hasOriginals || $0.finish != .replaceOriginals }
        let view = ShakeShelfView(
            tiles: tiles,
            chains: chains,
            files: files,
            isUploading: CloudUploader.shared.isConfigured && CloudLibraryModel.shared.fileUploads != nil
        )
        let size = NSHostingController(rootView: view).sizeThatFits(in: CGSize(width: 2000, height: 2000))
        // When summoned by shake, the first tile opens under the pointer; when summoned from the menu bar,
        // the grid hangs cleanly right below the menu bar icon.
        let pointer = Self.pointer
        var gap: CGFloat = 0
        var style: NSWindow.StyleMask = [.borderless, .nonactivatingPanel]
        var level = NSWindow.Level.statusBar
        var opensAtCenter = false
        #if DEBUG
        // For finding out on a Mac where the drop fails, each with `defaults write <bundle id> …` and a relaunch:
        // shelfGap -float 6 (that far below the pointer, so the drag enters it); shelfOpensAtCenter -bool YES (a fixed place, so
        // a straight drag enters from outside); shelfLevel -string normal|floating|statusBar;
        // shelfActivating -bool YES (an ordinary panel, not a non-activating one).
        let defaults = UserDefaults.standard
        if let value = defaults.object(forKey: "shelfGap") as? Double { gap = value }
        opensAtCenter = defaults.bool(forKey: "shelfOpensAtCenter")
        if defaults.bool(forKey: "shelfActivating") { style = [.borderless] }
        switch defaults.string(forKey: "shelfLevel") {
        case "normal": level = .normal
        case "floating": level = .floating
        default: break
        }
        #endif
        let tileCenter = CGPoint(x: ShakeShelfView.margin + ShakeShelfView.inset + ShakeShelfView.tileWidth(of: tiles.count) / 2,
                                 y: ShakeShelfView.margin + ShakeShelfView.inset + 24 + ShakeShelfView.tileHeight / 2)
        var origin = CGPoint(x: pointer.x - tileCenter.x, y: pointer.y - (size.height - tileCenter.y))
        let screen = (NSScreen.screens.first { $0.frame.contains(pointer) } ?? NSScreen.main)?.visibleFrame
        if let anchor = menuBarAnchor {
            origin = CGPoint(x: anchor.midX - size.width / 2, y: anchor.minY - size.height + ShakeShelfView.margin - 4)
        } else if opensAtCenter, let screen {
            origin = CGPoint(x: screen.midX - size.width / 2, y: screen.midY - size.height / 2)
        } else if gap > 0 {
            let below = pointer.y - gap - size.height
            origin.y = below >= (screen?.minY ?? below) ? below : pointer.y + gap
        }
        let anchorPoint = menuBarAnchor.map { CGPoint(x: $0.midX, y: $0.minY) } ?? pointer
        let frame = Self.onScreen(CGRect(origin: origin, size: size), near: anchorPoint)
        let panel = ShakeShelfPanel(contentRect: frame, styleMask: style, backing: .buffered, defer: false)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.ignoresMouseEvents = false
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.level = level
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        PreviewWindowCaptureExclusion.shared.register(window: panel)
        shelfNote("panel made: frame \(NSStringFromRect(frame)), pointer \(NSStringFromPoint(pointer)), menuBar \(menuBarAnchor != nil), "
            + "style \(style.rawValue), level \(level.rawValue), macOS \(ProcessInfo.processInfo.operatingSystemVersionString)")
        // The drop view is in place, registered and laid out, before the panel is on screen.
        install(view, in: panel, takesDrops: true)
        panel.contentView?.layoutSubtreeIfNeeded()
        panel.orderFrontRegardless()
        self.panel = panel
        showsShelf = true
        showsPipelineRun = false
        let tileNames = tiles.map(\.title).joined(separator: ", ")
        shelfNote("panel shown: visible \(panel.isVisible), frame \(NSStringFromRect(panel.frame)), level \(panel.level.rawValue), "
            + "ignoresMouseEvents \(panel.ignoresMouseEvents), on active space \(panel.isOnActiveSpace), key \(panel.isKeyWindow), "
            + "app active \(NSApp.isActive), policy \(NSApp.activationPolicy().rawValue), tiles \(tileNames), chains \(chains.count)")

        appInFront = NSWorkspace.shared.frontmostApplication
        // Often enough to catch a tap of Esc.
        let timer = Timer(timeInterval: 0.03, repeats: true) { _ in
            MainActor.assumeIsolated { ShakeToUpload.shared.checkDragEnded() }
        }
        RunLoop.main.add(timer, forMode: .common)
        dragEndTimer = timer
        // The panel never takes focus while the drag goes on, so VoiceOver wouldn't read it otherwise.
        AccessibilityNotification.Announcement("Sukusho drop grid for \(files.count == 1 ? "1 file" : "\(files.count) files"). Drop on: "
            + (tiles.map(\.spokenTitle) + chains.map(\.name) + ["Stage Tray"]).joined(separator: ", ")).post()
    }

    /// Esc, or the drag ended somewhere else: a drop on the shelf comes just after the release, so it waits a moment for one.
    private func checkDragEnded() {
        guard showsShelf, let panel else { return }
        // A drag that rests on the menu bar icon brings Sukusho to the front (seen in the test VM), and Esc would no
        // longer reach the app the drag came from. That app gets the front back.
        if NSApp.isActive, let appInFront, appInFront != .current {
            shelfNote("front given back")
            NSApp.yieldActivation(to: appInFront)
            appInFront.activate(from: .current, options: [])
        }
        // Read, not taken: the app the drag came from gets Esc and cancels the drag, as long as it stays in front (above,
        // and ShakeShelfPanel.isMainWindow). Needs no permission (seen in the test VM), where a hot key would keep the
        // drag going and a release would then drop the files wherever the pointer is.
        if CGEventSource.keyState(.combinedSessionState, key: CGKeyCode(kVK_Escape)) {
            shelfNote("put away: Esc")
            return dismiss()
        }
        guard NSEvent.pressedMouseButtons & 1 == 0 else {
            releasedAt = nil
            return
        }
        if releasedAt == nil {
            shelfNote("button released at \(NSStringFromPoint(Self.pointer)), inside the panel \(panel.frame.contains(Self.pointer))")
        }
        let released = releasedAt ?? .now
        releasedAt = released
        let wait: TimeInterval = panel.frame.contains(Self.pointer) ? 2 : 0.3
        if Date.now.timeIntervalSince(released) > wait {
            shelfNote("put away: no drop arrived within \(wait) s of the release")
            dismiss()
        }
    }

    /// The target the drag is over, or nil for none.
    func setTargeted(_ target: ShelfTarget?) {
        if targeted != target { targeted = target }
    }

    func drop(_ receipt: ShelfReceipt, on target: ShelfTarget) {
        shelfNote("drop handed on: \(receipt.settled) of \(receipt.total) files on \(target), shelf showing \(showsShelf)")
        guard showsShelf, let shelf = panel else { return receipt.cancel() }
        // The drop has come, so the shelf stops waiting for one.
        stopWatchingDrag()
        let optionHeld = NSEvent.modifierFlags.contains(.option)
        self.receipt = receipt
        receipt.whenDone { [weak self] in self?.open(receipt, on: target, optionHeld: optionHeld, shelf: shelf) }
        // Most promises are kept at once; only a wait worth showing is shown.
        Task {
            try? await Task.sleep(for: .milliseconds(300))
            if self.receipt === receipt { showReceiving(receipt, in: shelf) }
        }
    }

    private func showReceiving(_ receipt: ShelfReceipt, in panel: NSPanel) {
        targeted = nil
        let view = ShakeShelfReceiving(receipt: receipt) { [weak self] in self?.dismiss() }
        let size = NSHostingController(rootView: view).sizeThatFits(in: CGSize(width: 2000, height: 2000))
        let top = CGPoint(x: panel.frame.midX, y: panel.frame.maxY)
        install(view, in: panel)
        panel.setFrame(Self.onScreen(CGRect(x: top.x - size.width / 2, y: top.y - size.height, width: size.width, height: size.height),
                                     near: top), display: true)
        panel.makeKey()
    }

    /// The files of a drop, now that none is left to wait for, go to the tile they were dropped on.
    private func open(_ receipt: ShelfReceipt, on target: ShelfTarget, optionHeld: Bool, shelf: NSPanel) {
        self.receipt = nil
        let urls = receipt.files
        if let note = receipt.failureNote {
            CaptureTextFeedbackPresenter.shared.showDone(note.title, detail: note.detail, symbol: "exclamationmark.triangle", displayID: Self.display)
        }
        if receipt.folder != nil { received = urls }
        guard !urls.isEmpty else {
            receipt.cancel()
            return dismiss()
        }
        Task {
            // Nothing about the dropped files is read on the main actor, not even which of them are folders:
            // a read can wait on a macOS prompt (ShelfOptimization.init).
            let files = await ShelfOptimization.regularFiles(urls)
            // Put away meanwhile, or another shelf by now.
            guard showsShelf, panel === shelf else { return }
            let isLocalWork: Bool = switch target {
            case .quick(let t): t == .optimize || t == .webP
            case .chain, .stageTray: true
            }
            Self.noteLeftOut(urls.filter { !files.contains($0) }, isLocalWork: isLocalWork)
            guard !files.isEmpty else { return dismiss() }
            switch target {
            case .quick(let tile):
                if tile == .optimize || tile == .webP { return showHolding(files, format: tile == .webP ? .webP : .same) }
                let gallery = tile == .gallery
                // Stop or a failed promise can leave fewer images than the tile offered.
                if gallery, !ShakeShelfFiles.canShareGallery(files, workerSupportsGalleries: CloudLibraryModel.shared.supportsGalleries) {
                    CaptureTextFeedbackPresenter.shared.showDone("Galleries Need 2 or More Images",
                        detail: receipt.failureNote?.detail ?? "Too few readable images remained for a gallery.",
                        symbol: "square.grid.2x2", displayID: Self.display)
                    return dismiss()
                }
                if tile == .upload || optionHeld {
                    start(files, gallery: gallery, options: .savedDefaults, missing: receipt.failureNote?.detail)
                } else {
                    showOptions(files, gallery: gallery)
                }
            case .chain(let id):
                guard let pipeline = DropPipelineStore.shared.pipeline(id: id) else { return dismiss() }
                runPipeline(files, pipeline: pipeline, optionHeld: optionHeld)
            case .stageTray:
                // The tray's now, even if the shelf is put away meanwhile.
                received = []
                await Self.putInTray(files)
                guard panel === shelf else { return }
                showStageTray()
            }
        }
    }

    /// As the Files page says it; the files of a drop go on without the folders.
    private static func noteLeftOut(_ folders: [URL], isLocalWork: Bool) {
        guard !folders.isEmpty else { return }
        CaptureTextFeedbackPresenter.shared.showDone(isLocalWork ? "Folders Are Left Out" : "Folders Can’t Be Shared",
                                                     detail: ShakeShelfFiles.leftOutDetail(folders),
                                                     symbol: "folder", displayID: display)
    }

    private static func putInTray(_ files: [URL]) async {
        let failed = await StageTray.shared.add(files)
        // Moved into the tray's folder, or there already.
        ShelfReceivedFiles.discard(files)
        guard !failed.isEmpty else { return }
        CaptureTextFeedbackPresenter.shared.showDone(failed.count == 1 ? "Couldn’t Keep a File" : "Couldn’t Keep \(failed.count) Files",
                                                     detail: failed.joined(separator: ", "), symbol: "exclamationmark.triangle", displayID: display)
    }

    /// A drop on the open Stage Tray. Its files are taken even when the tray is closed before they have all come.
    fileprivate func addToTray(_ receipt: ShelfReceipt) {
        trayReceipts.append(receipt)
        receipt.whenDone {
            self.trayReceipts.removeAll { $0 === receipt }
            Task {
                if let note = receipt.failureNote {
                    CaptureTextFeedbackPresenter.shared.showDone(note.title, detail: note.detail, symbol: "exclamationmark.triangle", displayID: Self.display)
                }
                let files = await ShelfOptimization.regularFiles(receipt.files)
                Self.noteLeftOut(receipt.files.filter { !files.contains($0) }, isLocalWork: true)
                await Self.putInTray(files)
                if let folder = receipt.folder { try? FileManager.default.removeItem(at: folder) }
            }
        }
    }

    /// Opens the tray under the menu bar icon, from its menu.
    func openStageTray() {
        // A choice on the list after Optimize is still working with its files.
        guard holding?.isFinishing != true else { return }
        if panel != nil, !showsTray { escape() }
        let top = MenuBarDropMonitor.resultAnchor.map { CGPoint(x: $0.midX, y: $0.minY + ShakeShelfView.margin - 4) } ?? Self.pointer
        let panel = self.panel ?? Self.makePanel(CGRect(x: top.x - 200, y: top.y, width: 400, height: 0))
        self.panel = panel
        showStageTray()
        panel.orderFrontRegardless()
        panel.makeKey()
    }

    private func showStageTray() {
        guard let panel else { return }
        stopWatchingDrag()
        showsShelf = false
        showsPipelineRun = false
        showsTray = true
        targeted = nil
        let tray = StageTray.shared
        tray.refresh()
        let view = StageTrayView { [weak self, weak panel] pipeline, optionHeld in
            Task {
                let files = await tray.filesToRun()
                // Closed meanwhile, or another shelf by now.
                guard let self, let panel, self.panel === panel, self.showsTray, !files.isEmpty else { return }
                if StageTraySteps.shared.saveAsPreset {
                    DropPipelineStore.shared.add(pipeline)
                    StageTraySteps.shared.saveAsPreset = false
                    StageTraySteps.shared.presetName = ""
                }
                self.closeTraySteps()
                self.showsTray = false
                self.runPipeline(files, pipeline: pipeline, optionHeld: optionHeld)
            }
        }
        let drops = StageTrayDropView(frame: CGRect(origin: .zero, size: panel.frame.size))
        drops.hold(fitting(view, in: panel))
        panel.contentView = drops
        fit(panel, to: NSHostingController(rootView: view).sizeThatFits(in: CGSize(width: 2000, height: 2000)))
        panel.makeKey()
        focusTraySheet()
    }

    /// Quick Look closed: the keys are the tray's again.
    func takeKeysBack() {
        guard showsTray else { return }
        panel?.makeKey()
        focusTraySheet()
    }

    /// The keys go to the files.
    private func focusTraySheet() {
        guard let panel, let root = panel.contentView else { return }
        root.layoutSubtreeIfNeeded()
        if let sheet = StageTraySheetView.first(in: root) { panel.makeFirstResponder(sheet) }
    }

    /// Every card of the shelf: used while another app is in front, and sized by its panel.
    static func cardHost(_ view: some View) -> NSView {
        let host = ShelfHostingView(rootView: view.environment(\.keepsProminentBlue, true))
        host.sizingOptions = []
        return host
    }

    /// `view`, whose panel follows its size as files and choices come and go.
    private func fitting(_ view: some View, in panel: NSPanel) -> NSView {
        let host = Self.cardHost(view
            .onGeometryChange(for: CGSize.self, of: \.size) { [weak self, weak panel] size in
                // A turn later, never inside the window's own layout pass, where AppKit throws.
                DispatchQueue.main.async { if let panel { self?.fit(panel, to: size) } }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top))
        host.frame = CGRect(origin: .zero, size: panel.frame.size)
        host.autoresizingMask = [.width, .height]
        return host
    }

    /// Gives a card's panel the size its content has now. Its top stays where it is while there is room below.
    private func fit(_ card: NSPanel, to size: CGSize) {
        guard size.width > 0, size.height > 0, card === panel || card === stepsPanel, card.frame.size != size else { return }
        let top = CGPoint(x: card.frame.midX, y: card.frame.maxY)
        card.setFrame(Self.onScreen(CGRect(x: top.x - size.width / 2, y: top.y - size.height, width: size.width, height: size.height),
                                    near: CGPoint(x: top.x, y: top.y - 1)), display: true)
    }

    func toggleTraySteps() {
        if showsTraySteps { closeTraySteps() } else { openTraySteps() }
    }

    private func openTraySteps() {
        guard showsTray, let panel else { return }
        let view = StageTrayStepsView()
        let size = NSHostingController(rootView: view).sizeThatFits(in: CGSize(width: 2000, height: 2000))
        let center = CGPoint(x: panel.frame.midX, y: panel.frame.midY)
        let bounds = (NSScreen.screens.first { $0.frame.contains(center) } ?? NSScreen.main)?.visibleFrame ?? panel.frame
        let places = ShakeShelfDrop.stepsPlace(tray: panel.frame, steps: size, in: bounds, margin: ShakeShelfView.margin)
        let steps = Self.makePanel(places.steps)
        steps.contentView = fitting(view, in: steps)
        if panel.frame != places.tray { panel.setFrame(places.tray, display: true, animate: !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion) }
        stepsPanel = steps
        showsTraySteps = true
        panel.addChildWindow(steps, ordered: .above)
    }

    func closeTraySteps() {
        showsTraySteps = false
        guard let steps = stepsPanel else { return }
        stepsPanel = nil
        steps.parent?.removeChildWindow(steps)
        steps.orderOut(nil)
        if showsTray { panel?.makeKey() }
    }

    /// Space: the selected files in Quick Look, or all when none is selected.
    func previewTray() {
        let files = StageTray.shared.chosen.map(\.url)
        guard !files.isEmpty else { return }
        QuickLookPreviewPresenter.show(stageTray: files)
    }

    /// Keys the tray answers wherever the focus is in it.
    fileprivate func trayKey(_ event: NSEvent) -> Bool {
        guard showsTray, event.type == .keyDown, !(event.window?.firstResponder is NSText),
              event.modifierFlags.intersection([.command, .shift, .option, .control]) == .command else { return false }
        switch event.charactersIgnoringModifiers {
        case "z": StageTray.shared.undo()
        case "a": StageTray.shared.selection = Set(StageTray.shared.entries.map(\.id))
        default: return false
        }
        return true
    }

    private static func makePanel(_ frame: CGRect) -> ShakeShelfPanel {
        let panel = ShakeShelfPanel(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.ignoresMouseEvents = false
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.level = .statusBar
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        PreviewWindowCaptureExclusion.shared.register(window: panel)
        return panel
    }

    private func runPipeline(_ files: [URL], pipeline: DropPipeline, optionHeld: Bool) {
        guard let panel else { return }
        guard let run = DropZoneCoordinator.shared.startRun(files: files, pipeline: pipeline, optionOverridesShare: optionHeld) else {
            dismiss()
            return
        }
        // The run's now (DropPipelineRun.discard).
        received = []
        showPipelineRun(run, in: panel, menuBarAnchor: nil)
    }

    private func showPipelineRun(_ run: DropPipelineRun, in targetPanel: NSPanel, menuBarAnchor: CGRect?) {
        stopWatchingDrag()
        closeTraySteps()
        showsTray = false
        showsShelf = false
        showsPipelineRun = true
        targeted = nil
        let view = ShakeShelfPipelineRunHost(run: run) { [weak self] in
            self?.closePipelinePanel()
        }
        let size = NSHostingController(rootView: view).sizeThatFits(in: CGSize(width: 2000, height: 2000))
        let anchorPoint: CGPoint
        let origin: CGPoint
        if let anchor = menuBarAnchor {
            anchorPoint = CGPoint(x: anchor.midX, y: anchor.minY)
            origin = CGPoint(x: anchor.midX - size.width / 2, y: anchor.minY - size.height + ShakeShelfView.margin - 4)
        } else {
            let top = CGPoint(x: targetPanel.frame.midX, y: targetPanel.frame.maxY)
            anchorPoint = top
            origin = CGPoint(x: top.x - size.width / 2, y: top.y - size.height)
        }
        install(view, in: targetPanel)
        targetPanel.setFrame(Self.onScreen(CGRect(origin: origin, size: size), near: anchorPoint), display: true)
        targetPanel.orderFrontRegardless()
        targetPanel.makeKey()
    }

    /// Closes the pipeline run panel; if a run is still active, it keeps running in the background
    /// with live progress on the menu bar icon.
    private func closePipelinePanel() {
        if let run = DropZoneCoordinator.shared.activeRun, !run.phase.isActive {
            DropZoneCoordinator.shared.clearFinishedRun()
        }
        panel?.orderOut(nil)
        panel = nil
        showsShelf = false
        showsPipelineRun = false
        targeted = nil
    }

    private func showOptions(_ files: [URL], gallery: Bool) {
        guard let panel else { return }
        stopWatchingDrag()
        showsShelf = false
        targeted = nil
        let view = ShakeShelfOptions(files: files, gallery: gallery)
        let size = NSHostingController(rootView: view).sizeThatFits(in: CGSize(width: 2000, height: 2000))
        let top = CGPoint(x: panel.frame.midX, y: panel.frame.maxY)
        install(view, in: panel)
        panel.setFrame(Self.onScreen(CGRect(x: top.x - size.width / 2, y: top.y - size.height, width: size.width, height: size.height),
                                     near: top), display: true)
        // Key without activating Sukusho, so the title and password fields take typing.
        panel.makeKey()
    }

    // MARK: - Holding

    private func showHolding(_ files: [URL], format: ShelfOptimization.Format) {
        guard let panel else { return }
        stopWatchingDrag()
        showsShelf = false
        targeted = nil
        let model = ShelfOptimization(files: files, format: format, optimizer: .shared, effort: OptimizePreferences.effort) { $0.target }
        stage.show(model)
        let offersCloud = offersCloud
        let workerSupportsGalleries = CloudLibraryModel.shared.supportsGalleries
        let view = ShakeShelfHolding(model: model, offersCloud: offersCloud, workerSupportsGalleries: workerSupportsGalleries) { [weak self] in
            self?.finishHolding($0)
        }
        let size = NSHostingController(rootView: view).sizeThatFits(in: CGSize(width: 2000, height: 2000))
        let top = CGPoint(x: panel.frame.midX, y: panel.frame.maxY)
        install(view, in: panel)
        panel.setFrame(Self.onScreen(CGRect(x: top.x - size.width / 2, y: top.y - size.height, width: size.width, height: size.height),
                                     near: top), display: true)
        // Key without activating Sukusho, so Esc and the buttons work while another app stays in front.
        panel.makeKey()
        AccessibilityNotification.Announcement("\(format == .same ? "Optimizing" : "Converting") "
            + (files.count == 1 ? "1 file" : "\(files.count) files") + " on the Sukusho shelf.").post()
    }

    /// Esc on the list is Done; on a pipeline run it tucks the panel; anywhere else it puts the shelf away.
    func escape() {
        if showsTraySteps { closeTraySteps() }
        else if holding != nil { finishHolding(.done) }
        else if showsPipelineRun { closePipelinePanel() }
        else { dismiss() }
    }

    func finishHolding(_ finish: Finish) {
        // One choice at a time: until it is done, the results on the list are its to work with (ShelfOptimization.finishing).
        guard let holding, !holding.isFinishing else { return }
        if case .done = finish {
            holding.stop()
            holding.discard()
            dismiss()
            return
        }
        // Every other choice reads whole files: to see that each is still the one its result was made from,
        // and to save. That happens off the main actor, with the list still up and its controls off.
        // By the time it is done the shelf may have been put away and opened again for other files. This
        // choice then finishes with its own list's results and leaves the shelf alone: it dismisses,
        // clears or changes the shelf only while its list is still the one on show (ShelfStage.finish).
        Task {
            if case .save(let replacing, let askWhere) = finish {
                // Each new file beside its original (or in a folder chosen with Option), as
                // "name optimized.png" or "name.webp", or with `replacing` in its place, with the original in the
                // Trash (ShelfFileSave). Files with no place of their own go to the save folder.
                let done = await stage.finish(holding) { rows -> (outcomes: [(row: UUID, outcome: ShelfFileSave.Outcome)], folder: URL?)? in
                    let saveFolder = ScreendropPreferences.exportDirectory
                    var chosen: URL?
                    if !replacing, askWhere {
                        let toSave = ShelfOptimization.rowsToSave(from: rows, replacing: false)
                        let initial = holding.goesToSaveFolder ? saveFolder : toSave.first?.file.deletingLastPathComponent()
                        let count = toSave.count
                        guard count > 0, let picked = await self.chooseSaveFolder(initial: initial, count: count) else { return nil }
                        chosen = picked
                    }
                    let folder = chosen
                    let outcomes = await Task.detached {
                        ShelfOptimization.rowsToSave(from: rows, replacing: replacing).compactMap { row -> (row: UUID, outcome: ShelfFileSave.Outcome)? in
                            let destination = ShelfFileSave.folder(for: row.file, chosen: folder, saveFolder: saveFolder)
                            if !replacing, row.savesAsReceived {
                                let identity = FileIdentity(row.file)
                                return (row.id, ShelfFileSave.save(row.file, of: row.file, identity: identity, outputIdentity: identity,
                                                                   replacing: false, in: destination))
                            }
                            guard let result = row.result else { return nil }
                            return (row.id, ShelfFileSave.save(result.url, of: row.file, identity: result.source,
                                                               outputIdentity: result.output, replacing: replacing, in: destination))
                        }
                    }.value
                    return (outcomes, folder ?? (holding.goesToSaveFolder ? saveFolder : nil))
                }
                guard let done else { return }
                guard let saved = done.value else {
                    if !done.isShowing { holding.discard() }
                    return
                }
                // After a failure the list stays, to try Copy or another folder. What was saved isn't saved again.
                if stage.end(holding, failed: holding.noteSaved(saved.outcomes)) { dismiss() }
                report(saved.outcomes.map(\.outcome), replacing: replacing, folder: saved.folder)
                return
            }
            let isGallery: Bool = if case .gallery = finish { true } else { false }
            guard let done = await stage.finish(holding, {
                isGallery ? await ShelfOptimization.galleryFiles(of: $0) : await ShelfOptimization.currentFiles(of: $0)
            }) else { return }
            let files = done.value
            // Nothing Sukusho could read is left to hand over (the buttons are off for that; this is the guard).
            guard !files.isEmpty else {
                holding.discard()
                if done.isShowing { dismiss() }
                return
            }
            let toast = CaptureTextFeedbackPresenter.shared
            switch finish {
            case .share, .gallery, .upload:
                // Both go on in the shelf's panel, or put it away. With its list gone from the shelf there is
                // nowhere to go on: the results go and the shelf stays as it is.
                guard done.isShowing else { return holding.discard() }
                if case .gallery = finish,
                   !ShakeShelfFiles.canShareGallery(files, workerSupportsGalleries: CloudLibraryModel.shared.supportsGalleries) {
                    holding.discard()
                    toast.showDone("Galleries Need 2 or More Images", detail: "Too few readable images remained for a gallery.",
                                   symbol: "square.grid.2x2", displayID: Self.display)
                    dismiss()
                    return
                }
                // The results stay until the next launch: the upload reads them after the shelf is gone.
                stage.putAway()
                if case .upload = finish {
                    start(files, gallery: false, options: .savedDefaults)
                } else if case .gallery = finish {
                    showOptions(files, gallery: true)
                } else {
                    showOptions(files, gallery: false)
                }
            case .copy:
                let copied = stage.handOver(holding) { try VideoFileActions.copyFilesToClipboard(from: files) }
                if let error = copied.error {
                    toast.showDone("Couldn’t Copy", detail: error.localizedDescription, symbol: "exclamationmark.triangle", displayID: Self.display)
                } else {
                    toast.showDone(files.count == 1 ? "File Copied" : "\(files.count) Files Copied",
                                   detail: files.count == 1 ? files[0].lastPathComponent : "Ready to paste", displayID: Self.display)
                }
                if copied.closes { dismiss() }
            case .save, .done:
                break
            }
        }
    }

    /// Asks where to put the saved files when Option is held on Save. Lowers the status-bar shelf while
    /// the folder picker is open so the shelf doesn't float over it.
    private func chooseSaveFolder(initial: URL?, count: Int) async -> URL? {
        let shelfPanel = panel
        let savedLevel = shelfPanel?.level
        shelfPanel?.level = .normal
        defer {
            if let shelfPanel, let savedLevel, panel === shelfPanel {
                shelfPanel.level = savedLevel
                shelfPanel.makeKey()
            }
        }
        let openPanel = NSOpenPanel()
        openPanel.title = count == 1 ? "Save Optimized File" : "Save Optimized Files"
        openPanel.prompt = "Save Here"
        openPanel.canChooseDirectories = true
        openPanel.canChooseFiles = false
        openPanel.canCreateDirectories = true
        openPanel.allowsMultipleSelection = false
        openPanel.directoryURL = initial
        NSApp.activate(ignoringOtherApps: true)
        return await openPanel.begin() == .OK ? openPanel.url : nil
    }

    /// Says what a Save did. A file changed since it was optimized was left exactly as it is. When any
    /// original or retained backup needs recovery (Trash refused it, or Foundation relocated it before a
    /// replacement failure), show a persistent alert with Reveal in Finder instead of a transient toast.
    private func report(_ outcomes: [ShelfFileSave.Outcome], replacing: Bool, folder: URL? = nil) {
        let summary = ShelfFileSave.summary(of: outcomes, replacing: replacing, folder: folder)
        if !summary.recoveryURLs.isEmpty {
            // Below the alert, if the shelf is still up.
            let level = panel?.level
            panel?.level = .normal
            defer { if let level { panel?.level = level } }
            NSApp.activate(ignoringOtherApps: true)
            let alert = NSAlert()
            alert.alertStyle = .warning
            alert.messageText = summary.isFailure
                ? summary.title
                : (summary.recoveryURLs.count == 1 ? "Original Couldn’t Be Moved to the Trash"
                    : "Originals Couldn’t Be Moved to the Trash")
            alert.informativeText = summary.detail
            alert.addButton(withTitle: "Reveal in Finder")
            alert.addButton(withTitle: "OK")
            if alert.runModal() == .alertFirstButtonReturn {
                NSWorkspace.shared.activateFileViewerSelecting(summary.recoveryURLs)
            }
            return
        }
        let toast = CaptureTextFeedbackPresenter.shared
        if summary.isFailure {
            toast.showDone(summary.title, detail: summary.detail, symbol: "exclamationmark.triangle", displayID: Self.display)
        } else if summary.saved.isEmpty {
            toast.showDone(summary.title, detail: summary.detail, symbol: "equal.circle", displayID: Self.display)
        } else {
            toast.showDone(summary.title, detail: summary.detail, displayID: Self.display)
        }
        if !summary.saved.isEmpty { NSWorkspace.shared.activateFileViewerSelecting(summary.saved) }
    }

    /// `missing` says which dropped files never came: these messages take the place of the one that said so.
    func start(_ files: [URL], gallery: Bool, options: CloudUploadOptions, missing: String? = nil) {
        // The upload reads them after the shelf is gone; they stay until the next launch, as results do.
        received = []
        dismiss()
        let cloud = CloudLibraryModel.shared
        let toast = CaptureTextFeedbackPresenter.shared
        let display = Self.display
        guard CloudUploader.shared.isConfigured, cloud.fileUploads == nil else { return }
        if gallery {
            toast.showWorking("Sharing \(files.count) images…", detail: missing ?? "As one gallery", displayID: display)
            cloud.shareGallery(files, options: options) { link in
                guard link != nil else { return Self.showFailure() }
                toast.showDone(ActionFeedback.linksCopied(1), detail: missing ?? "A gallery of \(files.count) images", displayID: display)
            }
        } else {
            let one = files.count == 1 ? files[0].lastPathComponent : nil
            toast.showWorking(one == nil ? "Uploading \(files.count) files…" : "Uploading file…",
                              detail: missing ?? one ?? "One link each", displayID: display)
            cloud.uploadFiles(files, options: options) { copied, failed in
                guard copied > 0 else { return Self.showFailure() }
                toast.showDone(ActionFeedback.linksCopied(copied), detail: missing ?? one ?? "One link each, ready to paste", displayID: display)
                if failed { CaptureLibraryModel.shared.show() }
            }
        }
    }

    func dismiss() {
        stopWatchingDrag()
        receipt?.cancel()
        receipt = nil
        // Not under a choice that is still reading them; those go at the next launch.
        if holding?.isFinishing != true { ShelfReceivedFiles.discard(received) }
        received = []
        stage.putAway()
        showsTray = false
        closeTraySteps()
        panel?.orderOut(nil)
        panel = nil
        showsShelf = false
        showsPipelineRun = false
        targeted = nil
        detector.reset()
    }

    private func stopWatchingDrag() {
        isDragOverTray = false
        dragEndTimer?.invalidate()
        dragEndTimer = nil
        releasedAt = nil
        appInFront = nil
    }

    /// `takesDrops` is for the tiles: the drop view lies over them.
    private func install(_ view: some View, in panel: NSPanel, takesDrops: Bool = false) {
        // The panel sets the size and the hosting view follows, as the capture bars do.
        let host = Self.cardHost(view)
        guard takesDrops else {
            panel.contentView = host
            return
        }
        let container = NSView(frame: CGRect(origin: .zero, size: panel.frame.size))
        let pillFrame = ShakeShelfDrop.pillFrame(in: container.bounds, margin: ShakeShelfView.margin)
        // `panel.ignoresMouseEvents = false` disables WindowServer's alpha-based shape pass-through on the
        // Liquid Glass panel; `ShelfDropView` spans the visible rounded pill and holds drag ownership across
        // its inset, tile gaps, and caption so Finder behind the panel never lights up while crossing them.
        let drops = ShelfDropView(frame: pillFrame, cornerRadius: DS.Radius.panel)
        host.frame = container.bounds
        host.autoresizingMask = [.width, .height]
        drops.autoresizingMask = [.width, .height]
        container.addSubview(host)
        container.addSubview(drops)
        drops.registerForDraggedTypes(ShelfDrag.types)
        let types = drops.registeredDraggedTypes.map(\.rawValue).joined(separator: ", ")
        shelfNote("drop view registered for \(types), frame \(NSStringFromRect(drops.frame))")
        panel.contentView = container
    }

    /// The Library's alert says what failed; a cancel from the Files page's Stop says nothing.
    private static func showFailure() {
        CaptureTextFeedbackPresenter.shared.dismissWorking()
        if CaptureLibraryModel.shared.errorMessage != nil { CaptureLibraryModel.shared.show() }
    }

    private static var display: CGDirectDisplayID? { ActiveDisplayResolver.activeDisplayID(preferPointer: true) }

    /// The pointer in window coordinates, from Quartz's top-left position. `NSEvent.mouseLocation` can
    /// disagree with the screens' frames: in the macOS 27.0.1 test VM it said y 539 while the only
    /// screen's frame ran from y -1021 to 0, and the shelf landed at the top of the screen.
    private static var pointer: CGPoint {
        guard let location = CGEvent(source: nil)?.location, let primary = NSScreen.screens.first else { return NSEvent.mouseLocation }
        return CGPoint(x: location.x, y: primary.frame.maxY - location.y)
    }

    private static func onScreen(_ frame: CGRect, near point: CGPoint) -> CGRect {
        guard let bounds = (NSScreen.screens.first { $0.frame.contains(point) } ?? NSScreen.main)?.visibleFrame else { return frame }
        var frame = frame
        frame.origin.x = min(max(frame.minX, bounds.minX), bounds.maxX - frame.width)
        frame.origin.y = min(max(frame.minY, bounds.minY), bounds.maxY - frame.height)
        return frame
    }
}

private final class ShakeShelfPanel: NSPanel {
    override var canBecomeKey: Bool { true }

    /// A drag that rests on a window makes it key and brings its app to the front (AppKit's spring-loading), so Esc would
    /// close the grid and never reach the app the drag came from: the drag went on, and a release moved the files.
    /// AppKit leaves out a window that is main already, so the grid says it is while a drag can be over it, and the
    /// Stage Tray while one is.
    override var isMainWindow: Bool {
        ShakeToUpload.shared.showsShelf || ShakeToUpload.shared.isDragOverTray || super.isMainWindow
    }

    override func cancelOperation(_ sender: Any?) {
        ShakeToUpload.shared.escape()
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if ShakeToUpload.shared.trayKey(event) { return true }
        if ShakeShelfFiles.isSaveToFolderShortcut(eventType: event.type,
                                                  characters: event.charactersIgnoringModifiers,
                                                  modifiers: event.modifierFlags),
           let holding = ShakeToUpload.shared.holding,
           !holding.isWorking, !holding.isFinishing, holding.canSave {
            ShakeToUpload.shared.finishHolding(.save(replacing: false, askWhere: true))
            return true
        }
        return super.performKeyEquivalent(with: event)
    }
}

/// Unified 2-row Liquid Glass Drop Grid:
/// Row 1 holds today's quick one-shot tiles; Row 2 holds saved chains plus the Stage Tray tile.
struct ShakeShelfView: View {
    static let contentWidth: CGFloat = 456
    static let tileHeight: CGFloat = 62
    static func tileWidth(of count: Int) -> CGFloat { (contentWidth + DS.Space.m) / CGFloat(max(1, count)) - DS.Space.m }
    static let chainTileHeight: CGFloat = 74
    static let inset = DS.Space.ml
    /// Room around the glass for its shadow.
    static let margin = DS.Space.l

    let tiles: [ShakeToUpload.Tile]
    let chains: [DropPipeline]
    let files: [URL]
    /// Cloud is set up but busy, so the sharing tiles are left out this time.
    var isUploading = false
    @State private var shelf = ShakeToUpload.shared
    @State private var appeared = false
    @AppStorage(OptimizePreferences.webPQualityKey) private var webPQuality = OptimizePreferences.defaultQuality
    @AppStorage(OptimizePreferences.webPLosslessKey) private var defaultWebPLossless = true
    @AppStorage(OptimizePreferences.jpegQualityKey) private var jpegQuality = OptimizePreferences.defaultQuality
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        VStack(alignment: .leading, spacing: DS.Space.m) {
            HStack {
                sectionEyebrow("Quick Actions")
                Spacer(minLength: 8)
                if tiles.contains(.share) {
                    Text("⌥ Skips Share Options")
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(Palette.secondaryLabel)
                }
            }

            HStack(spacing: DS.Space.m) {
                ForEach(tiles, id: \.self) { quickTile($0) }
            }

            HStack {
                sectionEyebrow("Pipelines")
                Spacer(minLength: 8)
                Text("Edit in Library › Pipelines")
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(Palette.secondaryLabel)
            }

            HStack(spacing: DS.Space.m) {
                ForEach(chains) { chainTile($0) }
            }

            stageTrayTile

            Text(caption)
                .font(shelf.targeted != nil ? DS.TypeScale.labelSemibold : DS.TypeScale.label)
                .foregroundStyle(shelf.targeted != nil ? Palette.label : Palette.secondaryLabel)
                .lineLimit(1)
                .truncationMode(.middle)
                .frame(maxWidth: .infinity)
                .accessibilityHidden(true)
        }
        .frame(width: Self.contentWidth)
        .padding(Self.inset)
        .floatingGlass(in: RoundedRectangle(cornerRadius: DS.Radius.panel, style: .continuous))
        .scaleEffect(appeared || reduceMotion ? 1 : 0.94)
        .padding(Self.margin)
        .onAppear {
            withAnimation(reduceMotion ? nil : .spring(duration: 0.22, bounce: 0.25)) { appeared = true }
        }
    }

    private func sectionEyebrow(_ text: String) -> some View {
        Text(text)
            .font(.inspectorSectionHeader)
            .foregroundStyle(Palette.label)
            .accessibilityAddTraits(.isHeader)
    }

    private func stepChips(for chain: DropPipeline) -> [String] {
        chain.stepChips(
            defaultWebPLossless: defaultWebPLossless,
            webPQuality: Int(webPQuality),
            jpegQuality: Int(jpegQuality)
        )
    }

    private var caption: String {
        switch shelf.targeted {
        case .quick(let tile):
            return ShakeShelfDrop.caption(
                fileNames: files.map(\.lastPathComponent),
                targetedTitle: tile.title,
                targetedIsShare: tile == .share,
                offersShare: tiles.contains(.share),
                isUploading: isUploading
            )
        case .chain(let id):
            if let chain = chains.first(where: { $0.id == id }) {
                let what = files.count == 1 ? files[0].lastPathComponent : "\(files.count) files"
                let steps = stepChips(for: chain).joined(separator: " → ")
                return "\(chain.name) · \(what) · \(steps)"
            }
        case .stageTray:
            let what = files.count == 1 ? files[0].lastPathComponent : "\(files.count) files"
            return "Stage Tray · \(what)"
        case nil:
            break
        }
        return ShakeShelfDrop.caption(
            fileNames: files.map(\.lastPathComponent),
            targetedTitle: nil,
            targetedIsShare: false,
            offersShare: tiles.contains(.share),
            isUploading: isUploading
        )
    }

    private func quickTile(_ tile: ShakeToUpload.Tile) -> some View {
        let target = ShakeToUpload.ShelfTarget.quick(tile)
        let isTargeted = shelf.targeted == target
        let isDimmed = shelf.targeted != nil && !isTargeted
        let tileShape = RoundedRectangle(cornerRadius: DS.Radius.panel - Self.inset, style: .continuous)
        return VStack(spacing: DS.Space.s) {
            Image(systemName: tile.symbol)
                .font(.system(size: 19, weight: isTargeted ? .semibold : .medium))
                .frame(height: 24)
            Text(tile.title)
                .font(DS.TypeScale.labelSemibold)
                .lineLimit(1)
        }
        .foregroundStyle(isTargeted ? Palette.onAccent : Palette.label)
        .frame(maxWidth: .infinity)
        .frame(height: Self.tileHeight)
        .background(isTargeted ? Palette.accent : Palette.selectedFill, in: tileShape)
        .overlay(tileShape.strokeBorder(Palette.onAccent.opacity(isTargeted ? 0.9 : 0), lineWidth: 2))
        .shadow(color: isTargeted ? Palette.accent.opacity(0.55) : .clear, radius: 6)
        .scaleEffect(isTargeted && !reduceMotion ? 1.04 : 1)
        .opacity(isDimmed ? 0.55 : 1)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: shelf.targeted)
        .overlay(ShelfTileMarker(target: target))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(tile.spokenTitle)
        .accessibilityHint("Drop the dragged files here")
    }

    private func chainTile(_ chain: DropPipeline) -> some View {
        let target = ShakeToUpload.ShelfTarget.chain(chain.id)
        let isTargeted = shelf.targeted == target
        let isDimmed = shelf.targeted != nil && !isTargeted
        let tileShape = RoundedRectangle(cornerRadius: DS.Radius.panel - Self.inset, style: .continuous)
        return VStack(spacing: 4) {
            Image(systemName: chain.symbol)
                .font(.system(size: 16, weight: isTargeted ? .semibold : .medium))
                .frame(height: 20)
            Text(chain.name)
                .font(DS.TypeScale.labelSemibold)
                .lineLimit(1)
                .minimumScaleFactor(0.85)
            Text(chain.gridSubtitle)
                .font(DS.TypeScale.label)
                .foregroundStyle(isTargeted ? Palette.onAccent.opacity(0.92) : Palette.secondaryLabel)
                .lineLimit(1)
                .minimumScaleFactor(0.85)
        }
        .padding(.horizontal, DS.Space.s)
        .foregroundStyle(isTargeted ? Palette.onAccent : Palette.label)
        .frame(maxWidth: .infinity)
        .frame(height: Self.chainTileHeight)
        .background(isTargeted ? Palette.accent : Palette.selectedFill, in: tileShape)
        .overlay(tileShape.strokeBorder(Palette.onAccent.opacity(isTargeted ? 0.9 : 0), lineWidth: 2))
        .shadow(color: isTargeted ? Palette.accent.opacity(0.55) : .clear, radius: 6)
        .scaleEffect(isTargeted && !reduceMotion ? 1.04 : 1)
        .opacity(isDimmed ? 0.55 : 1)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: shelf.targeted)
        .overlay(ShelfTileMarker(target: target))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(chain.name): \(stepChips(for: chain).joined(separator: ", "))")
        .accessibilityHint("Drop the dragged files to run this chain")
    }

    private var stageTrayTile: some View {
        let target = ShakeToUpload.ShelfTarget.stageTray
        let isTargeted = shelf.targeted == target
        let isDimmed = shelf.targeted != nil && !isTargeted
        let tileShape = RoundedRectangle(cornerRadius: DS.Radius.panel - Self.inset, style: .continuous)
        let held = StageTray.shared.entries
        return HStack(spacing: DS.Space.l) {
            Image(systemName: "tray.and.arrow.down")
                .font(.system(size: 19, weight: isTargeted ? .semibold : .medium))
            VStack(alignment: .leading, spacing: 1) {
                Text("Stage Tray").font(DS.TypeScale.labelSemibold)
                Text(trayNote)
                    .font(DS.TypeScale.label)
                    .foregroundStyle(isTargeted ? Palette.onAccent.opacity(0.92) : Palette.secondaryLabel)
            }
            .lineLimit(1)
            Spacer(minLength: 0)
            HStack(spacing: DS.Space.xs) {
                // The newest three.
                ForEach(held.suffix(3)) { entry in
                    ShelfPicture(url: StageTray.shared.found.contains(entry.id) ? entry.url : nil, size: CGSize(width: 38, height: 28))
                }
            }
        }
        .padding(.horizontal, DS.Space.l)
        .foregroundStyle(isTargeted ? Palette.onAccent : Palette.label)
        .frame(maxWidth: .infinity)
        .frame(height: Self.tileHeight)
        .background(isTargeted ? Palette.accent : Palette.fill, in: tileShape)
        .overlay {
            if isTargeted {
                tileShape.strokeBorder(Palette.onAccent.opacity(0.9), lineWidth: 2)
            } else {
                tileShape.strokeBorder(Palette.strongHairline, style: StrokeStyle(lineWidth: 1, dash: [4, 3]))
            }
        }
        .shadow(color: isTargeted ? Palette.accent.opacity(0.55) : .clear, radius: 6)
        .scaleEffect(isTargeted && !reduceMotion ? 1.04 : 1)
        .opacity(isDimmed ? 0.55 : 1)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: shelf.targeted)
        .overlay(ShelfTileMarker(target: target))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Stage Tray. \(trayNote)")
    }

    private var trayNote: String {
        let held = StageTray.shared.entries.count
        let these = files.count == 1 ? "this one" : files.isEmpty ? "more" : "these \(files.count)"
        return held == 0 ? "Keeps files until you take them out." : "Holds \(StageTrayView.files(held)). Drop to add \(these)."
    }
}

/// Says where a tile is, for the drop view: a bare AppKit view over the tile that takes no events itself.
struct ShelfTileMarker: NSViewRepresentable {
    let target: ShakeToUpload.ShelfTarget

    func makeNSView(context: Context) -> MarkerView {
        let view = MarkerView()
        view.target = target
        return view
    }

    func updateNSView(_ view: MarkerView, context: Context) {
        view.target = target
    }

    final class MarkerView: NSView {
        var target = ShakeToUpload.ShelfTarget.quick(.optimize)

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        /// Every marker under `view`, wherever SwiftUI put it.
        static func all(under view: NSView) -> [MarkerView] {
            view.subviews.flatMap { ($0 as? MarkerView).map { [$0] } ?? all(under: $0) }
        }
    }
}

/// The shelf's drop target: one AppKit view covering the visible glass pill, registered for file drags before
/// the panel is on screen. Finds any Row 1 quick tile, Row 2 saved chain, or Stage Tray from its marker, keeps
/// drag ownership across the whole pill so Finder behind never lights up, and reads files inside the drop.
private final class ShelfDropView: NSView {
    private let cornerRadius: CGFloat
    private var lastTarget: ShakeToUpload.ShelfTarget?

    init(frame: CGRect, cornerRadius: CGFloat) {
        self.cornerRadius = cornerRadius
        super.init(frame: frame)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func hitTest(_ point: NSPoint) -> NSView? {
        let local = convert(point, from: superview)
        let path = NSBezierPath(roundedRect: bounds, xRadius: cornerRadius, yRadius: cornerRadius)
        return path.contains(local) ? self : nil
    }

    private func target(for sender: NSDraggingInfo) -> ShakeToUpload.ShelfTarget? {
        guard let root = superview else { return nil }
        let point = convert(sender.draggingLocation, from: nil)
        let markers = ShelfTileMarker.MarkerView.all(under: root)
        let rects = markers.map { $0.convert($0.bounds, to: self) }
        return ShakeShelfDrop.tileIndex(at: point, in: rects).map { markers[$0].target }
    }

    private func clearTarget() {
        lastTarget = nil
        ShakeToUpload.shared.setTargeted(nil)
    }

    /// Over a tile, report `.copy` (when allowed); elsewhere inside the pill, keep `.generic` so Finder behind
    /// the shelf never lights up while the pointer crosses the inset, tile gaps or caption.
    private func follow(_ sender: NSDraggingInfo, _ what: String) -> NSDragOperation {
        let hit = target(for: sender)
        if what != "updated" || hit != lastTarget {
            shelfNote("drag \(what): at \(NSStringFromPoint(convert(sender.draggingLocation, from: nil))), target \(String(describing: hit)), "
                + "source allows \(sender.draggingSourceOperationMask.rawValue), markers \(ShelfTileMarker.MarkerView.all(under: superview ?? self).count)")
        }
        lastTarget = hit
        ShakeToUpload.shared.setTargeted(hit)
        return ShakeShelfDrop.dragOperation(overTile: hit != nil, sourceMask: sender.draggingSourceOperationMask)
    }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        follow(sender, "entered")
    }

    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
        follow(sender, "updated")
    }

    override func draggingExited(_ sender: NSDraggingInfo?) {
        shelfNote("drag exited")
        clearTarget()
    }

    override func draggingEnded(_ sender: NSDraggingInfo) {
        shelfNote("drag ended")
        clearTarget()
    }

    override func concludeDragOperation(_ sender: NSDraggingInfo?) {
        clearTarget()
    }

    override func prepareForDragOperation(_ sender: NSDraggingInfo) -> Bool {
        let hit = target(for: sender)
        shelfNote("prepare for drop: target \(String(describing: hit))")
        return hit != nil
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        let hit = target(for: sender)
        clearTarget()
        // Promised files can only be asked for in here (ShelfReceipt.receive).
        guard let hit, let receipt = ShelfReceipt.receive(sender.draggingPasteboard) else { return false }
        shelfNote("perform drop: target \(hit), \(receipt.total) files, promised \(receipt.folder != nil)")
        // Once the drop is over: the shelf swaps its content and moves its window, which is not for the
        // middle of a drag session.
        DispatchQueue.main.async { ShakeToUpload.shared.drop(receipt, on: hit) }
        return true
    }
}

/// Under the open Stage Tray: takes more files anywhere on it.
private final class StageTrayDropView: NSView {
    override init(frame: NSRect) {
        super.init(frame: frame)
        registerForDraggedTypes(ShelfDrag.types)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func hold(_ content: NSView) {
        content.frame = bounds
        addSubview(content)
    }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        // The tray's own files are here already.
        guard !(sender.draggingSource is StageTraySheetView) else { return [] }
        ShakeToUpload.shared.trayDragCount = max(1, ShelfDrag(sender.draggingPasteboard).files.count)
        ShakeToUpload.shared.isDragOverTray = true
        return ShakeShelfDrop.dragOperation(overTile: true, sourceMask: sender.draggingSourceOperationMask)
    }

    override func draggingExited(_ sender: NSDraggingInfo?) { ShakeToUpload.shared.isDragOverTray = false }
    override func draggingEnded(_ sender: NSDraggingInfo) { ShakeToUpload.shared.isDragOverTray = false }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        // Promised files can only be asked for in here (ShelfReceipt.receive).
        guard let receipt = ShelfReceipt.receive(sender.draggingPasteboard) else { return false }
        DispatchQueue.main.async { ShakeToUpload.shared.addToTray(receipt) }
        return true
    }
}

/// Hosts `DropPipelineRunCard` inside the floating Glass panel, seamlessly switching to
/// `CloudUploadOptionsPopover` when a chain pauses for Share Options (or Option-drop).
private struct ShakeShelfPipelineRunHost: View {
    let run: DropPipelineRun
    let onDismiss: () -> Void

    var body: some View {
        Group {
            if case .needsShareOptions(let files, let gallery) = run.phase {
                CloudUploadOptionsPopover(
                    suggestedTitle: gallery ? "\(files.count) images" : "",
                    showsTitle: gallery || files.count == 1,
                    encryptionUnavailable: gallery ? "Galleries can’t be end-to-end encrypted yet." : CloudShareSeal.unavailableReason(fileURLs: files),
                    onCancel: {
                        run.stop()
                        onDismiss()
                    }
                ) { options in
                    DropZoneCoordinator.shared.resumeShare(for: run, files: files, gallery: gallery, options: options)
                }
            } else {
                DropPipelineRunCard(run: run, compact: true, onDismiss: onDismiss)
                    .padding(DS.Space.l)
                    .frame(width: 368)
            }
        }
        .floatingGlass(in: RoundedRectangle(cornerRadius: DS.Radius.panel, style: .continuous))
        .padding(ShakeShelfView.margin)
    }
}

/// Share Options after a drop on Share… or Gallery…, in the shelf's place.
private struct ShakeShelfOptions: View {
    let files: [URL]
    let gallery: Bool

    var body: some View {
        CloudUploadOptionsPopover(
            suggestedTitle: gallery ? "\(files.count) images" : "",
            // One title can't name several files; a gallery's names the gallery.
            showsTitle: gallery || files.count == 1,
            encryptionUnavailable: gallery ? "Galleries can’t be end-to-end encrypted yet." : CloudShareSeal.unavailableReason(fileURLs: files),
            onCancel: { ShakeToUpload.shared.dismiss() }
        ) { options in
            ShakeToUpload.shared.start(files, gallery: gallery, options: options)
        }
        .floatingGlass(in: RoundedRectangle(cornerRadius: DS.Radius.panel, style: .continuous))
        .padding(ShakeShelfView.margin)
    }
}

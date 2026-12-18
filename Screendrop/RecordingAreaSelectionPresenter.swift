//
//  RecordingAreaSelectionPresenter.swift
//  Screendrop
//
//  Created by Codex on 01/05/26.
//

import AppKit
import QuartzCore
import ScreenCaptureKit

/// The drag-an-area picker: for an area recording and a scrolling capture on
/// one display, and for the Area screenshot and Capture Text on every display,
/// where Shift snaps to the box under the pointer and Option shows a loupe.
@MainActor
final class RecordingAreaSelectionPresenter {
    static let shared = RecordingAreaSelectionPresenter()
    /// Posted before the area picker opens its panels so another full-screen overlay (such as Color Picker) can close
    /// synchronously without linking into the hostless test target.
    static let willBeginSelectionNotification = Notification.Name("com.tommyent.Sukusho.areaSelectionWillBegin")

    private var panels: [NSPanel] = []
    private var completion: ((CGRect?) -> Void)?
    private var eventMonitor: Any?
    private var freezeTask: Task<Void, Never>?
    private var runningAppsObservation: NSKeyValueObservation?
    private var session = AreaPickerSession()

    private init() {}

    /// Ends the picker as cancelled when macOS's own Screenshot UI starts while it is open (sd-7l2f): see
    /// `AreaPickerSystemScreenshot`. NSWorkspace's launch notification never comes for that UI, but its running-
    /// applications list reports it, in time for ⇧⌘5 (VM, 27.2.1, three tries). Only new arrivals count, not the list
    /// as it is when the picker opens: that UI keeps running about 5 s after its toolbar closes, and a Capture Text
    /// started then must stay. The queued check is bound to this selection's `generation` (Sol, SP-1).
    /// Sukusho's own Capture Text and Area run `screencapture` only after this picker has closed; another capture
    /// started meanwhile, such as Window by its shortcut (`screencapture -w`), may start that UI too and so close the
    /// picker, as starting a different capture may (not seen live).
    private func watchSystemScreenshot(generation: Int) {
        guard runningAppsObservation == nil else { return }
        runningAppsObservation = NSWorkspace.shared.observe(\.runningApplications, options: [.new]) { [weak self] _, change in
            let bundleIDs = (change.newValue ?? []).map(\.bundleIdentifier)
            Task { @MainActor [weak self] in
                guard let self, self.session.cancels(generation, running: bundleIDs) else { return }
                self.finish(rect: nil)
            }
        }
    }

    private func stopWatchingSystemScreenshot() {
        runningAppsObservation?.invalidate()
        runningAppsObservation = nil
    }

    /// The drawn area in AppKit's global coordinates, or nil when cancelled. With `confirmTitle`, a drawn area waits
    /// with handles to move and resize it and a bar with that button and Cancel, rather than being taken as the drag
    /// ends (Fable #3: area recording started the moment the drag was released). Return takes it too, Escape cancels.
    /// With `windowSelection` (Scrolling Capture), drags stay inside the target window under `mouseDown` and a
    /// horizontal drag snaps to that window's visible bottom.
    func selectArea(on display: SCDisplay, confirmTitle: String? = nil,
                    windowSelection: ScrollingCaptureWindowSelection? = nil,
                    completion: @escaping (CGRect?) -> Void) {
        cancel()
        NotificationCenter.default.post(name: Self.willBeginSelectionNotification, object: nil)

        guard let screen = ActiveDisplayResolver.screen(for: display.displayID) ?? NSScreen.main else {
            completion(nil)
            return
        }

        self.completion = completion
        let pixelScale = CGSize(
            width: CGFloat(display.width) / max(screen.frame.width, 1),
            height: CGFloat(display.height) / max(screen.frame.height, 1)
        )
        show(on: screen, pixelScale: pixelScale, isScreenshot: false, confirmTitle: confirmTitle,
             windowSelection: windowSelection) { panel, localRect in
            CGRect(
                x: panel.frame.minX + localRect.minX,
                y: panel.frame.minY + localRect.minY,
                width: localRect.width,
                height: localRect.height
            )
        }
        revealPanels()
    }

    /// The picker of the Area screenshot and Capture Text, on every display:
    /// drag a free area, or hold Shift and click the highlighted box. Returns the area in global
    /// Quartz points (top-left origin), whole pixels, or nil when cancelled.
    /// `windows` are the on-screen app windows, front to back, in the same space.
    func selectScreenshotArea(windows: [CGRect]) async -> CGRect? {
        cancel()
        NotificationCenter.default.post(name: Self.willBeginSelectionNotification, object: nil)

        let showsHint = ScreendropPreferences.takeAreaPickerHint()
        return await withCheckedContinuation { continuation in
            completion = { continuation.resume(returning: $0) }
            for screen in NSScreen.screens {
                guard let displayID = ActiveDisplayResolver.displayID(for: screen) else { continue }
                let scale = screen.backingScaleFactor
                // Above the Dock, when it's at the bottom of this display.
                let hintInset = showsHint ? screen.visibleFrame.minY - screen.frame.minY + 28 : nil
                show(on: screen, pixelScale: CGSize(width: scale, height: scale), isScreenshot: true,
                     hintInset: hintInset) { panel, localRect in
                    // From the display's own top-left corner, so it doesn't matter where AppKit puts the screen.
                    let origin = CGDisplayBounds(displayID).origin
                    return CGRect(
                        x: origin.x + (localRect.minX * scale).rounded() / scale,
                        y: origin.y + ((panel.frame.height - localRect.maxY) * scale).rounded() / scale,
                        width: max(1, (localRect.width * scale).rounded()) / scale,
                        height: max(1, (localRect.height * scale).rounded()) / scale
                    )
                }
            }
            guard !panels.isEmpty else { return finish(rect: nil) }
            revealPanels()
            freezeTask = Task { await freezeFrames(windows: windows) }
        }
    }

    func cancel() {
        finish(rect: nil)
    }

    private func show(on screen: NSScreen, pixelScale: CGSize, isScreenshot: Bool, hintInset: CGFloat? = nil,
                      confirmTitle: String? = nil, windowSelection: ScrollingCaptureWindowSelection? = nil,
                      globalRect: @escaping (NSPanel, CGRect) -> CGRect) {
        let panel = RecordingAreaSelectionPanel(
            contentRect: screen.frame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.hasShadow = false
        // Order the nonactivating panel and install its cursor before showing the selection surface.
        panel.alphaValue = 0
        panel.animationBehavior = .none
        panel.level = .screenSaver
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.isReleasedWhenClosed = false
        panel.acceptsMouseMovedEvents = true
        // Set outright, a click on see-through pixels stays with the panel: the
        // box Shift highlights is a clear hole, and the click that takes it
        // must not go to the app underneath.
        panel.ignoresMouseEvents = false

        let selectionView = RecordingAreaSelectionView(
            frame: CGRect(origin: .zero, size: screen.frame.size),
            pixelScale: pixelScale,
            backingScale: screen.backingScaleFactor,
            isScreenshot: isScreenshot,
            hintInset: hintInset,
            confirmTitle: confirmTitle,
            windowSelection: windowSelection
        )
        selectionView.onCancel = { [weak self] in
            self?.finish(rect: nil)
        }
        selectionView.onSelect = { [weak self, weak panel] localRect in
            guard let self, let panel else {
                self?.finish(rect: nil)
                return
            }
            self.finish(rect: globalRect(panel, localRect))
        }

        panel.contentView = selectionView
        panel.makeFirstResponder(selectionView)
        // The first panel takes the keyboard; the rest only need the pointer.
        if panels.isEmpty {
            installEventMonitor()
            watchSystemScreenshot(generation: session.open())
            // One cursor stack entry for the selection, including selections spanning multiple displays.
            NSCursor.annotationPlus.push()
            panel.makeKeyAndOrderFront(nil)
        }
        panels.append(panel)
        panel.orderFrontRegardless()
        panel.resetCursorRects()
        panel.displayIfNeeded()
    }

    private func revealPanels() {
        let generation = session.generation
        Task { @MainActor in
            let cursor = NSCursor.annotationPlus
            let deadline = ContinuousClock.now + .milliseconds(500)
            var matchedLastFrame = false
            CATransaction.flush()
            // An inactive panel can be key before WindowServer displays its cursor.
            while session.generation == generation, panels.contains(where: { $0.frame.contains(NSEvent.mouseLocation) }) {
                cursor.set()
                guard let displayed = NSCursor.currentSystem else { break }
                let matches = displayed.hotSpot == cursor.hotSpot && displayed.image.size == cursor.image.size
                if matches && matchedLastFrame { break }
                // Keep the picker usable if macOS reports customized or unavailable artwork.
                guard ContinuousClock.now < deadline else { break }
                matchedLastFrame = matches
                try? await Task.sleep(for: .milliseconds(16))
            }
            guard session.generation == generation else { return }
            let mouse = NSEvent.mouseLocation
            let ownerIndex = AreaPickerGuides.owningDisplayIndex(for: mouse, in: panels.map(\.frame))
            for (index, panel) in panels.enumerated() {
                guard let view = panel.contentView as? RecordingAreaSelectionView else { continue }
                if index == ownerIndex {
                    view.syncPointer(screenLocation: mouse)
                } else {
                    view.clearPointer()
                }
            }
            for panel in panels {
                panel.displayIfNeeded()
                panel.alphaValue = 1
            }
        }
    }

    private func finish(rect: CGRect?) {
        // Whatever was queued for this selection is stale from here on (Sol, SP-1).
        session.close()
        let completion = completion
        self.completion = nil
        freezeTask?.cancel()
        freezeTask = nil
        removeEventMonitor()
        stopWatchingSystemScreenshot()
        if !panels.isEmpty {
            for panel in panels { panel.alphaValue = 0 }
            CATransaction.flush()
            for panel in panels {
                if let view = panel.contentView as? RecordingAreaSelectionView {
                    view.teardown()
                }
                panel.orderOut(nil)
                panel.contentView = nil
                panel.close()
            }
            NSCursor.pop()
            panels.removeAll()
        }
        completion?(rect)
    }

    private var views: [RecordingAreaSelectionView] {
        panels.compactMap { $0.contentView as? RecordingAreaSelectionView }
    }

    /// Freezes a frame of each display for the loupe and finds the boxes Shift
    /// snaps to. The picker is already up and usable while this runs.
    private func freezeFrames(windows: [CGRect]) async {
        guard let content = try? await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true) else {
            return
        }
        let overlays = Set(panels.map { CGWindowID($0.windowNumber) })
        let filters = RecordingDesktopFilter(
            content: content,
            includesAppWindows: PreviewWindowCaptureExclusion.includesAppWindowsInCaptures,
            cleanDesktop: false,
            overlayWindowIDs: overlays
        )
        for panel in panels {
            guard let view = panel.contentView as? RecordingAreaSelectionView, let screen = panel.screen,
                  let displayID = ActiveDisplayResolver.displayID(for: screen),
                  let display = content.displays.first(where: { $0.displayID == displayID }) else { continue }
            let filter = filters.makeFilter(for: display)
            let scale = max(1, CGFloat(filter.pointPixelScale))
            let configuration = SCStreamConfiguration()
            configuration.width = Int((filter.contentRect.width * scale).rounded())
            configuration.height = Int((filter.contentRect.height * scale).rounded())
            configuration.showsCursor = false
            guard let image = try? await SCScreenshotManager.captureImage(contentFilter: filter, configuration: configuration),
                  !Task.isCancelled else { continue }
            view.frozenImage = image

            let origin = CGDisplayBounds(displayID).origin
            let localWindows = windows.map { $0.offsetBy(dx: -origin.x, dy: -origin.y) }
            let size = filter.contentRect.size
            let candidates = await Task.detached(priority: .userInitiated) {
                let boxes = SmartAreaBitmap(image).map {
                    SmartAreaDetector.boxes(in: $0, minSide: Int(SmartAreaCandidates.minimumSide * scale))
                } ?? []
                return SmartAreaCandidates(pixelBoxes: boxes, scale: scale, windows: localWindows, displaySize: size)
            }.value
            guard !Task.isCancelled else { return }
            view.candidates = candidates
        }
    }

    /// Escape cancels. For the screenshot picker the views also hear the
    /// modifiers, Space and the arrows, whichever panel has the keyboard.
    private func installEventMonitor() {
        guard eventMonitor == nil else { return }
        eventMonitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .keyUp, .flagsChanged]) { [weak self] event in
            guard let self else { return event }
            if event.type == .keyDown, event.keyCode == 53 {
                self.finish(rect: nil)
                return nil
            }
            let handled = self.views.map { $0.handle(event) }.contains(true)
            return handled ? nil : event
        }
    }

    private func removeEventMonitor() {
        if let eventMonitor {
            NSEvent.removeMonitor(eventMonitor)
            self.eventMonitor = nil
        }
    }
}

private final class RecordingAreaSelectionPanel: NSPanel {
    override var canBecomeKey: Bool {
        true
    }
}

/// Not private, so the tests can drag in it.
final class RecordingAreaSelectionView: NSView {
    var onSelect: ((CGRect) -> Void)?
    var onCancel: (() -> Void)?

    /// The display as it was when the picker opened: what the loupe magnifies.
    var frozenImage: CGImage? {
        didSet {
            guard !isTornDown else { return }
            needsDisplay = true
        }
    }
    /// The boxes Shift snaps to, once they've been found.
    var candidates: SmartAreaCandidates? {
        didSet {
            guard !isTornDown else { return }
            needsDisplay = true
        }
    }

    private var isTornDown = false
    private let overlayLayers = RecordingAreaOverlayLayers()
    private let handleLayers: [CALayer]
    private let guideLayers: [CALayer]
    private let sizeBadgeView = AreaPickerBadgeView()
    private let outsideWindowHintView = AreaPickerBadgeView()
    private let hintBadgeView = AreaPickerBadgeView()
    private let loupeView = AreaPickerLoupeView()

    private var startPoint: CGPoint?
    private var currentPoint: CGPoint?
    private let pixelScale: CGSize
    private let fallbackBackingScale: CGFloat
    /// The Area screenshot's picker: Shift snaps, Option magnifies, Space moves the area.
    private let isScreenshot: Bool
    /// How far above the display's bottom edge the line about Shift and
    /// Option sits; nil once it has been shown often enough.
    private let hintInset: CGFloat?

    /// Where the pointer is, while it's on this display.
    private var pointer: CGPoint?
    /// Modifiers still down from the shortcut that opened the picker: they
    /// count only once they've been released and pressed again.
    private var heldSinceOpen: NSEvent.ModifierFlags
    /// How many boxes outward from the smallest one under the pointer.
    private var snapDepth = 0
    private var smallestSnap: CGRect?
    private var scrollRemainder: CGFloat = 0
    /// The box under a Shift-press, taken when the button comes up.
    private var pressedSnap: CGRect?
    private var isSpaceDown = false

    /// The button that takes a drawn area, such as Record; nil takes it as the drag ends.
    private let confirmTitle: String?
    /// Window-clamping and horizontal-snap rules for Scrolling Capture; nil for free-form pickers.
    private let windowSelection: ScrollingCaptureWindowSelection?
    /// The target window locked at `mouseDown` when `windowSelection` is active.
    private var activeWindowTarget: ScrollingCaptureWindowSelection.Target?
    /// True after a press outside any target window so the picker prompts the user instead of drawing on desktop.
    private var showsOutsideWindowHint = false
    /// The drawn area while it waits to be taken: it can be moved and resized, or drawn again.
    private var adjusting: CGRect?
    /// What the pointer holds while adjusting: the whole area, or one of its eight handles.
    private var grab: (handle: AreaHandle?, area: CGRect, start: CGPoint)?
    private var confirmBar: NSView?

    override var acceptsFirstResponder: Bool {
        true
    }

    override var wantsUpdateLayer: Bool {
        true
    }

    init(frame frameRect: NSRect, pixelScale: CGSize, backingScale: CGFloat, isScreenshot: Bool, hintInset: CGFloat?,
         confirmTitle: String? = nil, windowSelection: ScrollingCaptureWindowSelection? = nil) {
        self.pixelScale = pixelScale
        self.fallbackBackingScale = backingScale
        self.isScreenshot = isScreenshot
        self.hintInset = hintInset
        self.confirmTitle = confirmTitle
        self.windowSelection = windowSelection
        heldSinceOpen = NSEvent.modifierFlags
        let handleBorderColor = NSColor.black.withAlphaComponent(0.35).cgColor
        handleLayers = AreaHandle.allCases.map { _ in
            let layer = CALayer()
            layer.backgroundColor = NSColor.white.cgColor
            layer.borderColor = handleBorderColor
            layer.borderWidth = 1
            layer.cornerRadius = (AreaHandle.size + 1) / 2
            layer.isHidden = true
            layer.actions = RecordingAreaOverlayLayers.disabledActions
            return layer
        }
        let outlineColor = NSColor.black.withAlphaComponent(0.45).cgColor
        let hairlineColor = NSColor.white.withAlphaComponent(0.85).cgColor
        guideLayers = [outlineColor, outlineColor, hairlineColor, hairlineColor].map { color in
            let layer = CALayer()
            layer.backgroundColor = color
            layer.isHidden = true
            layer.actions = RecordingAreaOverlayLayers.disabledActions
            return layer
        }
        super.init(frame: frameRect)
        wantsLayer = true
        for view in [sizeBadgeView, outsideWindowHintView, hintBadgeView, loupeView] {
            view.isHidden = true
            addSubview(view)
        }
        if let rootLayer = layer {
            attachLayers(to: rootLayer)
            syncVisuals()
        }
    }

    required init?(coder: NSCoder) {
        nil
    }

    // AppKit's own backing layer, not one from `makeBackingLayer`: with a plain `CALayer` there, `needsDisplay`
    // does nothing and `updateLayer` never runs, so a drag drew no selection (AreaPickerDragTests).
    override func updateLayer() {
        syncVisuals()
    }

    override func layout() {
        super.layout()
        syncVisuals()
    }

    func teardown() {
        isTornDown = true
        frozenImage = nil
        candidates = nil
        hideConfirmBar()
        overlayLayers.detach()
        for layer in handleLayers { layer.removeFromSuperlayer() }
        for layer in guideLayers { layer.removeFromSuperlayer() }
        sizeBadgeView.clear()
        outsideWindowHintView.clear()
        hintBadgeView.clear()
        loupeView.clear()
        for view in [sizeBadgeView, outsideWindowHintView, hintBadgeView, loupeView] {
            view.removeFromSuperview()
        }
        layer?.contents = nil
    }

    private func attachLayers(to rootLayer: CALayer) {
        overlayLayers.attach(to: rootLayer)
        for layer in overlayLayers.dimLayers { layer.zPosition = 0 }
        overlayLayers.borderLayer.zPosition = 1
        for layer in handleLayers {
            layer.zPosition = 2
            if layer.superlayer !== rootLayer { rootLayer.addSublayer(layer) }
        }
        sizeBadgeView.layer?.zPosition = 3
        for (index, layer) in guideLayers.enumerated() {
            layer.zPosition = index < 2 ? 4 : 5
            if layer.superlayer !== rootLayer { rootLayer.addSublayer(layer) }
        }
        loupeView.layer?.zPosition = 6
        outsideWindowHintView.layer?.zPosition = 7
        hintBadgeView.layer?.zPosition = 8
    }

    private static let hintText = "Hold Shift to snap to a box  ·  Hold Option to zoom in"

    private var modifiers: NSEvent.ModifierFlags {
        NSEvent.modifierFlags.subtracting(heldSinceOpen)
    }

    private var guideBackingScale: CGFloat {
        window?.backingScaleFactor ?? fallbackBackingScale
    }

    private var showsLoupe: Bool {
        isScreenshot && modifiers.contains(.option) && pointer != nil && frozenImage != nil
    }

    private var currentGuides: AreaPickerGuides? {
        AreaPickerGuides.position(
            pointer: pointer,
            in: bounds,
            backingScale: guideBackingScale
        )
    }

    private var showsHintBadge: Bool {
        guard let hintInset, selectionRect == nil, pressedSnap == nil, snapRect == nil, !showsLoupe else { return false }
        let size = badgeSize(for: Self.hintText)
        let origin = CGPoint(x: bounds.midX - size.width / 2, y: hintInset)
        let reach = CGRect(origin: origin, size: size).insetBy(dx: -48, dy: -48)
        return pointer.map(reach.contains) != true
    }

    // MARK: - Layer & Subview Presentation

    private func syncVisuals() {
        guard !isTornDown, let rootLayer = layer else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }

        rootLayer.backgroundColor = nil
        rootLayer.contents = nil
        attachLayers(to: rootLayer)

        let cornerRadius = RecordingAreaOverlayLayout.selectionBorderCornerRadius(isScreenshot: isScreenshot)
        let activeSnap = pressedSnap ?? snapRect

        if let adjusting {
            let borderColor = resolvedCGColor(NSColor.white.withAlphaComponent(RecordingAreaOverlayLayout.borderAlpha))
            overlayLayers.update(
                bounds: bounds,
                holeRect: adjusting,
                borderFrame: RecordingAreaOverlayLayout.selectionBorderFrame(for: adjusting),
                borderColor: borderColor,
                cornerRadius: cornerRadius
            )
            for (handle, layer) in zip(AreaHandle.allCases, handleLayers) {
                layer.isHidden = false
                layer.frame = handle.rect(in: adjusting).insetBy(dx: -0.5, dy: -0.5)
            }
            updateBadge(sizeBadgeView, label: sizeLabel(for: adjusting)) {
                self.badgeOrigin(for: adjusting, size: $0, clearOf: self.confirmBar?.frame)
            }
        } else if let drag = currentDrag {
            let selectionRect = drag.rect
            let borderColor = resolvedCGColor(NSColor.white.withAlphaComponent(RecordingAreaOverlayLayout.borderAlpha))
            overlayLayers.update(
                bounds: bounds,
                holeRect: selectionRect,
                borderFrame: RecordingAreaOverlayLayout.selectionBorderFrame(for: selectionRect),
                borderColor: borderColor,
                cornerRadius: cornerRadius
            )
            for layer in handleLayers { layer.isHidden = true }
            let label = drag.snappedToBottom ? "\(sizeLabel(for: selectionRect))  ·  to window bottom" : sizeLabel(for: selectionRect)
            if isScreenshot, let currentPoint {
                updateBadge(sizeBadgeView, label: label) { self.badgeOrigin(besidePointer: currentPoint, size: $0) }
            } else {
                updateBadge(sizeBadgeView, label: label) { self.badgeOrigin(for: selectionRect, size: $0) }
            }
        } else if let activeSnap {
            let borderColor = resolvedCGColor(NSColor.controlAccentColor.withAlphaComponent(RecordingAreaOverlayLayout.borderAlpha))
            overlayLayers.update(
                bounds: bounds,
                holeRect: activeSnap,
                borderFrame: RecordingAreaOverlayLayout.selectionBorderFrame(for: activeSnap),
                borderColor: borderColor,
                cornerRadius: cornerRadius
            )
            for layer in handleLayers { layer.isHidden = true }
            updateBadge(sizeBadgeView, label: sizeLabel(for: activeSnap)) {
                self.badgeOrigin(for: activeSnap, size: $0)
            }
        } else {
            overlayLayers.update(bounds: bounds, holeRect: nil, borderFrame: nil)
            for layer in handleLayers { layer.isHidden = true }
            sizeBadgeView.clear()
        }

        applyGuideLayers()

        if showsLoupe, let pointer, let frozenImage {
            let loupe = SmartAreaLoupe(
                pointer: pointer,
                viewSize: bounds.size,
                scale: pixelScale.width,
                imageSize: CGSize(width: frozenImage.width, height: frozenImage.height)
            )
            loupeView.update(image: frozenImage, loupe: loupe)
        } else {
            loupeView.clear()
        }

        if showsOutsideWindowHint, selectionRect == nil {
            updateBadge(outsideWindowHintView, label: "Drag inside an app window to scroll capture  ·  Esc to cancel") { size in
                CGPoint(x: self.bounds.midX - size.width / 2, y: self.bounds.midY - size.height / 2)
            }
        } else {
            outsideWindowHintView.clear()
        }

        // Only while nothing else is drawn, and not under the pointer: it
        // never meets the size label, the loupe or an area being placed.
        if let hintInset, showsHintBadge {
            updateBadge(hintBadgeView, label: Self.hintText) { size in
                CGPoint(x: self.bounds.midX - size.width / 2, y: hintInset)
            }
        } else {
            hintBadgeView.clear()
        }
    }

    private func resolvedCGColor(_ color: NSColor) -> CGColor {
        var cgColor = color.cgColor
        effectiveAppearance.performAsCurrentDrawingAppearance {
            cgColor = color.cgColor
        }
        return cgColor
    }

    private func updateGuideLayers() {
        guard !isTornDown else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        applyGuideLayers()
        CATransaction.commit()
    }

    private func applyGuideLayers() {
        guard let guides = currentGuides else {
            for layer in guideLayers { layer.isHidden = true }
            return
        }
        let frames = RecordingAreaOverlayLayout.guideFrames(for: guides, in: bounds)
        for (layer, frame) in zip(guideLayers, frames) {
            layer.isHidden = false
            layer.frame = frame
        }
    }

    private func sizeLabel(for rect: CGRect) -> String {
        let pixelWidth = Int((rect.width * pixelScale.width).rounded())
        let pixelHeight = Int((rect.height * pixelScale.height).rounded())
        return "\(pixelWidth) × \(pixelHeight)"
    }

    private func badgeSize(for label: String) -> CGSize {
        AreaPickerBadgeView.badgeSize(for: label)
    }

    private func updateBadge(_ badgeView: AreaPickerBadgeView, label: String, at origin: (CGSize) -> CGPoint?) {
        let size = AreaPickerBadgeView.badgeSize(for: label)
        guard let badgeOrigin = origin(size) else {
            badgeView.clear()
            return
        }
        badgeView.update(label: label, frame: CGRect(origin: badgeOrigin, size: size))
    }

    /// The size badge on the other side of the area from the Record bar, which used to cover it (VM check, 2026-11-17).
    private func badgeOrigin(for rect: CGRect, size: CGSize, clearOf bar: CGRect?) -> CGPoint {
        let origin = badgeOrigin(for: rect, size: size)
        guard let bar, bar.intersects(CGRect(origin: origin, size: size)) else { return origin }
        let other = CGPoint(x: origin.x, y: bar.midY < rect.midY ? rect.maxY + 8 : rect.minY - size.height - 8)
        if bounds.contains(CGRect(origin: other, size: size)) { return other }
        // No room outside either: inside the area's top-left corner.
        return CGPoint(x: rect.minX + 8, y: rect.maxY - size.height - 8)
    }

    private func badgeOrigin(for rect: CGRect, size: CGSize) -> CGPoint {
        let preferred = CGPoint(x: rect.minX, y: rect.minY - size.height - 8)
        if bounds.contains(CGRect(origin: preferred, size: size)) {
            return preferred
        }

        let fallbackY = min(rect.maxY + 8, bounds.maxY - size.height - 8)
        return CGPoint(
            x: min(max(rect.minX, bounds.minX + 8), bounds.maxX - size.width - 8),
            y: max(fallbackY, bounds.minY + 8)
        )
    }

    /// Below and right of the pointer, as the system crosshair shows it; on
    /// the other side where the display ends.
    private func badgeOrigin(besidePointer point: CGPoint, size: CGSize) -> CGPoint {
        let gap: CGFloat = 14
        let x = point.x + gap + size.width <= bounds.maxX ? point.x + gap : point.x - gap - size.width
        let y = point.y - gap - size.height >= bounds.minY ? point.y - gap - size.height : point.y + gap
        return CGPoint(x: x, y: y)
    }

    // MARK: - Cursor

    override func resetCursorRects() {
        addCursorRect(bounds, cursor: .annotationPlus)
    }

    override func cursorUpdate(with event: NSEvent) {
        NSCursor.annotationPlus.set()
    }

    override func mouseEntered(with event: NSEvent) {
        NSCursor.annotationPlus.set()
        movePointer(to: convert(event.locationInWindow, from: nil))
    }

    // MARK: - Pointer

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        // The panels on other displays aren't key, and still follow the pointer.
        addTrackingArea(NSTrackingArea(
            rect: .zero,
            options: [.mouseMoved, .mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self
        ))
    }

    override func mouseMoved(with event: NSEvent) {
        movePointer(to: convert(event.locationInWindow, from: nil))
    }

    override func mouseExited(with event: NSEvent) {
        clearPointer()
    }

    override func mouseDown(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        if let adjusting {
            // A handle resizes, inside moves, and anywhere else draws a new area.
            if let handle = AreaHandle.allCases.first(where: { $0.rect(in: adjusting).insetBy(dx: -6, dy: -6).contains(point) }) {
                grab = (handle, adjusting, point)
                movePointer(to: point)
                return
            }
            if adjusting.contains(point) {
                grab = (nil, adjusting, point)
                movePointer(to: point)
                return
            }
            self.adjusting = nil
            hideConfirmBar()
        }
        movePointer(to: point)
        if let snapRect {
            pressedSnap = snapRect
        } else if let windowSelection {
            if let target = windowSelection.target(at: point) {
                activeWindowTarget = target
                showsOutsideWindowHint = false
                startPoint = point
                currentPoint = point
            } else {
                activeWindowTarget = nil
                showsOutsideWindowHint = true
                startPoint = nil
                currentPoint = nil
            }
        } else {
            startPoint = point
            currentPoint = point
        }
        needsDisplay = true
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool {
        true
    }

    override func mouseDragged(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        pointer = point
        if let grab {
            adjusting = AreaHandle.adjust(grab.area, handle: grab.handle, by: CGSize(width: point.x - grab.start.x,
                                                                                    height: point.y - grab.start.y),
                                          within: bounds, minimum: 16)
            placeConfirmBar()
            needsDisplay = true
            return
        }
        // Space held: the whole area follows the pointer, as with the system crosshair.
        if isScreenshot, isSpaceDown, let start = startPoint, let last = currentPoint {
            startPoint = CGPoint(x: start.x + point.x - last.x, y: start.y + point.y - last.y)
        }
        currentPoint = point
        needsDisplay = true
    }

    override func mouseUp(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        if grab != nil {
            grab = nil
            movePointer(to: point)
            return
        }
        if let pressedSnap {
            onSelect?(pressedSnap)
            return
        }
        if windowSelection != nil, activeWindowTarget == nil {
            // Stay open after a click/drag on bare desktop so the user can drag inside a window (or press Esc).
            return
        }
        currentPoint = point
        let minimum: CGFloat = isScreenshot ? 4 : 16
        let validRect: CGRect?
        if let activeWindowTarget, let drag = currentDrag {
            validRect = ScrollingCaptureWindowSelection.isValidSelection(drag, in: activeWindowTarget) ? drag.rect : nil
        } else if let rect = selectionRect, rect.width >= minimum, rect.height >= minimum {
            validRect = rect
        } else {
            validRect = nil
        }
        guard let rect = validRect else {
            // A stray click leaves the screenshot picker open; Escape closes it.
            guard isScreenshot else {
                onCancel?()
                return
            }
            pointer = currentPoint
            startPoint = nil
            currentPoint = nil
            needsDisplay = true
            return
        }

        guard confirmTitle != nil else {
            onSelect?(isScreenshot ? rect.intersection(bounds) : rect)
            return
        }
        pointer = currentPoint
        startPoint = nil
        currentPoint = nil
        adjusting = rect.intersection(bounds)
        showConfirmBar()
        needsDisplay = true
    }

    // MARK: - Confirming

    private func confirm() {
        guard let adjusting else { return }
        hideConfirmBar()
        onSelect?(adjusting)
    }

    @objc private func confirmPressed() { confirm() }
    @objc private func cancelPressed() { onCancel?() }

    /// Cancel and the confirm button, on glass under the area, as Scrolling Capture's bar sits.
    private func showConfirmBar() {
        guard confirmBar == nil, let confirmTitle else { return placeConfirmBar() }
        let cancel = NSButton(title: "Cancel", target: self, action: #selector(cancelPressed))
        cancel.bezelStyle = .push
        let take = NSButton(title: confirmTitle, target: self, action: #selector(confirmPressed))
        take.bezelStyle = .push
        take.keyEquivalent = "\r"
        if confirmTitle == "Record" {
            take.image = NSImage(systemSymbolName: "record.circle", accessibilityDescription: nil)
            take.imagePosition = .imageLeading
        }
        let hint = NSTextField(labelWithString: "Drag the area or its handles to adjust  ·  Esc to cancel")
        hint.font = .systemFont(ofSize: 11)
        hint.textColor = .secondaryLabelColor
        let stack = NSStackView(views: [hint, cancel, take])
        stack.spacing = 8
        stack.edgeInsets = NSEdgeInsets(top: 8, left: 14, bottom: 8, right: 8)
        let bar = NSVisualEffectView()
        bar.material = .hudWindow
        bar.blendingMode = .withinWindow
        bar.state = .active
        bar.wantsLayer = true
        bar.layer?.cornerRadius = 12
        bar.layer?.masksToBounds = true
        bar.addSubview(stack)
        stack.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: bar.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: bar.trailingAnchor),
            stack.topAnchor.constraint(equalTo: bar.topAnchor),
            stack.bottomAnchor.constraint(equalTo: bar.bottomAnchor),
        ])
        addSubview(bar)
        bar.layer?.zPosition = 10
        confirmBar = bar
        placeConfirmBar()
    }

    /// Under the area, else above it, else inside its bottom edge, and always on the display.
    private func placeConfirmBar() {
        guard let bar = confirmBar, let area = adjusting else { return }
        let size = bar.fittingSize
        let gap: CGFloat = 12
        var y = area.minY - gap - size.height
        if y < bounds.minY + 8 { y = area.maxY + gap }
        if y + size.height > bounds.maxY - 8 { y = area.minY + gap }
        let x = min(max(area.midX - size.width / 2, bounds.minX + 8), bounds.maxX - size.width - 8)
        bar.frame = CGRect(x: x, y: y, width: size.width, height: size.height)
    }

    private func hideConfirmBar() {
        confirmBar?.removeFromSuperview()
        confirmBar = nil
    }

    override func scrollWheel(with event: NSEvent) {
        guard snapRect != nil else { return }
        // Shift turns a mouse wheel's scroll sideways.
        let delta = abs(event.scrollingDeltaY) >= abs(event.scrollingDeltaX) ? event.scrollingDeltaY : event.scrollingDeltaX
        guard delta != 0 else { return }
        if event.hasPreciseScrollingDeltas {
            scrollRemainder += delta
            let steps = Int(scrollRemainder / 24)
            scrollRemainder -= CGFloat(steps) * 24
            stepSnap(by: steps)
        } else {
            stepSnap(by: delta > 0 ? 1 : -1)
        }
    }

    func syncPointer(screenLocation: CGPoint) {
        guard let window else { return }
        let local = convert(window.convertPoint(fromScreen: screenLocation), from: nil)
        movePointer(to: local)
    }

    func clearPointer() {
        guard pointer != nil else { return }
        let previousGuides = currentGuides
        let previousSnap = pressedSnap ?? snapRect
        let previousLoupe = showsLoupe
        let previousHint = showsHintBadge
        pointer = nil
        invalidatePointerChange(
            previousGuides: previousGuides,
            previousSnap: previousSnap,
            previousLoupe: previousLoupe,
            previousHint: previousHint
        )
    }

    private func movePointer(to point: CGPoint) {
        let previousGuides = currentGuides
        let previousSnap = pressedSnap ?? snapRect
        let previousLoupe = showsLoupe
        let previousHint = showsHintBadge
        pointer = point
        // Also here: a release the key monitor never saw still ends the hold.
        heldSinceOpen.formIntersection(NSEvent.modifierFlags)
        // Escape, Space and the arrows come to the display the pointer is on,
        // also after a permission prompt or another display's panel took the keyboard.
        if isScreenshot, let window, !window.isKeyWindow { window.makeKey() }
        let smallest = snapStack.first
        if smallest != smallestSnap {
            smallestSnap = smallest
            snapDepth = 0
            scrollRemainder = 0
        }
        invalidatePointerChange(
            previousGuides: previousGuides,
            previousSnap: previousSnap,
            previousLoupe: previousLoupe,
            previousHint: previousHint
        )
    }

    /// Updates only the four guide `CALayer` frames on plain pointer movement; refreshes the full overlay
    /// whenever a snap box, loupe, or hint badge changes.
    private func invalidatePointerChange(
        previousGuides: AreaPickerGuides?,
        previousSnap: CGRect?,
        previousLoupe: Bool,
        previousHint: Bool
    ) {
        let currentSnap = pressedSnap ?? snapRect
        if previousSnap != currentSnap || previousLoupe || showsLoupe || previousHint != showsHintBadge {
            needsDisplay = true
            return
        }
        if previousGuides != currentGuides {
            updateGuideLayers()
        }
    }

    // MARK: - Keys

    /// Modifiers, Space and the arrows, from the presenter's monitor. True
    /// when the event was this picker's to use.
    func handle(_ event: NSEvent) -> Bool {
        if adjusting != nil, event.type == .keyDown, event.keyCode == 36 || event.keyCode == 76 {
            confirm()
            return true
        }
        guard isScreenshot else { return false }
        switch event.type {
        case .flagsChanged:
            heldSinceOpen.formIntersection(event.modifierFlags)
            if let pointer { movePointer(to: pointer) }
            needsDisplay = true
            return false
        case .keyDown, .keyUp:
            switch event.keyCode {
            case 49:
                isSpaceDown = event.type == .keyDown
                return true
            case 126, 124:
                guard event.type == .keyDown, snapRect != nil else { return false }
                stepSnap(by: 1)
                return true
            case 125, 123:
                guard event.type == .keyDown, snapRect != nil else { return false }
                stepSnap(by: -1)
                return true
            default:
                return false
            }
        default:
            return false
        }
    }

    // MARK: - Snapping

    /// The boxes under the pointer in the display's top-left points, smallest first.
    private var snapStack: [CGRect] {
        guard isScreenshot, startPoint == nil, modifiers.contains(.shift), let pointer, let candidates else { return [] }
        return candidates.stack(at: CGPoint(x: pointer.x, y: bounds.height - pointer.y))
    }

    /// The box Shift highlights, in the view's coordinates.
    private var snapRect: CGRect? {
        let stack = snapStack
        guard !stack.isEmpty else { return nil }
        let box = stack[min(snapDepth, stack.count - 1)]
        return CGRect(x: box.minX, y: bounds.height - box.maxY, width: box.width, height: box.height)
    }

    private func stepSnap(by steps: Int) {
        snapDepth = max(0, min(snapDepth + steps, snapStack.count - 1))
        needsDisplay = true
    }

    private var currentDrag: ScrollingCaptureWindowSelection.DragResult? {
        guard let startPoint, let currentPoint else { return nil }
        if let activeWindowTarget {
            return ScrollingCaptureWindowSelection.dragRect(from: startPoint, to: currentPoint, in: activeWindowTarget)
        }
        return ScrollingCaptureWindowSelection.DragResult(
            rect: CGRect(
                x: min(startPoint.x, currentPoint.x),
                y: min(startPoint.y, currentPoint.y),
                width: abs(startPoint.x - currentPoint.x),
                height: abs(startPoint.y - currentPoint.y)
            ),
            snappedToBottom: false
        )
    }

    private var selectionRect: CGRect? {
        currentDrag?.rect
    }
}

/// Small click-through pill badge drawn at its exact content rect so the full-screen picker allocates no display-sized bitmap.
/// The screen Color Picker's hint uses it too.
final class AreaPickerBadgeView: NSView {
    private static let padding = CGSize(width: 10, height: 6)
    private var label = ""

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
    }

    required init?(coder: NSCoder) {
        nil
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        nil
    }

    static func attributedLabel(_ label: String) -> NSAttributedString {
        NSAttributedString(string: label, attributes: [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .semibold),
            .foregroundColor: NSColor.white,
        ])
    }

    static func badgeSize(for label: String) -> CGSize {
        let textSize = attributedLabel(label).size()
        return CGSize(width: textSize.width + padding.width * 2, height: textSize.height + padding.height * 2)
    }

    func update(label: String, frame: CGRect) {
        let labelChanged = self.label != label
        self.label = label
        if self.frame != frame {
            self.frame = frame
        }
        if isHidden {
            isHidden = false
            needsDisplay = true
        } else if labelChanged {
            needsDisplay = true
        }
    }

    func clear() {
        label = ""
        isHidden = true
        layer?.contents = nil
    }

    override func draw(_ dirtyRect: NSRect) {
        guard !label.isEmpty else { return }
        NSColor.black.withAlphaComponent(0.72).setFill()
        NSBezierPath(roundedRect: bounds, xRadius: 7, yRadius: 7).fill()
        Self.attributedLabel(label).draw(at: CGPoint(x: Self.padding.width, y: Self.padding.height))
    }
}

/// Small click-through Option loupe view sized strictly to the loupe frame (+1 pt stroke margin).
private final class AreaPickerLoupeView: NSView {
    private static let strokeMargin: CGFloat = 1
    private var image: CGImage?
    private var loupe: SmartAreaLoupe?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
    }

    required init?(coder: NSCoder) {
        nil
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        nil
    }

    func update(image: CGImage, loupe: SmartAreaLoupe) {
        self.image = image
        self.loupe = loupe
        let targetFrame = loupe.frame.insetBy(dx: -Self.strokeMargin, dy: -Self.strokeMargin)
        if frame != targetFrame {
            frame = targetFrame
        }
        isHidden = false
        needsDisplay = true
    }

    func clear() {
        image = nil
        loupe = nil
        isHidden = true
        layer?.contents = nil
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let context = NSGraphicsContext.current?.cgContext, let image, let loupe else { return }
        let originOffset = CGPoint(x: Self.strokeMargin - loupe.frame.minX, y: Self.strokeMargin - loupe.frame.minY)
        context.saveGState()
        context.translateBy(x: originOffset.x, y: originOffset.y)

        let frame = loupe.frame
        context.saveGState()
        context.addPath(CGPath(roundedRect: frame, cornerWidth: 10, cornerHeight: 10, transform: nil))
        context.clip()
        context.setFillColor(NSColor.black.cgColor)
        context.fill(frame)
        if let pixels = image.cropping(to: loupe.source) {
            context.interpolationQuality = .none
            context.draw(pixels, in: loupe.destination)
        }
        /// A line across the loupe at `x` and one at `y`.
        func cross(x: CGFloat, y: CGFloat, color: NSColor, width: CGFloat) {
            context.setStrokeColor(color.cgColor)
            context.setLineWidth(width)
            context.strokeLineSegments(between: [
                CGPoint(x: x, y: frame.minY), CGPoint(x: x, y: frame.maxY),
                CGPoint(x: frame.minX, y: y), CGPoint(x: frame.maxX, y: y),
            ])
        }
        for step in 1..<SmartAreaLoupe.pixels {
            let offset = CGFloat(step) * SmartAreaLoupe.cell
            cross(x: frame.minX + offset, y: frame.minY + offset, color: .black.withAlphaComponent(0.18), width: 0.5)
        }
        // White over black, so the crosshair shows on any pixels.
        cross(x: loupe.crosshair.x, y: loupe.crosshair.y, color: .black.withAlphaComponent(0.55), width: 2)
        cross(x: loupe.crosshair.x, y: loupe.crosshair.y, color: .white, width: 1)
        context.restoreGState()

        NSColor.white.withAlphaComponent(0.9).setStroke()
        let border = NSBezierPath(roundedRect: frame, xRadius: 10, yRadius: 10)
        border.lineWidth = 1.5
        border.stroke()
        context.restoreGState()
    }
}


import AppKit
import Carbon.HIToolbox
import QuartzCore
import ScreenCaptureKit

/// The screen Color Picker (⇧⌘7): every display is frozen as it is when the shortcut comes, then shown as is, with no
/// dimming, so what the user sees is what they pick. Clicks add colours to the floating palette (`ColorPalettePanel`)
/// and leave a pin on the spot; ⌫ or ⌘Z takes the last one back, the arrows move the pointer by one physical pixel
/// (Shift: ten) and Space picks there. Esc, ↩ or the shortcut again end it and the palette copies what was picked.
/// Sukusho is never activated: the overlay is a nonactivating panel, so the app in front keeps its look.
@MainActor
final class ScreenColorPickerPresenter {
    static let shared = ScreenColorPickerPresenter()

    static let hintText = "Click to pick colors  ·  ⌫ removes last  ·  Esc when done"

    /// From the shortcut until picking ends, the freeze included.
    private(set) var isActive = false
    private var panels: [NSPanel] = []
    private var startTask: Task<Void, Never>?
    private var eventMonitor: Any?
    private var runningAppsObservation: NSKeyValueObservation?
    private var observers: [(center: NotificationCenter, token: NSObjectProtocol)] = []
    private var session = AreaPickerSession()
    private var cursorPushed = false
    /// This session's pins, in the order picked, so ⌫ takes the last one away with its colour.
    private var pins: [(hex: String, view: NSView)] = []

    private init() {}

    func start() {
        guard !isActive else { return }
        RecordingAreaSelectionPresenter.shared.cancel()
        if ClipboardPopupPresenter.shared.isVisible { ClipboardPopupPresenter.shared.close() }
        isActive = true
        let generation = session.open()
        ColorPalettePanel.shared.beginPicking()
        watchSystemScreenshot(generation: generation)
        observeEndings()
        startTask = Task { [weak self] in
            guard let frames = await self?.freezeDisplays(), let self, self.session.generation == generation else { return }
            guard !frames.isEmpty else { return self.finish() }
            self.show(frames)
        }
    }

    /// Ends picking however it ends, keeping every pick: the palette copies them.
    func finish() {
        guard isActive else { return }
        isActive = false
        session.close()
        startTask?.cancel()
        startTask = nil
        if let eventMonitor { NSEvent.removeMonitor(eventMonitor) }
        eventMonitor = nil
        runningAppsObservation?.invalidate()
        runningAppsObservation = nil
        for (center, token) in observers { center.removeObserver(token) }
        observers.removeAll()
        pins.removeAll()
        if !panels.isEmpty {
            for panel in panels { panel.alphaValue = 0 }
            CATransaction.flush()
            for panel in panels {
                (panel.contentView as? ScreenColorPickerView)?.teardown()
                panel.orderOut(nil)
                panel.contentView = nil
                panel.close()
            }
            panels.removeAll()
        }
        if cursorPushed {
            NSCursor.pop()
            cursorPushed = false
        }
        ColorPalettePanel.shared.finishPicking()
    }

    // MARK: - Freeze

    /// Every display as it is now, at its own pixels, without the pointer and the palette, but with Sukusho's own
    /// windows whatever Settings says: a screenshot open in the editor is something to pick from, and this frame is
    /// never saved. Each frame keeps its display's profile; `PixelBuffer` converts what it reads to sRGB.
    private func freezeDisplays() async -> [(screen: NSScreen, buffer: PixelBuffer)] {
        guard let content = try? await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true) else {
            return []
        }
        var overlays = Set(panels.map { CGWindowID($0.windowNumber) })
        if let pane = ColorPalettePanel.shared.windowID { overlays.insert(pane) }
        let filters = RecordingDesktopFilter(content: content, includesAppWindows: true, cleanDesktop: false,
                                             overlayWindowIDs: overlays)
        var frames: [(screen: NSScreen, buffer: PixelBuffer)] = []
        for screen in NSScreen.screens {
            guard !Task.isCancelled else { return [] }
            guard let displayID = ActiveDisplayResolver.displayID(for: screen),
                  let display = content.displays.first(where: { $0.displayID == displayID }) else { continue }
            let filter = filters.makeFilter(for: display)
            let scale = max(1, CGFloat(filter.pointPixelScale))
            let configuration = SCStreamConfiguration()
            configuration.width = Int((filter.contentRect.width * scale).rounded())
            configuration.height = Int((filter.contentRect.height * scale).rounded())
            configuration.showsCursor = false
            guard var image = try? await SCScreenshotManager.captureImage(contentFilter: filter, configuration: configuration)
            else { continue }
            // Untagged, a wide-gamut display's values would be read as sRGB and every hex would shift.
            if image.colorSpace == nil, let space = screen.colorSpace?.cgColorSpace, let tagged = image.copy(colorSpace: space) {
                image = tagged
            }
            let frame = image
            guard let buffer = await Task.detached(priority: .userInitiated, operation: { PixelBuffer(image: frame) }).value
            else { continue }
            frames.append((screen, buffer))
        }
        return Task.isCancelled ? [] : frames
    }

    // MARK: - Overlay

    private func show(_ frames: [(screen: NSScreen, buffer: PixelBuffer)]) {
        let showsHint = ScreendropPreferences.takeColorPickerHint()
        for (screen, buffer) in frames {
            let panel = ScreenColorPickerPanel(contentRect: screen.frame, styleMask: [.borderless, .nonactivatingPanel],
                                               backing: .buffered, defer: false)
            panel.backgroundColor = .clear
            panel.isOpaque = false
            panel.hasShadow = false
            // Ordered and given its cursor before it shows.
            panel.alphaValue = 0
            panel.animationBehavior = .none
            panel.level = .screenSaver
            panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
            panel.isReleasedWhenClosed = false
            panel.acceptsMouseMovedEvents = true
            panel.ignoresMouseEvents = false
            // Above the palette, which sits above the Dock.
            let hintInset = showsHint
                ? screen.visibleFrame.minY - screen.frame.minY + 24 + ColorPalettePanel.height + 16 : nil
            let view = ScreenColorPickerView(frame: CGRect(origin: .zero, size: screen.frame.size), buffer: buffer,
                                             backingScale: screen.backingScaleFactor, hintInset: hintInset)
            view.onPick = { [weak self, weak view] point in
                guard let self, let view else { return }
                self.pick(in: view, at: point)
            }
            view.onPointerMove = { [weak self, weak view] in
                guard let self, let view else { return }
                self.updatePaletteOverlap(for: view)
            }
            panel.contentView = view
            if panels.isEmpty {
                installEventMonitor()
                // One cursor stack entry for the session, across displays.
                NSCursor.colorPickerRing.push()
                cursorPushed = true
                panel.makeKeyAndOrderFront(nil)
            }
            panels.append(panel)
            panel.orderFrontRegardless()
            panel.makeFirstResponder(view)
            panel.resetCursorRects()
            panel.displayIfNeeded()
        }
        revealPanels()
    }

    /// Shows the panels once WindowServer displays the ring cursor, as the area picker does.
    private func revealPanels() {
        let generation = session.generation
        Task { @MainActor in
            let cursor = NSCursor.colorPickerRing
            let deadline = ContinuousClock.now + .milliseconds(500)
            var matchedLastFrame = false
            CATransaction.flush()
            // An inactive panel can be key before WindowServer displays its cursor.
            while session.generation == generation, panels.contains(where: { $0.frame.contains(NSEvent.mouseLocation) }) {
                cursor.set()
                guard let displayed = NSCursor.currentSystem else { break }
                let matches = displayed.hotSpot == cursor.hotSpot && displayed.image.size == cursor.image.size
                if matches && matchedLastFrame { break }
                guard ContinuousClock.now < deadline else { break }
                matchedLastFrame = matches
                try? await Task.sleep(for: .milliseconds(16))
            }
            guard session.generation == generation else { return }
            let mouse = NSEvent.mouseLocation
            let owner = AreaPickerGuides.owningDisplayIndex(for: mouse, in: panels.map(\.frame))
            for (index, panel) in panels.enumerated() {
                guard let view = panel.contentView as? ScreenColorPickerView else { continue }
                if index == owner { view.syncPointer(screenLocation: mouse) } else { view.clearPointer() }
            }
            for panel in panels {
                panel.displayIfNeeded()
                panel.alphaValue = 1
            }
        }
    }

    // MARK: - Picks

    private func pick(in view: ScreenColorPickerView, at point: CGPoint) {
        guard let color = view.color(at: point) else { return }
        let palette = ColorPalettePanel.shared
        if case .added = palette.recordPick(color.hex) {
            pins.append((color.hex, view.addPin(at: point, color: color)))
        }
        // Fade the newly shown or resized pane immediately if the pick landed underneath it.
        updatePaletteOverlap(for: view)
        let count = palette.session.colors.count
        NSAccessibility.post(element: NSApp as Any, notification: .announcementRequested, userInfo: [
            .announcement: "Picked \(color.hex), \(count) \(count == 1 ? "color" : "colors")",
            .priority: NSAccessibilityPriorityLevel.high.rawValue,
        ])
    }

    private func updatePaletteOverlap(for view: ScreenColorPickerView) {
        guard let window = view.window else { return }
        let screenPoint: CGPoint
        if let local = view.pointer {
            screenPoint = window.convertToScreen(CGRect(origin: view.convert(local, to: nil), size: .zero)).origin
        } else {
            screenPoint = NSEvent.mouseLocation
        }
        let loupe = view.loupeFrame.map { window.convertToScreen(view.convert($0, to: nil)) }
        ColorPalettePanel.shared.updatePointerOverlap(screenPoint: screenPoint, loupeScreenRect: loupe)
    }

    private func removeLastPick() {
        guard let removed = ColorPalettePanel.shared.removeLast() else { return NSSound.beep() }
        // A colour from before this session has no pin here.
        if let last = pins.last, last.hex == removed {
            last.view.removeFromSuperview()
            pins.removeLast()
        }
    }

    /// The display under the pointer, its view and the pointer in that view.
    private var pointerOwner: (view: ScreenColorPickerView, point: CGPoint, displayID: CGDirectDisplayID)? {
        let mouse = NSEvent.mouseLocation
        guard let index = AreaPickerGuides.owningDisplayIndex(for: mouse, in: panels.map(\.frame)),
              let view = panels[index].contentView as? ScreenColorPickerView, let screen = panels[index].screen,
              let displayID = ActiveDisplayResolver.displayID(for: screen) else { return nil }
        // Keep the view's own sub-point pixel centre after arrow-key nudging so consecutive 1-pixel Retina steps and
        // Space-to-pick stay on the exact pixel centred in the loupe regardless of OS cursor rounding.
        let point = view.pointer ?? view.convert(panels[index].convertPoint(fromScreen: mouse), from: nil)
        return (view, point, displayID)
    }

    /// Moves the real pointer by whole physical pixels on its display, and the loupe with it: on Retina a pixel is
    /// half a point, which a mouse can't land on reliably.
    private func nudge(dx: Int, dy: Int) {
        guard let owner = pointerOwner, let target = owner.view.point(movedFrom: owner.point, dx: dx, dy: dy) else { return }
        let origin = CGDisplayBounds(owner.displayID).origin
        CGWarpMouseCursorPosition(CGPoint(x: origin.x + target.x, y: origin.y + target.y))
        // Re-associate immediately so subsequent physical mouse moves aren't suppressed for ~0.25 s.
        CGAssociateMouseAndMouseCursorPosition(boolean_t(1))
        owner.view.movePointer(to: target, nudged: true)
    }

    // MARK: - Keys and endings

    private func installEventMonitor() {
        guard eventMonitor == nil else { return }
        eventMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self else { return event }
            return self.handle(event) ? nil : event
        }
    }

    private func handle(_ event: NSEvent) -> Bool {
        let flags = event.modifierFlags.intersection([.command, .shift, .option, .control])
        let step = flags.contains(.shift) ? 10 : 1
        if flags == .command, event.charactersIgnoringModifiers?.lowercased() == "z" {
            removeLastPick()
            return true
        }
        switch Int(event.keyCode) {
        case kVK_Escape, kVK_Return, kVK_ANSI_KeypadEnter: finish()
        case kVK_Delete: removeLastPick()
        case kVK_Space:
            if !event.isARepeat, let owner = pointerOwner { pick(in: owner.view, at: owner.point) }
        case kVK_LeftArrow: nudge(dx: -step, dy: 0)
        case kVK_RightArrow: nudge(dx: step, dy: 0)
        case kVK_UpArrow: nudge(dx: 0, dy: -step)
        case kVK_DownArrow: nudge(dx: 0, dy: step)
        default: return false
        }
        return true
    }

    /// macOS's Screenshot UI, as for the area picker (`RecordingAreaSelectionPresenter.watchSystemScreenshot`).
    private func watchSystemScreenshot(generation: Int) {
        runningAppsObservation = NSWorkspace.shared.observe(\.runningApplications, options: [.new]) { [weak self] _, change in
            let bundleIDs = (change.newValue ?? []).map(\.bundleIdentifier)
            Task { @MainActor [weak self] in
                guard let self, self.session.cancels(generation, running: bundleIDs) else { return }
                self.finish()
            }
        }
    }

    /// Another Space or a change of displays leaves the frozen frames behind.
    private func observeEndings() {
        let end: @Sendable (Notification) -> Void = { [weak self] _ in
            MainActor.assumeIsolated { self?.finish() }
        }
        let workspace = NSWorkspace.shared.notificationCenter
        observers = [
            (workspace, workspace.addObserver(forName: NSWorkspace.activeSpaceDidChangeNotification, object: nil,
                                              queue: .main, using: end)),
            (.default, NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification,
                                                              object: nil, queue: .main, using: end)),
            // Synchronous (`queue: nil`) so our panels close and cursor pops before the area picker pushes its own.
            (.default, NotificationCenter.default.addObserver(forName: RecordingAreaSelectionPresenter.willBeginSelectionNotification,
                                                              object: nil, queue: nil, using: end)),
        ]
    }
}

private final class ScreenColorPickerPanel: NSPanel {
    override var canBecomeKey: Bool { true }
}

/// One display's frozen frame as is, the loupe over it and the pins of the picks made on it.
private final class ScreenColorPickerView: NSView {
    var onPick: ((CGPoint) -> Void)?
    var onPointerMove: (() -> Void)?

    private let buffer: PixelBuffer
    /// The frozen frame the layer shows; nil once picking ended, so the surface can go.
    private var backdrop: IOSurfaceRef?
    private let loupeView = ScreenColorLoupeView()
    private let hintView = AreaPickerBadgeView()
    /// Points from the display's bottom edge to the hint; nil once it has been shown often enough.
    private let hintInset: CGFloat?
    private(set) var pointer: CGPoint?
    /// True after an arrow-key nudge until the real pointer moves, so a click picks the nudged pixel shown in the loupe.
    private var isNudged = false

    init(frame: CGRect, buffer: PixelBuffer, backingScale: CGFloat, hintInset: CGFloat?) {
        self.buffer = buffer
        backdrop = buffer.surface.surface
        self.hintInset = hintInset
        super.init(frame: frame)
        wantsLayer = true
        layerContentsRedrawPolicy = .never
        // One image pixel per device pixel, as it was on screen, with no shade over it. Never redrawn: the loupe is a
        // small view of its own.
        layer?.contentsGravity = .resize
        layer?.contentsScale = backingScale
        layer?.magnificationFilter = .nearest
        updateLayer()
        loupeView.isHidden = true
        hintView.isHidden = true
        addSubview(loupeView)
        addSubview(hintView)
        updateHint()
    }

    required init?(coder: NSCoder) { nil }

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }
    override var wantsUpdateLayer: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func updateLayer() {
        layer?.contents = backdrop
    }

    func teardown() {
        loupeView.clear()
        backdrop = nil
        layer?.contents = nil
    }

    /// The loupe's frame here while it shows.
    var loupeFrame: CGRect? { loupeView.isHidden ? nil : loupeView.frame }

    func color(at point: CGPoint) -> PixelColor? {
        buffer.pixel(at: point, imageFrame: bounds).flatMap { buffer.color(x: $0.x, y: $0.y) }
    }

    /// The centre of the pixel `dx`, `dy` physical pixels from the one under `point`, kept on this display.
    func point(movedFrom point: CGPoint, dx: Int, dy: Int) -> CGPoint? {
        PixelLoupeLayout.nudgedPoint(from: point, dx: dx, dy: dy, pixelSize: (buffer.width, buffer.height), in: bounds.size)
    }

    /// A pin whose tip is on the picked spot, filled with its colour, under the loupe.
    func addPin(at point: CGPoint, color: PixelColor) -> NSView {
        let pin = ColorPinView(color: color)
        pin.setFrameOrigin(CGPoint(x: point.x - ColorPinView.tip.x, y: point.y - ColorPinView.tip.y))
        addSubview(pin, positioned: .below, relativeTo: loupeView)
        return pin
    }

    // MARK: Cursor and pointer

    override func resetCursorRects() {
        addCursorRect(bounds, cursor: .colorPickerRing)
    }

    override func cursorUpdate(with event: NSEvent) {
        NSCursor.colorPickerRing.set()
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        // The panels on other displays aren't key, and still follow the pointer.
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseMoved, .mouseEnteredAndExited, .activeAlways, .inVisibleRect],
                                       owner: self))
    }

    override func mouseEntered(with event: NSEvent) {
        NSCursor.colorPickerRing.set()
        movePointer(to: convert(event.locationInWindow, from: nil))
    }

    override func mouseMoved(with event: NSEvent) {
        movePointer(to: convert(event.locationInWindow, from: nil))
    }

    override func mouseExited(with event: NSEvent) {
        clearPointer()
    }

    override func mouseDown(with event: NSEvent) {
        let eventPoint = convert(event.locationInWindow, from: nil)
        if isNudged, let point = pointer {
            // Keep `isNudged` until the real pointer moves so a double-click or repeat click stays on the nudged pixel.
            onPick?(point)
        } else {
            movePointer(to: eventPoint, nudged: false)
            onPick?(eventPoint)
        }
    }

    func syncPointer(screenLocation: CGPoint) {
        guard let window else { return }
        movePointer(to: convert(window.convertPoint(fromScreen: screenLocation), from: nil))
    }

    func clearPointer() {
        pointer = nil
        isNudged = false
        loupeView.clear()
        updateHint()
    }

    func movePointer(to point: CGPoint, nudged: Bool = false) {
        pointer = point
        isNudged = nudged
        // Esc, Space and the arrows go to the display the pointer is on.
        if let window, !window.isKeyWindow { window.makeKey() }
        if let pixel = buffer.pixel(at: point, imageFrame: bounds), let color = buffer.color(x: pixel.x, y: pixel.y) {
            loupeView.update(image: buffer.image, pixel: pixel, color: color,
                             placement: PixelLoupeLayout.placement(pointer: point, in: bounds))
        } else {
            loupeView.clear()
        }
        updateHint()
        onPointerMove?()
    }

    /// Bottom centre, above the palette; hidden while the pointer is near it.
    private func updateHint() {
        guard let hintInset else { return }
        let size = AreaPickerBadgeView.badgeSize(for: ScreenColorPickerPresenter.hintText)
        let frame = CGRect(x: bounds.midX - size.width / 2, y: bounds.height - hintInset - size.height,
                           width: size.width, height: size.height)
        if let pointer, frame.insetBy(dx: -48, dy: -48).contains(pointer) {
            hintView.clear()
        } else if hintView.isHidden {
            hintView.update(label: ScreenColorPickerPresenter.hintText, frame: frame)
        }
    }
}

/// The circular loupe and its hex pill, sized to them alone: only this redraws as the pointer moves.
private final class ScreenColorLoupeView: NSView {
    /// Room for the loupe's shadow.
    private static let margin: CGFloat = 12
    private static let font = NSFont.monospacedSystemFont(ofSize: 12, weight: .semibold)
    private var image: CGImage?
    private var pixel = PixelPoint(x: 0, y: 0)
    private var color = PixelColor(red: 0, green: 0, blue: 0)
    /// In the superview's coordinates.
    private var placement: PixelLoupeLayout.Placement?

    override init(frame: CGRect) {
        super.init(frame: frame)
        wantsLayer = true
    }

    required init?(coder: NSCoder) { nil }

    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    func update(image: CGImage, pixel: PixelPoint, color: PixelColor, placement: PixelLoupeLayout.Placement) {
        self.image = image
        self.pixel = pixel
        self.color = color
        self.placement = placement
        let target = placement.loupe.union(pillRect(in: placement)).insetBy(dx: -Self.margin, dy: -Self.margin)
        if frame != target { frame = target }
        isHidden = false
        needsDisplay = true
    }

    func clear() {
        image = nil
        placement = nil
        isHidden = true
        layer?.contents = nil
    }

    private var label: NSAttributedString {
        NSAttributedString(string: color.hex, attributes: [.font: Self.font, .foregroundColor: NSColor.white])
    }

    /// As `PixelLoupePill`: a dot of the colour and the hex, 12 pt in from each end.
    private func pillRect(in placement: PixelLoupeLayout.Placement) -> CGRect {
        let width = DS.Space.l * 2 + 10 + DS.Space.s + ceil(label.size().width)
        return CGRect(x: placement.pillCenter.x - width / 2, y: placement.pillCenter.y - PixelLoupeLayout.pillHeight / 2,
                      width: width, height: PixelLoupeLayout.pillHeight)
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let context = NSGraphicsContext.current?.cgContext, let image, let placement else { return }
        context.saveGState()
        context.translateBy(x: -frame.minX, y: -frame.minY)
        let ring = CGColor(srgbRed: CGFloat(color.red) / 255, green: CGFloat(color.green) / 255,
                           blue: CGFloat(color.blue) / 255, alpha: 1)
        PixelLoupeRenderer.draw(in: context, loupe: placement.loupe, image: image, pixel: pixel, ringColor: ring)

        let pill = pillRect(in: placement)
        let capsule = NSBezierPath(roundedRect: pill, xRadius: pill.height / 2, yRadius: pill.height / 2)
        NSColor.black.withAlphaComponent(0.85).setFill()
        capsule.fill()
        NSColor.white.withAlphaComponent(0.15).setStroke()
        capsule.lineWidth = 0.5
        capsule.stroke()
        let dot = NSBezierPath(ovalIn: CGRect(x: pill.minX + DS.Space.l, y: pill.midY - 5, width: 10, height: 10))
        NSColor(cgColor: ring)?.setFill()
        dot.fill()
        NSColor.white.withAlphaComponent(0.5).setStroke()
        dot.lineWidth = 0.5
        dot.stroke()
        let text = label
        text.draw(at: CGPoint(x: pill.minX + DS.Space.l + 10 + DS.Space.s, y: pill.midY - text.size().height / 2))
        context.restoreGState()
    }
}

/// A small pin on a picked spot, filled with the colour picked there, its tip on the pixel.
private final class ColorPinView: NSView {
    static let size = CGSize(width: 20, height: 26)
    /// The tip, in the pin's own coordinates.
    static let tip = CGPoint(x: 10, y: 22)
    private let color: NSColor

    init(color: PixelColor) {
        self.color = NSColor(srgbRed: CGFloat(color.red) / 255, green: CGFloat(color.green) / 255,
                             blue: CGFloat(color.blue) / 255, alpha: 1)
        super.init(frame: CGRect(origin: .zero, size: Self.size))
        wantsLayer = true
    }

    required init?(coder: NSCoder) { nil }

    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func draw(_ dirtyRect: NSRect) {
        let head = CGPath(ellipseIn: CGRect(x: Self.tip.x - 6.5, y: 3, width: 13, height: 13), transform: nil)
        let stem = CGMutablePath()
        stem.move(to: Self.tip)
        stem.addLine(to: CGPoint(x: Self.tip.x - 5, y: 13))
        stem.addLine(to: CGPoint(x: Self.tip.x + 5, y: 13))
        stem.closeSubpath()
        let pin = NSBezierPath(cgPath: head.union(stem))
        NSGraphicsContext.saveGraphicsState()
        let shadow = NSShadow()
        shadow.shadowColor = .black.withAlphaComponent(0.35)
        shadow.shadowBlurRadius = 2
        shadow.shadowOffset = .zero
        shadow.set()
        color.setFill()
        pin.fill()
        NSGraphicsContext.restoreGraphicsState()
        NSColor.white.withAlphaComponent(0.9).setStroke()
        pin.lineWidth = 1.25
        pin.stroke()
    }
}

extension NSCursor {
    /// The Color Picker's ring: white edged in dark, so it shows on any colour; its hotspot is the centre.
    static let colorPickerRing: NSCursor = {
        let size = NSSize(width: 17, height: 17)
        let image = NSImage(size: size, flipped: false) { rect in
            let ring = NSBezierPath(ovalIn: rect.insetBy(dx: 3, dy: 3))
            NSColor.black.withAlphaComponent(0.55).setStroke()
            ring.lineWidth = 3.5
            ring.stroke()
            NSColor.white.setStroke()
            ring.lineWidth = 1.5
            ring.stroke()
            return true
        }
        return NSCursor(image: image, hotSpot: NSPoint(x: size.width / 2, y: size.height / 2))
    }()
}

import AppKit
import SwiftUI

/// The screen Color Picker's floating palette: the picked colours as labelled stripes, from the first pick until its
/// × is clicked. While picking it floats over the picker's overlay, lets clicks through and fades where the pointer or
/// loupe is; once picking ends it copies the palette once and stays as a tool palette that never takes the keyboard,
/// so a click on a stripe copies that colour and the next ⌘V still lands in the app in front.
@MainActor
@Observable
final class ColorPalettePanel {
    static let shared = ColorPalettePanel()

    static let height: CGFloat = 80
    static let endCapWidth: CGFloat = 36
    private static let stripeWidth: CGFloat = 88
    private static let minWidth: CGFloat = 220
    private static let maxWidth: CGFloat = 760
    /// Above the Dock: the preview's cards sit in the bottom corners, so the bottom centre is free.
    private static let bottomGap: CGFloat = 24
    /// One above the picker's overlay, so the pane shows over the frozen screen.
    private static let pickingLevel = NSWindow.Level(rawValue: NSWindow.Level.screenSaver.rawValue + 1)

    private(set) var session = ColorPaletteSession()
    private(set) var isPicking = false
    private(set) var hoveredIndex: Int?
    private(set) var copiedIndex: Int?
    private(set) var pulsedIndex: Int?
    private(set) var copiedAll = false

    @ObservationIgnored private var panel: NSPanel?
    /// The pane's bottom centre while it's open.
    @ObservationIgnored private var anchor: CGPoint?
    /// Where the user dragged it, kept until Sukusho quits.
    @ObservationIgnored private var draggedAnchor: CGPoint?
    /// Above zero while Sukusho moves the pane itself (resizes can overlap), so only the user's drags count as
    /// `draggedAnchor`.
    @ObservationIgnored private var placing = 0
    @ObservationIgnored private var isDimmed = false
    @ObservationIgnored private var copiedTask: Task<Void, Never>?
    @ObservationIgnored private var copiedAllTask: Task<Void, Never>?
    @ObservationIgnored private var pulseTask: Task<Void, Never>?

    private init() {}

    /// The pane's window while it's on screen, which the picker's freeze leaves out.
    var windowID: CGWindowID? {
        guard let panel, panel.isVisible else { return nil }
        return CGWindowID(panel.windowNumber)
    }

    private static var reduceMotion: Bool { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }

    // MARK: - Picking

    /// The picker opened: an open pane keeps its colours and takes the new picks, click-through above the overlay.
    func beginPicking() {
        isPicking = true
        hoveredIndex = nil
        guard let panel else { return }
        panel.level = Self.pickingLevel
        panel.ignoresMouseEvents = true
    }

    /// Adds a picked colour, showing the pane on the first; a colour already there pulses instead.
    @discardableResult
    func recordPick(_ hex: String) -> ColorPaletteSession.AddResult {
        let result = session.add(hex)
        switch result {
        case .added: place()
        case .duplicate(let index): pulse(index)
        }
        return result
    }

    /// ⌫ while picking: the last colour goes.
    func removeLast() -> String? {
        let removed = session.removeLast()
        if removed != nil { place() }
        return removed
    }

    /// Picking ended, however it ended: copies the palette once if it changed since its last copy, and the pane stays
    /// until its ×. With nothing picked it closes and copies nothing.
    func finishPicking() {
        isPicking = false
        isDimmed = false
        guard !session.colors.isEmpty else { return close() }
        if let payload = session.clipboardPayloadIfChanged() { Self.copy(payload) }
        guard let panel else { return }
        panel.level = .floating
        panel.ignoresMouseEvents = false
        panel.alphaValue = 1
    }

    /// Fades the pane to 20 % where the pointer or the loupe meets it, so the pixels under it stay in sight; it
    /// never moves out of the way.
    func updatePointerOverlap(screenPoint: CGPoint, loupeScreenRect: CGRect?) {
        guard isPicking, let panel, panel.isVisible else { return }
        let zone = panel.frame.insetBy(dx: -12, dy: -12)
        let dim = zone.contains(screenPoint) || loupeScreenRect.map(zone.intersects) == true
        guard dim != isDimmed else { return }
        isDimmed = dim
        let alpha: CGFloat = dim ? 0.2 : 1
        guard !Self.reduceMotion else { panel.alphaValue = alpha; return }
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.15
            panel.animator().alphaValue = alpha
        }
    }

    // MARK: - The pane's own controls

    func copy(index: Int) {
        guard session.colors.indices.contains(index) else { return }
        Self.copy(session.colors[index])
        copiedIndex = index
        copiedTask?.cancel()
        copiedTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(1))
            guard !Task.isCancelled else { return }
            self?.copiedIndex = nil
        }
    }

    func copyAll() {
        guard let payload = session.copyAllPayload() else { return }
        Self.copy(payload)
        copiedAll = true
        copiedAllTask?.cancel()
        copiedAllTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(1.2))
            guard !Task.isCancelled else { return }
            self?.copiedAll = false
        }
    }

    /// `—` or Remove: takes the colour out without copying again. The last one closes the pane.
    func remove(at index: Int) {
        guard session.remove(at: index) != nil else { return }
        hoveredIndex = nil
        copiedIndex = nil
        session.colors.isEmpty ? close() : place()
    }

    /// × closes the pane and forgets its colours; History still has what was copied.
    func close() {
        session = ColorPaletteSession()
        hoveredIndex = nil
        copiedIndex = nil
        pulsedIndex = nil
        copiedAll = false
        anchor = nil
        panel?.orderOut(nil)
    }

    /// A normal copy that Clipboard History keeps, credited to Sukusho: neither the overlay nor the pane makes Sukusho
    /// the front app, so without the marker History would file it under whichever app is in front. No `ownType`, which
    /// would make History skip it.
    static func copy(_ text: String) {
        let item = NSPasteboardItem()
        item.setString(text, forType: .string)
        item.setString(Bundle.main.bundleIdentifier ?? "com.tommyent.Sukusho", forType: .init(ClipboardCapturePolicy.sourceType))
        NSPasteboard.general.clearContents()
        NSPasteboard.general.writeObjects([item])
    }

    // MARK: - Window

    private func pulse(_ index: Int) {
        pulsedIndex = index
        pulseTask?.cancel()
        pulseTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(350))
            guard !Task.isCancelled else { return }
            self?.pulsedIndex = nil
        }
    }

    /// Shows the pane at its anchor, as wide as its colours ask, or hides it when it has none.
    private func place() {
        guard !session.colors.isEmpty else {
            panel?.orderOut(nil)
            anchor = nil
            return
        }
        let panel = panel ?? makePanel()
        let pointer = NSEvent.mouseLocation
        let start = anchor ?? draggedAnchor
        let screen = NSScreen.screens.first { $0.frame.contains(start ?? pointer) } ?? NSScreen.main
        guard let visible = screen?.visibleFrame else { return }
        let anchor = start ?? CGPoint(x: visible.midX, y: visible.minY + Self.bottomGap)
        self.anchor = anchor
        let width = min(max(CGFloat(session.colors.count) * Self.stripeWidth + Self.endCapWidth, Self.minWidth),
                        min(Self.maxWidth, visible.width - 64))
        var frame = CGRect(x: anchor.x - width / 2, y: anchor.y, width: width, height: Self.height)
        frame.origin.x = min(max(frame.minX, visible.minX), visible.maxX - width)
        frame.origin.y = min(max(frame.minY, visible.minY), visible.maxY - Self.height)

        guard panel.isVisible else {
            setFrame(frame, of: panel)
            panel.alphaValue = 1
            isDimmed = false
            panel.level = isPicking ? Self.pickingLevel : .floating
            panel.ignoresMouseEvents = isPicking
            panel.orderFrontRegardless()
            return
        }
        guard !Self.reduceMotion else { return setFrame(frame, of: panel) }
        placing += 1
        NSAnimationContext.runAnimationGroup({ context in
            context.duration = 0.18
            panel.animator().setFrame(frame, display: true)
        }, completionHandler: { [weak self, weak panel] in
            MainActor.assumeIsolated {
                self?.placing -= 1
                panel?.invalidateShadow()
            }
        })
    }

    private func setFrame(_ frame: CGRect, of panel: NSPanel) {
        placing += 1
        panel.setFrame(frame, display: true)
        panel.invalidateShadow()
        placing -= 1
    }

    private func makePanel() -> NSPanel {
        let panel = NSPanel(contentRect: CGRect(x: 0, y: 0, width: Self.minWidth, height: Self.height),
                            styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.becomesKeyOnlyIfNeeded = true
        panel.hidesOnDeactivate = false
        panel.isFloatingPanel = true
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.hasShadow = true
        panel.isReleasedWhenClosed = false
        panel.animationBehavior = .utilityWindow
        let host = ColorPaletteHostingView(rootView: ColorPaletteView(model: self))
        host.onHover = { [weak self] point in self?.hover(at: point) }
        panel.contentView = host
        PreviewWindowCaptureExclusion.shared.register(window: panel)
        _ = NotificationCenter.default.addObserver(forName: NSWindow.didMoveNotification, object: panel, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.panelMoved() }
        }
        self.panel = panel
        return panel
    }

    private func panelMoved() {
        guard placing == 0, let panel, panel.isVisible else { return }
        let moved = CGPoint(x: panel.frame.midX, y: panel.frame.minY)
        anchor = moved
        draggedAnchor = moved
    }

    /// The stripe under the pointer, from the hosting view's own tracking: SwiftUI's hover doesn't reach a window of
    /// an app that isn't active. Each stripe's equal share maps to it, which its widened stripe always covers.
    private func hover(at point: CGPoint?) {
        let count = session.colors.count
        let stripes = (panel?.frame.width ?? 0) - Self.endCapWidth
        guard !isPicking, count > 0, stripes > 0, let point, point.x >= 0, point.x < stripes, point.y >= 0,
              point.y <= Self.height else {
            if hoveredIndex != nil { hoveredIndex = nil }
            return
        }
        let index = min(count - 1, Int(point.x / (stripes / CGFloat(count))))
        if hoveredIndex != index { hoveredIndex = index }
    }
}

/// Copies on the first click without taking the keyboard from the app in front.
private final class ColorPaletteHostingView: NSHostingView<ColorPaletteView> {
    var onHover: ((CGPoint?) -> Void)?
    private var hoverArea: NSTrackingArea?

    override var needsPanelToBecomeKey: Bool { false }
    override var isOpaque: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let hoverArea, trackingAreas.contains(hoverArea) { return }
        let area = NSTrackingArea(rect: .zero, options: [.mouseMoved, .mouseEnteredAndExited, .activeAlways, .inVisibleRect],
                                  owner: self)
        addTrackingArea(area)
        hoverArea = area
    }

    override func mouseMoved(with event: NSEvent) {
        super.mouseMoved(with: event)
        onHover?(convert(event.locationInWindow, from: nil))
    }

    override func mouseEntered(with event: NSEvent) {
        super.mouseEntered(with: event)
        onHover?(convert(event.locationInWindow, from: nil))
    }

    override func mouseExited(with event: NSEvent) {
        super.mouseExited(with: event)
        onHover?(nil)
    }
}

private struct ColorPaletteView: View {
    let model: ColorPalettePanel

    private static let radius = DS.Radius.card

    var body: some View {
        HStack(spacing: 0) {
            PaletteStripes(
                hexes: model.session.colors, showsLabels: true, copiedIndex: model.copiedIndex,
                hoveredIndex: model.isPicking ? nil : model.hoveredIndex, pulsedIndex: model.pulsedIndex,
                widensHovered: true,
                onCopy: { index, _ in model.copy(index: index) },
                onRemove: { index, _ in model.remove(at: index) }
            )
            .clipShape(UnevenRoundedRectangle(topLeadingRadius: Self.radius, bottomLeadingRadius: Self.radius))
            endCap
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Picked colors")
    }

    /// Close, a grip to drag the pane by and Copy All, always shown.
    private var endCap: some View {
        let shape = UnevenRoundedRectangle(bottomTrailingRadius: Self.radius, topTrailingRadius: Self.radius)
        return VStack(spacing: 0) {
            Button(action: model.close) { glyph("xmark") }
                .buttonStyle(.plain)
                .help("Close")
                .accessibilityLabel("Close the palette")
            Spacer(minLength: 0)
            Image(systemName: "line.3.horizontal")
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(Palette.secondaryLabel)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
            Spacer(minLength: 0)
            Button(action: model.copyAll) { glyph(model.copiedAll ? "checkmark" : "doc.on.doc") }
                .buttonStyle(.plain)
                .help("Copy All")
                .accessibilityLabel(model.copiedAll ? "Copied all colors" : "Copy all colors")
        }
        .padding(.vertical, DS.Space.xs)
        .frame(width: ColorPalettePanel.endCapWidth)
        .frame(maxHeight: .infinity)
        .background(ColorPaletteDragArea())
        .floatingGlass(in: shape)
    }

    private func glyph(_ name: String) -> some View {
        Image(systemName: name)
            .font(.system(size: GlassMetrics.symbolSize, weight: .semibold))
            .foregroundStyle(Palette.label)
            .contentTransition(.symbolEffect(.replace))
            .frame(width: 28, height: 28)
            .contentShape(Rectangle())
    }
}

/// The end-cap's background: dragging there moves the pane; its buttons sit on top.
private struct ColorPaletteDragArea: NSViewRepresentable {
    func makeNSView(context: Context) -> NSView { DragView() }
    func updateNSView(_ nsView: NSView, context: Context) {}

    final class DragView: NSView {
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
        override func mouseDown(with event: NSEvent) { window?.performDrag(with: event) }
    }
}

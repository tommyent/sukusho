//
//  RecordingBarPresenter.swift
//  Screendrop
//
//  One floating bar, two modes. Before recording it picks the source and the
//  capture inputs; during recording it drives the session. They share a
//  single panel so the handoff is a morph - the bar's rounded rect animates
//  to the new width while the controls cross-fade - rather than one window
//  vanishing and another appearing somewhere near it.
//

import AppKit
import SwiftUI

@Observable
@MainActor
final class RecordingBarPresenter {
    static let shared = RecordingBarPresenter()

    enum Mode: Equatable {
        case picker
        case recording
    }

    private(set) var mode: Mode = .picker
    private(set) var pickerGeneration = 0

    /// The bar's frame inside the panel's content view, reported by SwiftUI.
    /// The panel is deliberately much larger than the bar, so this is what
    /// tells the hosting view which part of itself is real and satellite
    /// windows where to anchor.
    var barFrameInPanel: CGRect = .zero {
        didSet {
            if barFrameInPanel != oldValue { clampPanelToScreen() }
        }
    }
    var visibilityBannerFrameInPanel: CGRect = .zero {
        didSet {
            if visibilityBannerFrameInPanel != oldValue { clampPanelToScreen() }
        }
    }

    private var showsVisibilityBanner: Bool {
        mode == .picker && PreviewWindowCaptureExclusion.includesAppWindowsInCaptures
    }

    func containsPanelPoint(_ point: CGPoint) -> Bool {
        if barFrameInPanel.contains(point) { return true }
        return showsVisibilityBanner && visibilityBannerFrameInPanel.contains(point)
    }

    @ObservationIgnored private var panel: NSPanel?
    @ObservationIgnored private var moveObserver: NSObjectProtocol?
    @ObservationIgnored private var screenObserver: NSObjectProtocol?
    @ObservationIgnored private var pendingAreaOrigin: (origin: CGPoint, displayID: CGDirectDisplayID)?
    @ObservationIgnored private var deferredClamp = DeferredBarClamp()
    @ObservationIgnored private var mouseUpMonitors: [Any] = []
    @ObservationIgnored private var mouseReleaseWatchTask: Task<Void, Never>?

    private init() {}

    // MARK: Picker

    func togglePicker() {
        if let panel, panel.isVisible, mode == .picker {
            dismissPicker()
        } else {
            showPicker()
        }
    }

    func dismissPicker() {
        hide()
        Task { [picker = pickerGeneration] in
            if picker == pickerGeneration { await CameraRecordingManager.shared.stopPreview() }
        }
    }

    func showPicker() {
        // A scrolling capture is using the region highlight.
        guard !ScrollingCapturePresenter.shared.isRunning else {
            NSSound.beep()
            return
        }
        // While a recording is live the bar holds its controls, the only
        // on-screen way to stop it, and the picker couldn't start anything
        // anyway. Leave them in place.
        guard !ScreenRecordingManager.shared.isActive else { return }
        if panel?.isVisible != true {
            PreviewWindowCaptureExclusion.shared.beginRecordingChoice()
        }
        pendingAreaOrigin = nil
        pickerGeneration += 1
        let panel = panel ?? makePanel()
        PreviewWindowCaptureExclusion.shared.register(window: panel)
        Task {
            await RecordingSourceCatalog.shared.refresh()
        }
        mode = .picker
        position(panel, displayID: ActiveDisplayResolver.activeDisplayID(preferPointer: false))
        panel.orderFrontRegardless()
        // Key without activating (the panel is nonactivating): pointer styles
        // and Esc both resolve against the key window. Key-ness is dormant
        // while Screendrop isn't the active app, so this never pulls
        // keystrokes out of the app being recorded.
        panel.makeKey()
        warmCameraPreviewIfEnabled()
    }

    // MARK: Recording

    /// Called once capture is actually starting. If the bar is already up on
    /// the recording's display it morphs in place; otherwise it has to move,
    /// and there's nothing to morph from.
    func showRecording(displayID: CGDirectDisplayID?) {
        let panel = panel ?? makePanel()
        PreviewWindowCaptureExclusion.shared.register(window: panel)
        TeleprompterComposerPresenter.shared.hide()

        let preserved = pendingAreaOrigin
        pendingAreaOrigin = nil
        let isMorphing = panel.isVisible && isPositioned(panel, onDisplayID: displayID)
        if isMorphing {
            withAnimation(BarMetrics.modeChange) {
                mode = .recording
            }
        } else if let preserved, displayID == nil || preserved.displayID == displayID {
            mode = .recording
            panel.setFrameOrigin(preserved.origin)
        } else {
            mode = .recording
            position(panel, displayID: displayID)
        }
        panel.orderFrontRegardless()
        clampPanelToScreen()
        panel.makeKey()
    }

    /// Temporarily hides the bar for Area selection while remembering where the user placed it so
    /// the recording controls return to the same spot when the take begins on that display.
    func hideForAreaSelection() {
        let saved: (CGPoint, CGDirectDisplayID)? = if let panel, panel.isVisible, let displayID = barDisplayID {
            (panel.frame.origin, displayID)
        } else {
            nil
        }
        // The area's recording still follows this bar's choice of Sukusho windows.
        hidePanel()
        pendingAreaOrigin = saved
    }

    func hide() {
        hidePanel()
        PreviewWindowCaptureExclusion.shared.endRecordingChoice()
    }

    private func hidePanel() {
        cancelPendingClamp()
        pendingAreaOrigin = nil
        pickerGeneration += 1
        if mode == .picker { CaptureCountdownPresenter.shared.cancel() }
        // `orderOut` sends no exit events, so a hover that's live when the
        // bar hides has to be ended by hand - it holds the pointing hand.
        BarControlHoverView.endActiveHover()
        panel?.orderOut(nil)
        // The composer only makes sense floating above the bar.
        TeleprompterComposerPresenter.shared.hide()
        // Next appearance should always start as the picker, and without
        // animating out of a mode nobody can see.
        mode = .picker
    }

    // MARK: Geometry

    /// Where the bar currently sits on screen, so satellite windows (the
    /// teleprompter composer) can anchor to it even after the user drags it
    /// around. This is the visible bar, not the panel: the panel is padded
    /// out with transparent slack for the tooltips and shadows, and anchoring
    /// to that would leave satellites floating clear of the bar.
    var barFrame: CGRect? {
        guard let panel, panel.isVisible, barFrameInPanel != .zero else { return nil }
        return BarPanelGeometry.screenRect(forPanelRect: barFrameInPanel, in: panel.frame)
    }

    /// The visible bar together with the amber visibility pill when shown, so a satellite flipped
    /// below the bar clears the pill too while still aligning to `barFrame.maxY` above.
    var visibleContentFrame: CGRect? {
        guard let panel, panel.isVisible, barFrameInPanel != .zero else { return nil }
        let content = BarPanelGeometry.visibleContentInPanel(
            barFrame: barFrameInPanel,
            bannerFrame: visibilityBannerFrameInPanel,
            showsBanner: showsVisibilityBanner
        )
        return BarPanelGeometry.screenRect(forPanelRect: content, in: panel.frame)
    }

    /// The display owning the visible bar (resolved from its midpoint, ignoring transparent panel
    /// slack that can spill across a display seam).
    var barScreen: NSScreen? {
        guard let panel else { return nil }
        let visibleBar = barFrameInPanel != .zero
            ? BarPanelGeometry.screenRect(forPanelRect: barFrameInPanel, in: panel.frame)
            : panel.frame
        let screens = NSScreen.screens
        if let index = BarPanelGeometry.screenIndex(forVisibleBar: visibleBar, screenFrames: screens.map(\.frame)) {
            return screens[index]
        }
        return panel.screen ?? NSScreen.main
    }

    var barDisplayID: CGDirectDisplayID? {
        barScreen.flatMap(ActiveDisplayResolver.displayID(for:))
    }

    private static var isPrimaryMouseButtonDown: Bool {
        NSEvent.pressedMouseButtons & 1 != 0
    }

    /// Keeps the visible bar (and amber pill, when shown) inside the destination screen's visible
    /// frame after drags, size changes, or display reconfigurations. If the primary mouse button
    /// is held (during a drag or a background click), defers one recheck until after release.
    func clampPanelToScreen() {
        guard let panel, panel.isVisible, barFrameInPanel != .zero else {
            cancelPendingClamp()
            return
        }
        guard deferredClamp.request(isPrimaryMouseDown: Self.isPrimaryMouseButtonDown) else {
            scheduleClampAfterMouseRelease()
            return
        }
        cancelPendingClamp()
        applyClamp(to: panel)
    }

    private func applyClamp(to panel: NSPanel) {
        guard panel.isVisible, barFrameInPanel != .zero, let visibleFrame = barScreen?.visibleFrame else { return }
        let visibleContent = BarPanelGeometry.visibleContentInPanel(
            barFrame: barFrameInPanel,
            bannerFrame: visibilityBannerFrameInPanel,
            showsBanner: showsVisibilityBanner
        )
        let clamped = BarPanelGeometry.clampedPanelFrame(
            panel.frame,
            visibleContentInPanel: visibleContent,
            to: visibleFrame
        )
        if clamped.origin != panel.frame.origin {
            panel.setFrameOrigin(clamped.origin)
        }
    }

    private func scheduleClampAfterMouseRelease() {
        guard mouseUpMonitors.isEmpty, mouseReleaseWatchTask == nil else { return }
        if let local = NSEvent.addLocalMonitorForEvents(matching: .leftMouseUp, handler: { [weak self] event in
            Task { @MainActor [weak self] in
                self?.finishPendingClampIfReleased()
            }
            return event
        }) {
            mouseUpMonitors.append(local)
        }
        if let global = NSEvent.addGlobalMonitorForEvents(matching: .leftMouseUp, handler: { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.finishPendingClampIfReleased()
            }
        }) {
            mouseUpMonitors.append(global)
        }
        // `NSWindow.performDrag(with:)` hands tracking to WindowServer, which can consume
        // `.leftMouseUp` without delivering it to app monitors; poll `pressedMouseButtons`
        // until release so the post-drag clamp still runs.
        mouseReleaseWatchTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(30))
                guard let self, !Task.isCancelled else { return }
                if !Self.isPrimaryMouseButtonDown {
                    self.finishPendingClampIfReleased()
                    return
                }
            }
        }
    }

    private func finishPendingClampIfReleased() {
        guard deferredClamp.consumeIfReady(isPrimaryMouseDown: Self.isPrimaryMouseButtonDown) else { return }
        stopMouseReleaseWaiters()
        if let panel {
            applyClamp(to: panel)
        }
    }

    private func cancelPendingClamp() {
        deferredClamp.cancel()
        stopMouseReleaseWaiters()
    }

    private func stopMouseReleaseWaiters() {
        for monitor in mouseUpMonitors {
            NSEvent.removeMonitor(monitor)
        }
        mouseUpMonitors.removeAll()
        mouseReleaseWatchTask?.cancel()
        mouseReleaseWatchTask = nil
    }

    private func isPositioned(_ panel: NSPanel, onDisplayID displayID: CGDirectDisplayID?) -> Bool {
        guard let displayID else { return true }
        return barDisplayID == displayID
    }

    private func position(_ panel: NSPanel, displayID: CGDirectDisplayID?) {
        let screen = ActiveDisplayResolver.screen(for: displayID) ?? NSScreen.main
        let visibleFrame = screen?.visibleFrame ?? CGRect(x: 0, y: 0, width: 800, height: 600)
        let size = CGSize(width: BarMetrics.panelWidth, height: BarMetrics.panelHeight)
        let origin = CGPoint(
            x: visibleFrame.midX - size.width / 2,
            // Dropped by the bottom slack so the bar - not the panel - lands
            // 48pt above the visible frame.
            y: visibleFrame.minY + 48 - BarMetrics.bottomSlack
        )
        panel.setFrame(CGRect(origin: origin, size: size), display: true)
    }

    /// The bar's hosting view is created once and just reordered in/out on
    /// every show/hide, so its SwiftUI `.task` never reruns after the first
    /// appearance. Reading the camera preference here - on every real
    /// `showPicker()` - is what makes a camera left on from a previous
    /// session warm up immediately instead of needing an off/on toggle.
    private func warmCameraPreviewIfEnabled() {
        let cameraID = ScreendropPreferences.recordingCameraDeviceID
        guard !cameraID.isEmpty else { return }
        let displayID = ActiveDisplayResolver.activeDisplayID(preferPointer: false)
        let picker = pickerGeneration
        Task {
            guard picker == pickerGeneration, mode == .picker,
                  ScreendropPreferences.recordingCameraDeviceID == cameraID else { return }
            await CameraRecordingManager.shared.startPreview(deviceID: cameraID, displayID: displayID)
        }
    }

    private func makePanel() -> NSPanel {
        let size = CGSize(width: BarMetrics.panelWidth, height: BarMetrics.panelHeight)
        let panel = RecordingBarPanel(
            contentRect: CGRect(origin: .zero, size: size),
            styleMask: [.borderless, .nonactivatingPanel, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )

        panel.backgroundColor = .clear
        panel.isOpaque = false
        // Shadows are drawn in SwiftUI, not by AppKit. The window shadow is
        // derived from the window's alpha silhouette and recomputed lazily,
        // so anything that fades or resizes inside the panel - the tooltip,
        // the morph - leaves its shadow outline hanging for a frame or two
        // after the fill has moved on. The panel reserves slack on all four
        // sides so SwiftUI's shadows aren't clipped by the panel edge, which
        // was the original reason for using the AppKit one.
        panel.hasShadow = false
        panel.hidesOnDeactivate = false
        panel.isFloatingPanel = true
        panel.isReleasedWhenClosed = false
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.isMovableByWindowBackground = true
        // The controls track hover themselves so they still highlight while
        // Screendrop is in the background, which is the whole time a recording
        // is running. Their tracking areas need the moved events.
        panel.acceptsMouseMovedEvents = true
        // Nothing in the bar wants a cursor other than the pointing hand its
        // controls push. Left on, AppKit's own cursor rectangles reset the
        // pointer to an arrow on every mouse move the moment Screendrop is
        // the active app - which it is whenever the picker is opened from
        // inside the app.
        panel.disableCursorRects()
        panel.titleVisibility = .hidden
        panel.titlebarAppearsTransparent = true
        PreviewWindowCaptureExclusion.shared.register(window: panel)

        let hostingView = RecordingBarHostingView(rootView: RecordingBarView())
        hostingView.frame = CGRect(origin: .zero, size: size)
        // The panel is sized explicitly and the bar inside it animates its own
        // width during a morph. Left to bridge its ideal size onto the
        // window, the hosting view and the window fight over sizing every
        // frame until AppKit's constraint watchdog kills the app.
        hostingView.sizingOptions = []
        hostingView.translatesAutoresizingMaskIntoConstraints = true
        hostingView.autoresizingMask = [.width, .height]
        hostingView.wantsLayer = true
        hostingView.layer?.backgroundColor = NSColor.clear.cgColor
        hostingView.layer?.isOpaque = false
        panel.contentView = hostingView
        panel.contentView?.superview?.wantsLayer = true
        panel.contentView?.superview?.layer?.backgroundColor = NSColor.clear.cgColor
        panel.contentView?.superview?.layer?.isOpaque = false

        self.panel = panel
        moveObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.didMoveNotification,
            object: panel,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.clampPanelToScreen()
            }
        }
        screenObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.clampPanelToScreen()
            }
        }
        return panel
    }
}

/// Internal so the pointer capture can tell the bar's own clicks apart.
final class RecordingBarPanel: NSPanel {
    override var canBecomeKey: Bool {
        true
    }

    override var canBecomeMain: Bool {
        false
    }

    override func performDrag(with event: NSEvent) {
        super.performDrag(with: event)
        RecordingBarPresenter.shared.clampPanelToScreen()
    }

    override func cancelOperation(_ sender: Any?) {
        // Escape backs out of picking a source; it must not abandon a
        // recording that's already running.
        guard RecordingBarPresenter.shared.mode == .picker else { return }
        RecordingBarPresenter.shared.dismissPicker()
    }
}

private final class RecordingBarHostingView<Content: View>: NSHostingView<Content> {
    override var isOpaque: Bool {
        false
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool {
        true
    }

    /// The panel is much larger than the bar - fixed size, so a morph never
    /// resizes the window, plus slack for tooltips and shadows. AppKit
    /// hit-tests by view bounds, not alpha, so without this all that empty
    /// space would silently swallow clicks meant for whatever is behind it.
    override func hitTest(_ point: NSPoint) -> NSView? {
        // SwiftUI reports a top-left origin, and NSHostingView is flipped, so
        // the two agree without conversion.
        guard RecordingBarPresenter.shared.containsPanelPoint(convert(point, from: superview)) else {
            return nil
        }
        return super.hitTest(point)
    }
}

// MARK: - Bar

private struct RecordingBarView: View {
    @State private var presenter = RecordingBarPresenter.shared
    @State private var tooltip = BarTooltipModel()
    @AppStorage(ScreendropPreferences.includeAppWindowsInCapturesKey)
    private var includeAppWindowsInCaptures = false
    /// This recording's choice over Settings', which it starts from.
    private var includesAppWindows: Bool {
        PreviewWindowCaptureExclusion.shared.recordingChoice.includes(settings: includeAppWindowsInCaptures)
    }

    var body: some View {
        bar
            // The panel is a fixed size both modes sit inside, so a morph only
            // ever changes the bar's own width - never the window's. The bar
            // sits at the bottom: the slack above it is the tooltip's room,
            // the slack below holds the reminder and its shadow. Reserving
            // it in both modes keeps the bar stationary when it disappears.
            .padding(.bottom, BarMetrics.bottomSlack)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
            .coordinateSpace(.named(BarCoordinateSpace.panel))
            .environment(tooltip)
            .onChange(of: includesAppWindows) { _, _ in
                PreviewWindowCaptureExclusion.shared.refreshRegisteredWindows()
                Task { await RecordingSourceCatalog.shared.refresh() }
                presenter.clampPanelToScreen()
            }
    }

    private var bar: some View {
        HStack(spacing: 0) {
            barDragHandle
            Group {
                switch presenter.mode {
                case .picker where CaptureCountdownPresenter.shared.isCountingDownToRecord:
                    RecordingCountdownControls()
                case .picker:
                    RecordingPickerControls()
                case .recording:
                    RecordingSessionControls()
                }
            }
            // The outgoing controls leave instantly so the bar starts narrowing
            // immediately; a fading-out set would hold its layout width and the
            // bar would visibly bulge to fit both before collapsing.
            .transition(.asymmetric(insertion: .opacity, removal: .identity))
        }
        .padding(.horizontal, BarMetrics.horizontalPadding)
        .frame(height: BarMetrics.height)
        // Clipped to the same shape the glass takes, so a morph reveals and
        // hides the controls behind the narrowing edge instead of letting
        // them spill past it.
        .clipShape(barShape)
        .glassEffect(.regular, in: barShape)
        .overlay {
            barShape.strokeBorder(BarMetrics.edge, lineWidth: 0.5)
        }
        .contentShape(barShape)
        // `NSHostingView` over `.glassEffect` claims the bar's region from
        // WindowServer's `isMovableByWindowBackground`, so attach SwiftUI's
        // window drag directly; child buttons and menus still take priority.
        .gesture(WindowDragGesture())
        .background(alignment: .bottom) {
            if presenter.mode == .picker && includesAppWindows {
                visibilityBanner
                    .offset(y: BarMetrics.visibilityBannerHeight + BarMetrics.visibilityBannerGap)
            }
        }
        .coordinateSpace(.named(BarCoordinateSpace.bar))
        .overlay(tooltipLayer)
        // Satellite windows anchor to the bar itself, excluding the reminder.
        .onGeometryChange(for: CGRect.self) {
            $0.frame(in: .named(BarCoordinateSpace.panel))
        } action: {
            presenter.barFrameInPanel = $0
        }
    }

    /// Subtle leading grip so the bar has an obvious grab target in addition to
    /// dragging any non-control part of its background.
    private var barDragHandle: some View {
        HStack(spacing: 2.5) {
            ForEach(0..<2, id: \.self) { _ in
                VStack(spacing: 3) {
                    ForEach(0..<3, id: \.self) { _ in
                        Circle()
                            .frame(width: 2.5, height: 2.5)
                    }
                }
            }
        }
        .foregroundStyle(BarMetrics.activeTint.opacity(0.32))
        .padding(.leading, 4)
        .padding(.trailing, 2)
        .frame(height: BarMetrics.controlSize)
        .contentShape(Rectangle())
        .pointerStyle(.grabIdle)
        .accessibilityHidden(true)
    }

    /// Amber is caution: Sukusho's own windows will be in this recording. The switch turns that
    /// off for this recording only; Settings stays as it is.
    private var visibilityBanner: some View {
        HStack(spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(BarMetrics.caution)
                .accessibilityHidden(true)
            Text("Sukusho windows will be captured")
                .foregroundStyle(BarMetrics.activeTint)
            Toggle("Include Sukusho windows in this recording", isOn: Binding(
                get: { includesAppWindows },
                set: { PreviewWindowCaptureExclusion.shared.recordingChoice.set($0) }
            ))
                .labelsHidden()
                .toggleStyle(.switch)
                .controlSize(.mini)
                .tint(BarMetrics.caution)
                .accessibilityHint("Turn off to hide Sukusho windows from this recording.")
        }
        .font(.system(size: 12, weight: .semibold))
        .padding(.leading, 12)
        .padding(.trailing, 8)
        .frame(height: BarMetrics.visibilityBannerHeight)
        .fixedSize()
        .background(Capsule().fill(BarMetrics.caution.opacity(0.2)))
        .glassEffect(.regular, in: Capsule())
        .overlay {
            Capsule().strokeBorder(BarMetrics.caution.opacity(0.5), lineWidth: 1)
        }
        .contentShape(Capsule())
        .gesture(WindowDragGesture())
        .onGeometryChange(for: CGRect.self) {
            $0.frame(in: .named(BarCoordinateSpace.panel))
        } action: {
            presenter.visibilityBannerFrameInPanel = $0
        }
    }

    /// Positioned off the hovered control's measured frame rather than a
    /// hardcoded index, so it keeps tracking when the bar's contents change -
    /// a mode swap, or the display picker becoming a menu on a second monitor.
    private var tooltipLayer: some View {
        GeometryReader { _ in
            if let target = tooltip.visible {
                // Bottom-aligned in the tallest pill's room, so a one-line name sits as close
                // to the bar as a two-line one.
                BarTooltipPill(hover: target.hover)
                    .frame(height: BarTooltip.pillHeight, alignment: .bottom)
                    .position(
                        x: target.frame.midX,
                        y: -(BarTooltip.gap + BarTooltip.pillHeight / 2)
                    )
            }
        }
        .allowsHitTesting(false)
        // Keyed on the id as well as the text so sliding the pointer along
        // the bar glides the pill from control to control rather than
        // cross-fading it in place.
        .animation(.hover, value: tooltip.visible?.id)
        .animation(.hover, value: tooltip.visible?.hover)
    }

    private var barShape: RoundedRectangle {
        RoundedRectangle(cornerRadius: BarMetrics.cornerRadius, style: .continuous)
    }
}

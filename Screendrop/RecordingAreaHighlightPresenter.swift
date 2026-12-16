//
//  RecordingAreaHighlightPresenter.swift
//  Screendrop
//

import AppKit
import ScreenCaptureKit

/// Dims everything outside the selected region while an area recording is in
/// progress, so the recording boundary stays visible under whatever windows
/// the user brings to the front. Purely decorative and click-through; capture
/// callers control whether the app's windows are excluded.
@MainActor
final class RecordingAreaHighlightPresenter {
    static let shared = RecordingAreaHighlightPresenter()

    private var panel: NSPanel?

    private init() {}

    /// - Parameter rect: the recorded area in AppKit/global screen
    ///   coordinates, matching `ScreenRecordingSource.Kind.area`'s rect.
    func show(display: SCDisplay, rect: CGRect) {
        hide()

        guard let screen = ActiveDisplayResolver.screen(for: display.displayID) ?? NSScreen.main else {
            return
        }

        let panel = NSPanel(
            contentRect: screen.frame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.hasShadow = false
        panel.level = .screenSaver
        panel.ignoresMouseEvents = true
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        panel.isReleasedWhenClosed = false

        let localRect = CGRect(
            x: rect.minX - screen.frame.minX,
            y: rect.minY - screen.frame.minY,
            width: rect.width,
            height: rect.height
        )
        panel.contentView = RecordingAreaHighlightView(
            frame: CGRect(origin: .zero, size: screen.frame.size),
            highlightRect: localRect
        )

        PreviewWindowCaptureExclusion.shared.register(window: panel)
        self.panel = panel
        panel.orderFrontRegardless()
    }

    func hide() {
        guard let panel else { return }
        if let highlightView = panel.contentView as? RecordingAreaHighlightView {
            highlightView.teardown()
        }
        panel.orderOut(nil)
        panel.contentView = nil
        panel.close()
        self.panel = nil
    }
}

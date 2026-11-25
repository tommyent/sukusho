//
//  ViewModifiers.swift
//  Screendrop
//
//  Reusable SwiftUI view modifiers and extensions.
//

import AppKit
import SwiftUI

// MARK: - On Click Outside

private struct ClickOutsideDetector: NSViewRepresentable {
    let enabled: Bool
    let action: () -> Void

    func makeNSView(context: Context) -> NSView {
        let view = ClickOutsideNSView()
        view.action = action
        view.isMonitorEnabled = enabled
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        guard let view = nsView as? ClickOutsideNSView else { return }
        view.action = action
        view.isMonitorEnabled = enabled
    }
}

private final class ClickOutsideNSView: NSView {
    var action: (() -> Void)?
    private var monitor: Any?

    var isMonitorEnabled: Bool = false {
        didSet {
            if isMonitorEnabled {
                installMonitor()
            } else {
                removeMonitor()
            }
        }
    }

    private func installMonitor() {
        guard monitor == nil else { return }
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] event in
            guard let self, let window = self.window else { return event }
            let locationInWindow = event.locationInWindow
            let locationInView = self.convert(locationInWindow, from: nil)
            if event.window !== window || !self.bounds.contains(locationInView) {
                self.action?()
            }
            return event
        }
    }

    private func removeMonitor() {
        if let monitor {
            NSEvent.removeMonitor(monitor)
        }
        monitor = nil
    }

    deinit {
        if let monitor {
            NSEvent.removeMonitor(monitor)
        }
    }
}

extension View {
    /// Fires when a click lands outside this view's bounds. The click is not consumed.
    func onClickOutside(enabled: Bool = true, perform action: @escaping () -> Void) -> some View {
        background(ClickOutsideDetector(enabled: enabled, action: action))
    }
}

// MARK: - Window Accessor

private struct WindowAccessorView: NSViewRepresentable {
    let onChange: (NSWindow?) -> Void

    func makeNSView(context: Context) -> WindowAccessorNSView {
        let view = WindowAccessorNSView()
        view.onChange = onChange
        return view
    }

    func updateNSView(_ nsView: WindowAccessorNSView, context: Context) {
        nsView.onChange = onChange
    }
}

private final class WindowAccessorNSView: NSView {
    var onChange: ((NSWindow?) -> Void)?

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        onChange?(window)
    }
}

extension View {
    /// Fires when this view's hosting NSWindow changes (attached or detached).
    func onWindowChange(_ onChange: @escaping (NSWindow?) -> Void) -> some View {
        background(WindowAccessorView(onChange: onChange))
    }

    /// Fires on a Space change, which can bring another desktop picture, and once a Wallpaper pick has asked macOS
    /// about the desktop picture's folder. A new picture set through NSWorkspace posted no com.apple.desktop
    /// notification in 20 s (macOS 26.7, m1, 2026-11-25), so the windows also look again when they become key.
    func onDesktopPictureChange(_ action: @escaping () -> Void) -> some View {
        onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.activeSpaceDidChangeNotification)) { _ in action() }
            .onReceive(NotificationCenter.default.publisher(for: GlassPicture.askedNotification)) { _ in action() }
    }
}

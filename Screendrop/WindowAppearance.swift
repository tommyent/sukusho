import AppKit
import SwiftUI

extension View {
    func windowAppearance(_ destination: BackgroundDestination, usesWorkspace: Bool = true) -> some View {
        modifier(WindowAppearance(destination: destination, usesWorkspace: usesWorkspace))
    }
}

private struct WindowAppearance: ViewModifier {
    let destination: BackgroundDestination
    let usesWorkspace: Bool
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @State private var increaseContrast = NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast

    func body(content: Content) -> some View {
        let store = WindowAppearanceStore.shared
        let theme = AppTheme.current(for: destination, preferences: store.preferences, systemIsDark: store.systemIsDark)
        let background = store.background(for: destination)
        let style = WorkspaceBackground.shown(background.style, reduceTransparency: reduceTransparency,
                                              increaseContrast: increaseContrast)
        let transparent = usesWorkspace && style == .transparent
        let colorScheme: ColorScheme = theme.isDark ? .dark : .light
        let appearance: NSAppearance.Name = switch (theme.isDark, increaseContrast) {
        case (true, true): .accessibilityHighContrastDarkAqua
        case (false, true): .accessibilityHighContrastAqua
        case (true, false): .darkAqua
        case (false, false): .aqua
        }
        return content
            .environment(\.backgroundDestination, destination)
            .environment(\.appearanceThemeID, theme.id)
            .environment(\.colorScheme, colorScheme)
            .preferredColorScheme(colorScheme)
            .toolbarColorScheme(colorScheme, for: .windowToolbar)
            .containerBackground(for: .window) {
                if transparent { Color.clear }
            }
            .background(WindowAppearanceBridge(appearance: appearance, isDark: theme.isDark, transparent: transparent,
                                               blur: WindowBackgroundBlur.radius(for: background.transparentBlur)))
            .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification)) { _ in
                increaseContrast = NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast
            }
    }
}

struct WindowAppearanceSettings: Equatable {
    let appearance: NSAppearance.Name
    let isDark: Bool
    let transparent: Bool
    let blur: Int32
}

private struct WindowAppearanceBridge: NSViewRepresentable {
    let appearance: NSAppearance.Name
    let isDark: Bool
    let transparent: Bool
    let blur: Int32

    func makeNSView(context: Context) -> WindowAppearanceHost { WindowAppearanceHost() }

    func updateNSView(_ view: WindowAppearanceHost, context: Context) {
        view.update(WindowAppearanceSettings(appearance: appearance, isDark: isDark, transparent: transparent, blur: blur))
    }

    static func dismantleNSView(_ view: WindowAppearanceHost, coordinator: ()) { view.restore() }
}

final class WindowAppearanceHost: NSView {
    private weak var styledWindow: NSWindow?
    private var originalAppearance: NSAppearance?
    private var originalBackground: (opaque: Bool, color: NSColor)?
    private(set) var appliedBlur: Int32?
    private var appliedBlurWindowNumber: Int?
    private var pending = false
    private var settings: WindowAppearanceSettings?
    var applyBlur: (Int32, Int) -> Bool = { WindowBackgroundBlur.apply($0, to: $1) }
    var windowNumberProvider: (NSWindow) -> Int = { $0.windowNumber }

    deinit {
        NotificationCenter.default.removeObserver(self)
    }

    func update(_ settings: WindowAppearanceSettings) {
        self.settings = settings
        schedule()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        let center = NotificationCenter.default
        center.removeObserver(self, name: NSWindow.didBecomeKeyNotification, object: nil)
        center.removeObserver(self, name: NSWindow.didChangeOcclusionStateNotification, object: nil)
        if let window {
            center.addObserver(self, selector: #selector(windowStateChanged(_:)), name: NSWindow.didBecomeKeyNotification, object: window)
            center.addObserver(self, selector: #selector(windowStateChanged(_:)), name: NSWindow.didChangeOcclusionStateNotification, object: window)
        }
        schedule()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        guard let settings, let window else { return }
        if window.appearance == nil || window.effectiveAppearance.isDarkAppearance != settings.isDark {
            schedule()
        }
    }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    @objc private func windowStateChanged(_ notification: Notification) { schedule() }

    // NSWindow appearance changes may invalidate constraints, so apply them outside SwiftUI's update pass.
    private func schedule() {
        guard !pending else { return }
        pending = true
        Task { @MainActor [weak self] in
            guard let self else { return }
            pending = false
            applyNow()
        }
    }

    func applyNow() {
        guard let settings else { return }
        if styledWindow !== window { restoreWindow() }
        guard let window else { return }
        if styledWindow == nil {
            styledWindow = window
            originalAppearance = window.appearance
        }
        if window.appearance?.name != settings.appearance {
            window.appearance = NSAppearance(named: settings.appearance)
        }

        if settings.transparent {
            if originalBackground == nil { originalBackground = (window.isOpaque, window.backgroundColor ?? .windowBackgroundColor) }
            if window.isOpaque { window.isOpaque = false }
            if window.backgroundColor != .clear { window.backgroundColor = .clear }
            let number = windowNumberProvider(window)
            if appliedBlur != settings.blur || appliedBlurWindowNumber != number, applyBlur(settings.blur, number) {
                appliedBlur = settings.blur
                appliedBlurWindowNumber = number
            }
        } else {
            restoreBackground(on: window)
        }
    }

    private func restoreBackground(on window: NSWindow) {
        if let original = originalBackground {
            window.backgroundColor = original.color
            window.isOpaque = original.opaque
            originalBackground = nil
        }
        if let currentBlur = appliedBlur {
            if currentBlur <= 0 || applyBlur(0, windowNumberProvider(window)) {
                appliedBlur = nil
                appliedBlurWindowNumber = nil
            }
        }
    }

    private func restoreWindow() {
        if let styledWindow {
            restoreBackground(on: styledWindow)
            styledWindow.appearance = originalAppearance
        }
        styledWindow = nil
        originalAppearance = nil
        originalBackground = nil
        appliedBlur = nil
        appliedBlurWindowNumber = nil
    }

    func restore() {
        settings = nil
        restoreWindow()
    }
}

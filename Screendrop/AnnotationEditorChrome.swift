//
//  AnnotationEditorChrome.swift
//  Screendrop
//

import AppKit
import QuartzCore
import SwiftUI

struct AnnotationZoomControl: View {
    @Bindable var model: AnnotationEditorModel

    var body: some View {
        Menu {
            // The image and AppKit annotation layer must receive the same
            // camera immediately; implicit SwiftUI-only animation splits them.
            Button("Zoom In") { model.zoomIn() }
                .keyboardShortcut("+", modifiers: .command)
                .disabled(!model.canZoomIn)
            Button("Zoom Out") { model.zoomOut() }
                .keyboardShortcut("-", modifiers: .command)
                .disabled(!model.canZoomOut)

            Divider()

            Button("Fit Canvas") { model.fitCanvas() }
                .keyboardShortcut("1", modifiers: .command)

            Divider()

            Button("50%") { model.setZoomPercent(50) }
            Button("100%") { model.setZoomPercent(100) }
                .keyboardShortcut("0", modifiers: .command)
            Button("200%") { model.setZoomPercent(200) }
        } label: {
            Text("\(model.zoomPercent)%")
                .font(.system(size: 12, weight: .medium))
                .monospacedDigit()
                .frame(minWidth: 38)
                .padding(.horizontal, 12)
                .padding(.vertical, 7)
                .contentShape(Capsule())
        }
        .menuStyle(.button)   // a borderless menu drops its label's padding
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .fixedSize()
        // Outside the menu: glass inside its label doesn't show (27.0.1).
        .floatingGlass(in: Capsule(), interactive: true)
        .help("Zoom")
    }
}

/// Live pixel dimensions of the current crop selection, shown in the bottom
/// trailing corner of the canvas while cropping. Styled to match the zoom
/// control capsule on the opposite side.
struct CropResolutionBadge: View {
    let size: CGSize

    var body: some View {
        VStack(spacing: 1) {
            Text(verbatim: "\(Int(size.width)) × \(Int(size.height)) px")
                .font(.system(size: 12, weight: .medium))
                .monospacedDigit()
            Text("Press Return to crop")
                .font(.system(size: 10))
        }
        .foregroundStyle(.secondary)
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .fixedSize()
        .floatingGlass(in: Capsule())
        .help("Crop size")
    }
}

/// A small badge shown beside the zoom control when the editing preview is
/// downscaled to save memory. Collapsed it's just an "i" button; tapping it
/// expands an explanation that the reduction is preview-only and points users
/// to Settings to disable it.
struct LowResolutionPreviewNotice: View {
    @State private var isExpanded = false

    private let diameter: CGFloat = 28

    var body: some View {
        Button {
            withAnimation(.snappy(duration: 0.22)) {
                isExpanded.toggle()
            }
        } label: {
            HStack(spacing: 7) {
                Image(systemName: "info.circle.fill")
                    .font(.system(size: 14, weight: .medium))
                    .foregroundStyle(.secondary)
                    .frame(width: diameter, height: diameter)

                if isExpanded {
                    Text("Low-res preview to save memory - exports stay full quality")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .fixedSize()
                        .padding(.trailing, 12)
                        .transition(.opacity.combined(with: .move(edge: .leading)))
                }
            }
            .frame(height: diameter)
            .fixedSize()
            .floatingGlass(in: Capsule())
        }
        .buttonStyle(.plain)
        .help("Why is this preview low resolution?")
    }
}

/// The one flat colour of the windows' chrome, shared by the editor and the Library: the toolbar,
/// the left sidebar and the right inspector, from the theme (Classic: white in light mode, the window
/// background in dark).
enum WorkspaceChrome {
    static var background: Color { Color(nsColor: nsBackground) }
    static var nsBackground: NSColor { NSColor(name: nil, dynamicProvider: color) }

    /// Nonisolated: AppKit can resolve colours off the main thread.
    nonisolated private static func color(for appearance: NSAppearance) -> NSColor {
        AppTheme.nativePalette(for: appearance).chrome.background.nsColor
    }
}

/// Window decoration only. The capture and movie renderers use their own document backgrounds.
struct AnnotationEditorWorkspaceBackground: View {
    /// When set (the fixed-size ⌃⌘V popup), shares an already-held full backdrop decode if one exists,
    /// otherwise decodes at a compact power-of-two fraction sized to these points — without waiting on
    /// `GeometryReader`, whose first layout pass can report zero.
    var compactPointSize: CGSize? = nil
    @Environment(\.backgroundDestination) private var destination
    @CurrentTheme private var theme
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var contrast

    var body: some View {
        let choice = WindowAppearanceStore.shared.background(for: destination)
        let shown = WorkspaceBackground.shown(choice.style, reduceTransparency: reduceTransparency,
                                              increaseContrast: contrast == .increased)
        let ground = theme.ground.workspace.color
        ZStack {
            switch shown {
            case .solid:
                let custom = reduceTransparency || contrast == .increased ? nil : choice.solidRGB
                Rectangle().fill(custom.map { ThemeColor.rgb($0).color } ?? ground)
                if choice.style == .solid && choice.showGrid {
                    WorkspaceGrid(solidRGB: custom)
                }
            case .wallpaper:
                WindowPicture(choice: choice, compactPointSize: compactPointSize)
            case .transparent:
                Rectangle().fill(ground.opacity(WorkspaceBackground.dimOpacity(choice.tint)))
            }
        }
        .backgroundExtensionEffect(isEnabled: shown != .transparent)
    }
}

private struct WindowPicture: View {
    let choice: BackgroundChoice
    var compactPointSize: CGSize? = nil
    private var picked: String { choice.picture }
    private var anywhere: Bool { choice.readsAnyDesktopPicture == true && picked.isEmpty }
    @Environment(\.colorScheme) private var colorScheme
    @CurrentTheme private var theme
    @State private var host = WeakWindow()
    @State private var refresh = 0
    @State private var picture: GlassPicture.Resolved?

    private func refreshIfOwn(_ note: Notification) {
        if let window = host.window, note.object as? NSWindow === window { refresh += 1 }
    }

    var body: some View {
        let ground = theme.ground.workspace
        ZStack {
            Rectangle().fill(ground.color)
            if let picture {
                WorkspaceWallpaper(url: picture.url, version: picture.version, blur: choice.wallpaperBlurRadius,
                                   ground: ground, dim: WorkspaceBackground.dimOpacity(choice.dim),
                                   compactPointSize: compactPointSize)
            }
        }
        // A detach reports nil; keep the live window, as a swapped accessor's late nil would leave the backdrop windowless.
        .onWindowChange { if let window = $0 { host.window = window }; refresh += 1 }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didChangeScreenNotification), perform: refreshIfOwn)
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification), perform: refreshIfOwn)
        .onDesktopPictureChange { refresh += 1 }
        .task(id: "\(picked)#\(anywhere)#\(colorScheme == .dark)#\(refresh)") {
            // Until the window is on a screen, which screen's picture to show isn't known (the main screen is the
            // one with keyboard focus, perhaps another display's). Only the default needs it: a picked picture never
            // waits for a screen, or the pick would be dropped until the window next changed or became key.
            let screen = host.window?.screen
            guard screen != nil || !picked.isEmpty else { return }
            let desktop = screen.flatMap { NSWorkspace.shared.desktopImageURL(for: $0) }
            let resolved = await GlassPicture.resolve(picked: picked, desktop: desktop, dark: colorScheme == .dark, anywhere: anywhere)
            if !Task.isCancelled, resolved != picture { picture = resolved }
        }
    }
}

extension EnvironmentValues {
    /// Library text over a picture or custom color needs a backing.
    @Entry var overGlassPicture = false
}

extension View {
    /// Glass: apply consistent floating window chrome across every window that has a sidebar or inspector — transparent
    /// titlebar, the window buttons measured for the pieces that line up with them and given the title
    /// pill's glass while no sidebar pane is under them (`GlassWindowButtonFrame`), and floating glass side panes via
    /// `LibraryFloatingSidebar`. On in every theme
    /// (`FloatingGlassChrome`); Reduce Transparency and Increase Contrast restore the native layout.
    func glassWindowChrome(
        window: NSWindow? = nil,
        hasSidebar: Bool,
        sidebarVisible: Bool,
        inspectorVisible: Bool,
        transparentTitlebar: Bool = true,
        metrics: Binding<GlassWindowButtonMetrics>
    ) -> some View {
        modifier(GlassWindowChromeModifier(
            hasSidebar: hasSidebar,
            sidebarVisible: sidebarVisible,
            inspectorVisible: inspectorVisible,
            transparentTitlebar: transparentTitlebar,
            metrics: metrics
        ))
    }

    /// Glass: place the Hide Sidebar toggle (`GlassPaneToggleButton`) in a floating left sidebar's top-trailing corner.
    func glassSidebarCollapseOverlay(
        enabled: Bool,
        metrics: GlassWindowButtonMetrics,
        action: @escaping () -> Void
    ) -> some View {
        overlay(alignment: .topTrailing) {
            if enabled {
                GlassPaneToggleButton(
                    title: "Hide Sidebar",
                    symbol: "sidebar.left",
                    diameter: metrics.diameter,
                    inPane: true,
                    action: action
                )
                .padding(.top, metrics.topInsideFloatingPane)
                .padding(.trailing, metrics.paneTrailingInset)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
                .ignoresSafeArea(.container, edges: .top)
            }
        }
    }

    /// Glass: the sidebar's button mirrored into a floating inspector's top-leading corner, so it moves with the
    /// inspector's edge (sd-h4t8). ⌥⌘I toggles it, as the corner button that shows a hidden inspector does.
    func glassInspectorCollapseOverlay(
        enabled: Bool,
        metrics: GlassWindowButtonMetrics,
        isDisabled: Bool = false,
        hasKeyboardShortcut: Bool = true,
        action: @escaping () -> Void
    ) -> some View {
        overlay(alignment: .topLeading) {
            if enabled {
                GlassPaneToggleButton(
                    title: "Hide Inspector",
                    symbol: "sidebar.right",
                    diameter: metrics.diameter,
                    inPane: true,
                    action: action
                )
                .disabled(isDisabled)
                .keyboardShortcut(hasKeyboardShortcut ? KeyboardShortcut("i", modifiers: [.command, .option]) : nil)
                .padding(.top, metrics.topInsideFloatingPane)
                .padding(.leading, metrics.paneTrailingInset)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                .ignoresSafeArea(.container, edges: .top)
            }
        }
    }

    /// Glass: a toggle (`GlassPaneToggleButton`) in the window's top-right corner, where the floating inspector's
    /// top-right corner would be, to bring a hidden inspector back.
    func glassInspectorToggleOverlay(
        enabled: Bool,
        isPresented: Binding<Bool>,
        metrics: GlassWindowButtonMetrics,
        hasKeyboardShortcut: Bool = false
    ) -> some View {
        overlay(alignment: .topTrailing) {
            if enabled {
                let button = GlassPaneToggleButton(
                    title: isPresented.wrappedValue ? "Hide Inspector" : "Show Inspector",
                    symbol: "sidebar.right",
                    diameter: metrics.diameter
                ) {
                    isPresented.wrappedValue.toggle()
                }
                Group {
                    if hasKeyboardShortcut {
                        button.keyboardShortcut("i", modifiers: [.command, .option])
                    } else {
                        button
                    }
                }
                .padding(.top, metrics.top)
                .padding(.trailing, LibraryFloatingSidebar.outerInset + metrics.paneTrailingInset)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
                .ignoresSafeArea(.container, edges: .top)
            }
        }
    }

    /// Glass: keep an empty toolbar inside `.inspector` so AppKit preserves the toolbar tracking separator at the
    /// floating inspector's leading edge and main toolbar actions stay clear of the pane.
    func glassInspectorToolbar(enabled: Bool) -> some View {
        modifier(GlassInspectorToolbarModifier(enabled: enabled))
    }
}

/// Neutral monochrome sidebar row with a translucent selection and hover pill, shared by Library and Settings across
/// all themes so sidebars never fall back to solid system-blue icons or highlights. Tag it inside a
/// `List(selection:)`: the list keeps native clicks, arrow keys, type-select and VoiceOver selection, and this row
/// turns off AppKit's accent pill (`NeutralListSelection`) and draws its own.
struct FloatingSidebarRow<Icon: View, Trailing: View>: View {
    let title: String
    let isSelected: Bool
    @ViewBuilder let icon: () -> Icon
    @ViewBuilder let trailing: () -> Trailing

    @Environment(\.colorScheme) private var colorScheme
    @State private var isHovering = false

    private var dark: Bool { colorScheme == .dark }

    private var ink: Color {
        isSelected ? .primary : AppTheme.glassTitleInk(dark: dark).color
    }

    private var pillFill: Color {
        if isSelected {
            return dark ? .white.opacity(0.14) : .black.opacity(0.09)
        }
        if isHovering {
            return dark ? .white.opacity(0.06) : .black.opacity(0.04)
        }
        return .clear
    }

    var body: some View {
        HStack(spacing: 6) {
            icon()
                .font(.system(size: 13, weight: isSelected ? .semibold : .regular))
                .frame(width: 16, alignment: .center)
            Text(title)
                .font(.system(size: 13, weight: isSelected ? .medium : .regular))
                .lineLimit(1)
            Spacer(minLength: 0)
            trailing()
        }
        .foregroundStyle(ink)
        .padding(.horizontal, 2)
        .frame(maxWidth: .infinity, minHeight: 28, alignment: .leading)
        .contentShape(Rectangle())
        .background(NeutralListSelection())
        .onHover { isHovering = $0 }
        .listRowBackground(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(pillFill)
                .padding(.horizontal, 8)
        )
        .listRowInsets(EdgeInsets(top: 1, leading: 2, bottom: 1, trailing: 2))
    }
}

/// Turns off the accent selection pill of the AppKit table behind the `List` this sits in, keeping its selection:
/// `FloatingSidebarRow` draws a neutral pill instead.
/// ponytail: relies on SwiftUI's macOS List being an NSTableView (true through 27); if that changes, the system
/// pill shows again under the neutral one, and keyboard selection still works.
private struct NeutralListSelection: NSViewRepresentable {
    func makeNSView(context: Context) -> Probe { Probe() }
    func updateNSView(_ view: Probe, context: Context) { view.neutralize() }

    final class Probe: NSView {
        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            neutralize()
        }

        func neutralize() {
            var view = superview
            while let current = view, !(current is NSTableView) { view = current.superview }
            if let table = view as? NSTableView, table.selectionHighlightStyle != .none {
                table.selectionHighlightStyle = .none
            }
        }
    }
}

extension FloatingSidebarRow where Icon == Image, Trailing == EmptyView {
    init(title: String, systemImage: String, isSelected: Bool) {
        self.init(title: title, isSelected: isSelected) {
            Image(systemName: systemImage)
        } trailing: {
            EmptyView()
        }
    }
}

extension FloatingSidebarRow where Icon == Image {
    init(
        title: String,
        systemImage: String,
        isSelected: Bool,
        @ViewBuilder trailing: @escaping () -> Trailing
    ) {
        self.init(title: title, isSelected: isSelected) {
            Image(systemName: systemImage)
        } trailing: {
            trailing()
        }
    }
}

/// The floating chrome's sidebar and inspector toggle, in the window title's ink, as tall as the box around the window
/// buttons (`diameter`). Floating over the picture it wears the title pill's glass, as the window buttons' capsule
/// does (sd-11go); inside an open floating pane (`inPane`) the pane's glass is its backing, so it adds none. In a
/// toolbar (`inToolbar`: Settings' Show Sidebar, the editor's and Studio's Show Inspector) its icon sits inside the
/// glass.
struct GlassPaneToggleButton: View {
    let title: String
    let symbol: String
    let diameter: CGFloat
    var inPane = false
    var inToolbar = false
    let action: () -> Void

    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let icon = Label(title, systemImage: symbol)
            .labelStyle(.iconOnly)
            .font(.system(size: max(12, diameter * 0.46), weight: .semibold))
            .foregroundStyle(AppTheme.glassTitleInk(dark: colorScheme == .dark).color)
            .frame(width: diameter, height: diameter)
        Button(action: action) {
            Group {
                if inPane {
                    icon
                } else if inToolbar {
                    // In a toolbar item a glass background lands above the icon, which then shows through the glass
                    // (sd-q6eg), so there the icon goes inside the glass view.
                    CapsuleGlassContaining(content: icon).frame(width: diameter, height: diameter)
                } else {
                    icon.background { CapsuleGlass().allowsHitTesting(false) }
                }
            }
            .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .help(title)
    }
}

/// The title pill's glass with SwiftUI content inside it, over its shade, so the content draws above the glass
/// wherever it's hosted.
struct CapsuleGlassContaining<Content: View>: NSViewRepresentable {
    let content: Content

    func makeNSView(context: Context) -> CapsuleGlassView {
        let glass = CapsuleGlassView()
        let host = NSHostingView(rootView: content)
        host.autoresizingMask = [.width, .height]
        glass.contentView?.addSubview(host)
        return glass
    }

    func updateNSView(_ glass: CapsuleGlassView, context: Context) {
        (glass.contentView?.subviews.first as? NSHostingView<Content>)?.rootView = content
    }
}

/// The editor's and Studio's toolbar Show/Hide Inspector. Under the floating chrome the toolbar shows it only while
/// the inspector is hidden (the inspector's edge has the Hide toggle), as the same toggle (`GlassPaneToggleButton`);
/// under Reduce Transparency and Increase Contrast it's the native toolbar button.
struct InspectorToolbarToggle: View {
    let isPresented: Bool
    let floatingChrome: Bool
    let diameter: CGFloat
    let action: () -> Void

    var body: some View {
        let title = isPresented ? "Hide Inspector" : "Show Inspector"
        if floatingChrome {
            GlassPaneToggleButton(title: title, symbol: "sidebar.right", diameter: diameter, inToolbar: true, action: action)
        } else {
            Button(action: action) {
                Label(title, systemImage: "sidebar.right")
                    .labelStyle(.iconOnly)
            }
            .help(title)
        }
    }
}

private struct GlassWindowChromeModifier: ViewModifier {
    let hasSidebar: Bool
    let sidebarVisible: Bool
    let inspectorVisible: Bool
    let transparentTitlebar: Bool
    @Binding var metrics: GlassWindowButtonMetrics

    @FloatingGlassChrome private var floatingChrome
    @Environment(\.colorScheme) private var colorScheme
    @State private var host = WeakWindow()
    @State private var windowID: ObjectIdentifier?
    @State private var titlebarBeforeGlass: (transparent: Bool, separator: NSTitlebarSeparatorStyle)?
    @State private var trackedWindowID: ObjectIdentifier?
    @State private var fullScreenRevision = 0

    func body(content: Content) -> some View {
        content
            .onWindowChange { window in
                host.window = window
                windowID = window.map(ObjectIdentifier.init)
            }
            .onChange(of: windowID) { _, newID in
                if newID != trackedWindowID {
                    trackedWindowID = newID
                    titlebarBeforeGlass = nil
                }
            }
            .onReceive(NotificationCenter.default.publisher(for: NSWindow.willCloseNotification)) { note in
                if let window = host.window, note.object as? NSWindow === window {
                    GlassWindowButtonFrame.detach(window)
                    restoreTitlebar(on: window)
                }
            }
            .onReceive(NotificationCenter.default.publisher(for: NSWindow.willEnterFullScreenNotification)) { note in
                if let window = host.window, note.object as? NSWindow === window {
                    _ = GlassWindowButtonFrame.update(window, shown: false)
                }
            }
            .onReceive(NotificationCenter.default.publisher(for: NSWindow.didEnterFullScreenNotification)) { note in
                if let window = host.window, note.object as? NSWindow === window {
                    fullScreenRevision += 1
                }
            }
            .onReceive(NotificationCenter.default.publisher(for: NSWindow.didExitFullScreenNotification)) { note in
                if let window = host.window, note.object as? NSWindow === window {
                    fullScreenRevision += 1
                }
            }
            .task(id: "\(floatingChrome)#\(transparentTitlebar)#\(windowID?.hashValue ?? 0)#\(fullScreenRevision)#\(hasSidebar && sidebarVisible)") {
                if let window = host.window {
                    if floatingChrome && transparentTitlebar {
                        if titlebarBeforeGlass == nil {
                            titlebarBeforeGlass = (window.titlebarAppearsTransparent, window.titlebarSeparatorStyle)
                        }
                        window.titlebarAppearsTransparent = true
                        window.titlebarSeparatorStyle = .none
                    } else {
                        restoreTitlebar(on: window)
                    }
                }
                let metricsBinding = $metrics
                // An open sidebar pane backs the window buttons; otherwise they float over the picture on glass.
                let glass = !(hasSidebar && sidebarVisible)
                for _ in 0..<10 {
                    let done = GlassWindowButtonFrame.update(host.window, shown: floatingChrome, glass: glass) { measured in
                        if measured != metricsBinding.wrappedValue { metricsBinding.wrappedValue = measured }
                    }
                    if done { break }
                    try? await Task.sleep(for: .milliseconds(200))
                    if Task.isCancelled { break }
                }
            }
            .task(id: "\(floatingChrome)#\(colorScheme)#\(sidebarVisible)#\(inspectorVisible)#\(windowID?.hashValue ?? 0)") {
                for _ in 0..<10 {
                    let done = LibraryFloatingSidebar.update(
                        host.window,
                        floating: floatingChrome,
                        hasSidebar: hasSidebar,
                        sidebarVisible: sidebarVisible,
                        inspectorVisible: inspectorVisible
                    )
                    if done { break }
                    try? await Task.sleep(for: .milliseconds(200))
                    if Task.isCancelled { break }
                }
            }
    }

    private func restoreTitlebar(on window: NSWindow) {
        guard let previous = titlebarBeforeGlass else { return }
        window.titlebarAppearsTransparent = previous.transparent
        window.titlebarSeparatorStyle = previous.separator
        titlebarBeforeGlass = nil
    }
}

private struct GlassInspectorToolbarModifier: ViewModifier {
    let enabled: Bool

    @ViewBuilder
    func body(content: Content) -> some View {
        if enabled {
            content.toolbar {
                ToolbarSpacer(.flexible)
            }
        } else {
            content
        }
    }
}

/// The chosen photo at one screen-aware capped size (`WorkspaceBackground.decodeSize`), decoded and cached by
/// the wallpaper thumbnails' cache, so windows on the same photo share it.
private struct WorkspaceWallpaper: View {
    let url: URL
    /// Glass's `GlassPicture.version(of:)`: a file replaced at the same path is drawn again.
    var version = ""
    /// In points; 0 draws the photo sharp.
    let blur: CGFloat
    /// The Dim: the theme's workspace ground at this opacity, over the photo.
    let ground: ThemeColor
    let dim: Double
    var compactPointSize: CGSize? = nil
    private var blurred: Bool { blur >= 8 }

    @Environment(\.displayScale) private var displayScale
    @State private var cap = WorkspaceBackground.currentBackdropCap()
    @State private var image: CGImage?
    /// Where `image`'s bytes live: a sharp backdrop is shown straight from it, so Core Animation keeps no copy.
    @State private var surface: PurgeableIOSurface?
    /// Another window's lease keeps the shared cache alive, so this view holds the one decode it shows:
    /// one it has left stays decoded only for as long as another view still shows it.
    @State private var hold: BoundedCGImageCache.Hold?
    @State private var cacheLease: BoundedCGImageCache.Lease?

    var body: some View {
        let compactBounds: CGSize? = compactPointSize.map {
            CGSize(width: $0.width * displayScale, height: $0.height * displayScale)
        }
        let compactTag = compactBounds.map { "\(Int($0.width.rounded()))x\(Int($0.height.rounded()))" } ?? ""
        GeometryReader { proxy in
            Group {
                if blur == 0, let surface, surface.isDisplayable {
                    // The layer view lays the Dim over the photo itself; see `IOSurfaceLayerView.dimming`.
                    IOSurfaceLayerView(surface: surface, gravity: .resizeAspectFill,
                                       dimming: .init(color: ground.nsColor, opacity: dim))
                        .frame(width: proxy.size.width, height: proxy.size.height)
                        .clipped()
                } else if let image {
                    // SwiftUI's blur needs its own rendering of the image; a blurred decode is a quarter the size.
                    // Keep `surface` counted as visible while shown (e.g. `0 < blur < 8` shares the sharp surface).
                    Image(decorative: image, scale: 1)
                        .resizable()
                        .scaledToFill()
                        .frame(width: proxy.size.width, height: proxy.size.height)
                        .clipped()
                        .blur(radius: blur, opaque: true)
                        .overlay(ground.color.opacity(dim))
                        .background {
                            if let surface {
                                IOSurfaceLayerView(surface: surface, drawsContents: false)
                            }
                        }
                } else {
                    Color.clear
                }
            }
        }
        // Normal windows leave size out of the task id, so a live resize decodes nothing;
        // fixed-size popups pass their known point size straight in, avoiding any zero-size first pass.
        .task(id: "\(url.path)#\(version)#\(cap)#\(blurred)#\(compactTag)") {
            await load(cap: cap, compactBounds: compactBounds)
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didChangeScreenParametersNotification)) { _ in
            let updated = WorkspaceBackground.currentBackdropCap()
            if updated != cap { cap = updated }
        }
        .onAppear {
            cacheLease = AnnotationWallpaperPreviewCache.beginUse()
            let updated = WorkspaceBackground.currentBackdropCap()
            if updated != cap { cap = updated }
        }
        .onDisappear {
            hold = nil
            cacheLease = nil
            image = nil
            surface = nil
        }
    }

    /// Keeps the last image up until the next one is ready, so a new photo
    /// never flashes the grey.
    private func load(cap: Int, compactBounds: CGSize?) async {
        if cacheLease == nil { cacheLease = AnnotationWallpaperPreviewCache.beginUse() }
        let url = url
        let size = await Task.detached(priority: .utility) { WorkspaceBackground.pixelSize(of: url) }.value
        guard !Task.isCancelled else { return }
        guard let size else {
            hold = nil
            image = nil
            surface = nil
            return
        }
        let decodeSize = WorkspaceBackground.decodeSize(image: size, cap: cap, blurred: blurred)
        let compactSize: CGFloat? = compactBounds.map { bounds in
            CGFloat(WorkspaceBackground.compactDecodeSize(image: size, bounds: bounds, cap: cap, blurred: blurred))
        }
        let loaded = await AnnotationWallpaperPreviewCache.shared.heldImage(
            for: url,
            maxPixelSize: CGFloat(decodeSize),
            compactMaxPixelSize: compactSize
        )
        // A cancelled load lets its hold go here, so a decode that reached the cache just before the cancel
        // leaves it again unless a view shows it.
        guard !Task.isCancelled else { return }
        // The file reads (its size did), so a nil decode is passing, such as the shared cache emptied mid-decode;
        // keep the last good image rather than latching blank, since nothing retries until the url or cap changes.
        guard let loaded else { return }
        image = loaded.image
        surface = loaded.surface
        hold = loaded.hold
    }
}

extension View {
    /// The floating glass under text drawn straight on the workspace, shown only while a wallpaper, transparency or
    /// custom color may be behind it. Also shapes empty-state action buttons as capsules.
    func workspaceTextPlate() -> some View { modifier(WorkspaceTextPlate()) }
}

private struct WorkspaceTextPlate: ViewModifier {
    @Environment(\.backgroundDestination) private var destination
    @FloatingGlassChrome private var floatingChrome

    @ViewBuilder
    func body(content: Content) -> some View {
        let shaped = content.buttonBorderShape(.capsule)
        if floatingChrome, WindowAppearanceStore.shared.background(for: destination).needsTextBacking {
            // Drawn past the text without padding or fixedSize, so the page's
            // layout stays as it is. A padded, fixedSize plate crashed AppKit
            // (an update-constraints loop) when a search emptied the Library
            // on 27.0.1; the size change is the inferred cause.
            shaped
                .frame(maxWidth: 520)
                .background {
                    Color.clear
                        .floatingGlass(in: RoundedRectangle(cornerRadius: DS.Radius.card, style: .continuous))
                        .padding(-DS.Space.xl)
                }
        } else {
            shaped
        }
    }
}

/// 18 pt hairline grid with a major line every 5 cells (90 pt), offset by 9 pt.
private struct WorkspaceGrid: View {
    var solidRGB: UInt32?
    @Environment(\.displayScale) private var displayScale
    private let spacing: CGFloat = 18
    private let majorEvery = 5

    var body: some View {
        let scale = max(displayScale, 1)
        let pixel = 1 / scale
        let halfPixel = pixel / 2
        let ink: Color = solidRGB.map { rgb in
            let brightness = 0.2126 * Double(rgb >> 16 & 255) + 0.7152 * Double(rgb >> 8 & 255) + 0.0722 * Double(rgb & 255)
            return brightness < 128 ? .white : .black
        } ?? .secondary
        Canvas { context, size in
            var minor = Path()
            var major = Path()
            let offset = spacing / 2

            var column = 0
            var x = offset
            while x <= size.width {
                let snapped = (x * scale).rounded() / scale + halfPixel
                let start = CGPoint(x: snapped, y: 0)
                let end = CGPoint(x: snapped, y: size.height)
                if column.isMultiple(of: majorEvery) {
                    major.move(to: start)
                    major.addLine(to: end)
                } else {
                    minor.move(to: start)
                    minor.addLine(to: end)
                }
                column += 1
                x += spacing
            }

            var row = 0
            var y = offset
            while y <= size.height {
                let snapped = (y * scale).rounded() / scale + halfPixel
                let start = CGPoint(x: 0, y: snapped)
                let end = CGPoint(x: size.width, y: snapped)
                if row.isMultiple(of: majorEvery) {
                    major.move(to: start)
                    major.addLine(to: end)
                } else {
                    minor.move(to: start)
                    minor.addLine(to: end)
                }
                row += 1
                y += spacing
            }

            context.stroke(minor, with: .color(ink.opacity(0.06)), lineWidth: pixel)
            context.stroke(major, with: .color(ink.opacity(0.13)), lineWidth: pixel)
        }
        .allowsHitTesting(false)
    }
}

// Built by check-glass-chrome.sh with today's sources (sd-11go): the floating chrome's height, the box around macOS's
// window buttons and its glass, and the pane toggles with and without glass, in never-shown windows. Prints each
// check and exits 1 if any fails. Usage: check-glass-chrome <output folder>
import AppKit
import SwiftUI

@main enum GlassChromeCheck {
    static var failures = 0

    static func expect(_ ok: Bool, _ what: String) {
        print((ok ? "ok    " : "FAIL  ") + what)
        if !ok { failures += 1 }
    }

    static func main() {
        let out = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
        geometry()
        toggles(out: out)
        hosts()
        libraryCardTheme(out: out)
        bareCardFallback(out: out)
        print(failures == 0 ? "Glass chrome check passed" : "Glass chrome check FAILED: \(failures)")
        exit(failures == 0 ? 0 : 1)
    }

    /// A window with a unified toolbar, as the Library, Settings, the editor and Studio have; never shown.
    static func makeWindow(width: CGFloat = 1180, content: NSView = NSView()) -> NSWindow {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: width, height: 760),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.toolbar = NSToolbar(identifier: "GlassChromeCheck")
        window.toolbarStyle = .unified
        window.titleVisibility = .hidden
        window.contentView = content
        window.layoutIfNeeded()
        return window
    }

    static func spin() { RunLoop.main.run(until: Date().addingTimeInterval(0.3)) }

    /// Every glass view under `view` that would draw (not hidden, itself or above).
    static func shownGlass(in view: NSView) -> [NSGlassEffectView] {
        var found: [NSGlassEffectView] = []
        func walk(_ view: NSView) {
            guard !view.isHidden else { return }
            if let glass = view as? NSGlassEffectView { found.append(glass) }
            view.subviews.forEach(walk)
        }
        walk(view)
        return found
    }

    /// The 34 pt box around macOS's own buttons, measured in a real window, and its capsule per state.
    static func geometry() {
        let fallback = GlassWindowButtonMetrics.fallback
        expect(GlassWindowButtonMetrics.height == 34, "the floating chrome is 34 pt tall")
        expect(fallback.diameter == 34 && fallback.centerY == 26, "the first frame's box is 34 pt, centered on y 26")
        for width: CGFloat in [620, 1180, 2400] {
            let window = makeWindow(width: width)
            var measured: GlassWindowButtonMetrics?
            let placed = GlassWindowButtonFrame.update(window, shown: true, glass: true) { measured = $0 }
            spin()
            guard placed, let measured, let frame = window.contentView?.superview,
                  let close = window.standardWindowButton(.closeButton) else {
                expect(false, "\(Int(width)) pt window: the box was placed and measured")
                continue
            }
            let rect = close.convert(close.bounds, to: frame)
            let closeCenter = frame.isFlipped ? rect.midY : frame.bounds.height - rect.midY
            expect(measured.diameter == 34, "\(Int(width)) pt window: the box is 34 pt tall (\(measured.diameter))")
            expect(abs(measured.centerY - closeCenter) <= 0.5,
                   "\(Int(width)) pt window: centered on the close button (\(measured.centerY) vs \(closeCenter))")
            let box = frame.subviews.compactMap { $0 as? WindowButtonFrameView }
            expect(box.count == 1, "\(Int(width)) pt window: one box")
            expect(box.first.map { shownGlass(in: $0).count } == 1, "\(Int(width)) pt window: floating, it shows a glass capsule")
            _ = GlassWindowButtonFrame.update(window, shown: true, glass: false)
            expect(box.first.map { shownGlass(in: $0).isEmpty } == true, "\(Int(width)) pt window: in the sidebar pane, no capsule")
            expect(box.first?.hitTest(NSPoint(x: 5, y: 5)) == nil, "\(Int(width)) pt window: the box takes no clicks")
            GlassWindowButtonFrame.detach(window)
            window.close()
        }
    }

    /// A toggle in a never-shown window: whether it shows glass, and its size.
    static func host(_ view: some View, scheme: ColorScheme = .light) -> (glass: Int, size: NSSize) {
        let hosting = NSHostingView(rootView: AnyView(view.environment(\.colorScheme, scheme)))
        hosting.frame = NSRect(x: 0, y: 0, width: 300, height: 200)
        let window = makeWindow(content: hosting)
        hosting.layoutSubtreeIfNeeded()
        spin()
        defer { window.close() }
        // SwiftUI's own size: a hosting view's fittingSize in a toolbar window adds the window's safe area.
        let size = NSHostingController(rootView: AnyView(view)).sizeThatFits(in: NSSize(width: 1000, height: 1000))
        return (shownGlass(in: hosting).count, size)
    }

    /// The toggles over the picture wear the title pill's glass; inside a pane they have none, and on a uniform
    /// background nothing but the icon is drawn (no disc, ring or shadow).
    static func toggles(out: URL) {
        let control = host(CapsuleGlass().frame(width: 80, height: 34))
        expect(control.glass == 1, "control: the title pill's glass (CapsuleGlass) is found when hosted")
        expect(LibraryFloatingSidebar.cornerRadius == 11, "floating glass panes use an 11 pt corner radius (\(LibraryFloatingSidebar.cornerRadius))")
        let capsule = CapsuleGlassView(frame: NSRect(x: 0, y: 0, width: 80, height: 34))
        let window = makeWindow(content: capsule)
        for appearance in [NSAppearance.Name.aqua, .darkAqua, .aqua] {
            window.appearance = NSAppearance(named: appearance)
            spin()
            capsule.contentView?.displayIfNeeded()
            let shade = capsule.contentView?.layer?.backgroundColor
            let expected = appearance == .darkAqua ? NSColor.black.withAlphaComponent(0.35) : .clear
            expect(capsule.tintColor == nil && shade == expected.cgColor,
                   "\(appearance.rawValue): the capsule applies the sidebar shade inside untinted glass")
        }
        window.close()
        for scheme in [ColorScheme.light, .dark] {
            let name = scheme == .dark ? "dark" : "light"
            let floating = host(GlassPaneToggleButton(title: "Show Sidebar", symbol: "sidebar.left", diameter: 34) {}, scheme: scheme)
            expect(floating.glass == 1, "\(name): a floating toggle wears glass")
            expect(floating.size == NSSize(width: 34, height: 34), "\(name): a floating toggle is 34 x 34 pt (\(floating.size))")
            let inPane = host(GlassPaneToggleButton(title: "Hide Sidebar", symbol: "sidebar.left", diameter: 34, inPane: true) {}, scheme: scheme)
            expect(inPane.glass == 0, "\(name): a toggle in a pane wears no glass of its own")
            expect(inPane.size == NSSize(width: 34, height: 34), "\(name): a toggle in a pane is 34 x 34 pt (\(inPane.size))")
            bareRender(scheme: scheme, out: out)
            toolbarIcon(scheme: scheme, out: out)
        }
    }

    /// In a toolbar item a glass background lands above the icon, which then shows through the glass (sd-q6eg), so a
    /// toolbar toggle draws its icon inside its glass view (`contentView`). Rendered alone on a clear background, that
    /// content must hold the icon's ink. The control, a toggle with the glass as its background, has none inside its
    /// glass and must fail.
    static func toolbarIcon(scheme: ColorScheme, out: URL) {
        let name = scheme == .dark ? "dark" : "light"
        func inkInsideGlass(_ view: some View, file: String) -> Int {
            let hosting = NSHostingView(rootView: AnyView(view.environment(\.colorScheme, scheme)))
            hosting.frame = NSRect(x: 0, y: 0, width: 300, height: 200)
            let window = makeWindow(content: hosting)
            hosting.layoutSubtreeIfNeeded()
            spin()
            defer { window.close() }
            guard let glass = shownGlass(in: hosting).first, let content = glass.contentView,
                  content.bounds.width > 0, let rep = content.bitmapImageRepForCachingDisplay(in: content.bounds) else { return 0 }
            content.cacheDisplay(in: content.bounds, to: rep)
            try? rep.representation(using: .png, properties: [:])?.write(to: out.appending(path: file))
            var ink = 0
            for y in 0..<rep.pixelsHigh {
                // The shared shade also occupies the control's content view. Only count ink above it.
                for x in 0..<rep.pixelsWide where (rep.colorAt(x: x, y: y)?.alphaComponent ?? 0) > 0.45 { ink += 1 }
            }
            return ink
        }
        let toolbar = inkInsideGlass(GlassPaneToggleButton(title: "Show Inspector", symbol: "sidebar.right", diameter: 34,
                                                           inToolbar: true) {}, file: "toolbar-toggle-\(name).png")
        let background = inkInsideGlass(GlassPaneToggleButton(title: "Show Inspector", symbol: "sidebar.right", diameter: 34) {},
                                        file: "control-background-glass-\(name).png")
        expect(toolbar > 50, "\(name): a toolbar toggle draws its icon inside its glass, above it (\(toolbar) px of ink)")
        expect(background == 0, "\(name): control: background glass contains no icon (\(background) px)")
    }

    /// The in-pane toggle on a uniform grey at 2x: every pixel more than 14 pt from its center is the grey. A control
    /// with a faint disc behind the same toggle must fail that, or the check would see nothing.
    static func bareRender(scheme: ColorScheme, out: URL) {
        let name = scheme == .dark ? "dark" : "light"
        let toggle = GlassPaneToggleButton(title: "Hide Sidebar", symbol: "sidebar.left", diameter: 34, inPane: true) {}
        guard let real = render(toggle, scheme: scheme, file: "in-pane-toggle-\(name)-2x.png", out: out),
              let disc = render(toggle.background(Circle().fill(.black.opacity(0.06))), scheme: scheme,
                                file: "control-disc-\(name)-2x.png", out: out) else {
            expect(false, "\(name): the in-pane toggle renders")
            return
        }
        expect(real.size == 68, "\(name): the in-pane toggle renders 68 x 68 px at 2x (\(real.size))")
        expect(real.inked > 50, "\(name): its icon is drawn (\(real.inked) px)")
        expect(real.off == 0, "\(name): nothing is drawn more than 14 pt from its center: no disc, ring or shadow (\(real.off) px)")
        expect(disc.off > 0, "\(name): control: a faint disc behind it is caught (\(disc.off) px)")
    }

    /// Renders `view` on a uniform grey at 2x and counts the pixels that differ from the grey more than 14 pt from the
    /// center (`off`) and within it (`inked`).
    static func render(_ view: some View, scheme: ColorScheme, file: String, out: URL) -> (size: Int, off: Int, inked: Int)? {
        let grey = Color(.sRGB, red: 0.5, green: 0.5, blue: 0.5)
        let renderer = ImageRenderer(content: view.background(grey).environment(\.colorScheme, scheme))
        renderer.scale = 2
        var image: CGImage?
        NSAppearance(named: scheme == .dark ? .darkAqua : .aqua)!.performAsCurrentDrawingAppearance { image = renderer.cgImage }
        guard let image else { return nil }
        let width = image.width, height = image.height
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        let flags = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        let context = CGContext(data: &pixels, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                                space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: flags)!
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        try? NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])?.write(to: out.appending(path: file))
        let reference = Array(pixels[0..<4])
        var off = 0, inked = 0
        let cx = Double(width) / 2, cy = Double(height) / 2
        for y in 0..<height {
            for x in 0..<width {
                let i = (y * width + x) * 4
                let same = zip(pixels[i..<i + 4], reference).allSatisfy { abs(Int($0) - Int($1)) <= 1 }
                if hypot(Double(x) + 0.5 - cx, Double(y) + 0.5 - cy) > 28 { if !same { off += 1 } } else if !same { inked += 1 }
            }
        }
        return (width == height ? width : -1, off, inked)
    }

    /// The shared Show and Hide controls every host uses (check-glass-chrome.sh holds each host to them).
    static func hosts() {
        let metrics = GlassWindowButtonMetrics.fallback
        let pane = Color.clear.frame(width: 300, height: 200)
        expect(host(pane.glassSidebarCollapseOverlay(enabled: true, metrics: metrics) {}).glass == 0,
               "Hide Sidebar, in the sidebar pane (Library, Settings): no glass of its own")
        expect(host(pane.glassInspectorCollapseOverlay(enabled: true, metrics: metrics) {}).glass == 0,
               "Hide Inspector, on the inspector pane (Library, editor, Studio): no glass of its own")
        expect(host(pane.glassInspectorToggleOverlay(enabled: true, isPresented: .constant(false), metrics: metrics)).glass == 1,
               "Show Inspector, in the Library's corner: glass")
        expect(host(InspectorToolbarToggle(isPresented: false, floatingChrome: true, diameter: 34) {}).glass == 1,
               "Show Inspector, in the editor's and Studio's toolbar: the shared toggle, with glass")
        expect(host(InspectorToolbarToggle(isPresented: false, floatingChrome: false, diameter: 34) {}).glass == 0,
               "Show Inspector under Reduce Transparency or Increase Contrast: the native button, no glass")
        // A borderless menu drops its label's padding, which squashed the pill to 15 pt.
        let zoom = host(AnnotationZoomControl(model: AnnotationEditorModel())).size
        expect(zoom.width >= 60 && zoom.height >= 28, "the editor's zoom readout: a pill with room around its text (\(zoom))")
    }

    private struct CardEntry: Identifiable { let id = "card-1" }

    private struct CollectionCardProbe: View {
        let onTheme: (AppTheme) -> Void
        @CurrentTheme private var theme

        var body: some View {
            let _ = onTheme(theme)
            LibraryGridCard(marks: LibraryCardMarks(cloud: nil, upload: nil, tall: false), cloudAction: {}) {
                Color(red: 0.35, green: 0.55, blue: 0.75)
            } caption: {
                LibraryGridCaption(date: Date(timeIntervalSinceReferenceDate: 816_000_000), saveAction: {}) { Text("Card") }
            }
            .modifier(LibraryCardSurface(layout: .grid, selected: false, hovering: false))
        }
    }

    /// B1: Library cards live in separate NSCollectionViewItem hosting views that do not inherit custom SwiftUI
    /// environment values from the window root. Host a real CaptureLibraryCollection under `.windowAppearance(.app)`
    /// with Chip selected in WindowAppearanceStore (while the legacy appTheme keys still say Classic) and assert the
    /// cell reads and draws Chip's square card, follows live switches to Glass, and reflects Command Palette try-ons.
    static func libraryCardTheme(out: URL) {
        let store = WindowAppearanceStore.shared
        let saved = store.preferences
        defer { store.preferences = saved }

        // Deliberately leave legacy keys on Classic so falling back to them fails this check.
        UserDefaults.standard.set(AppTheme.classicLight.id, forKey: AppTheme.lightKey)
        UserDefaults.standard.set(AppTheme.classicDark.id, forKey: AppTheme.darkKey)

        var prefs = AppearancePreferences()
        prefs.app.theme.mode = .light
        prefs.app.theme.lightID = AppTheme.chipLight.id
        store.preferences = prefs

        var observedTheme: AppTheme?
        let collectionView = CaptureLibraryCollection(
            items: [CardEntry()],
            revision: 1,
            layout: .grid,
            cardWidth: 220,
            selection: .constant([]),
            isBusy: false,
            cell: { _, _, _ in
                AnyView(CollectionCardProbe { observedTheme = $0 })
            },
            menu: { _ in [] },
            onAction: { _ in }
        )
        .windowAppearance(.app)
        .frame(width: 400, height: 320)

        let hosting = NSHostingView(rootView: AnyView(collectionView))
        hosting.frame = NSRect(x: 0, y: 0, width: 400, height: 320)
        let window = makeWindow(width: 400, content: hosting)
        defer { window.close() }
        hosting.layoutSubtreeIfNeeded()
        spin()

        func firstCollection(in view: NSView) -> NSCollectionView? {
            if let cv = view as? NSCollectionView { return cv }
            for sub in view.subviews { if let found = firstCollection(in: sub) { return found } }
            return nil
        }

        expect(observedTheme == .chipLight && observedTheme?.card.recipe.flatEdge != nil && observedTheme?.card.radius == 0,
               "Library collection cell reads Chip Light from WindowAppearanceStore (saw \(observedTheme?.id ?? "nil"))")

        func topLeftCornerAlpha(of cellView: NSView, file: String) -> CGFloat? {
            cellView.layoutSubtreeIfNeeded()
            guard cellView.bounds.width > 20, cellView.bounds.height > 20,
                  let rep = cellView.bitmapImageRepForCachingDisplay(in: cellView.bounds) else { return nil }
            cellView.cacheDisplay(in: cellView.bounds, to: rep)
            try? rep.representation(using: .png, properties: [:])?.write(to: out.appending(path: file))
            return rep.colorAt(x: 1, y: 1)?.alphaComponent
        }

        if let cv = firstCollection(in: hosting), let cell = cv.item(at: IndexPath(item: 0, section: 0))?.view {
            let chipCorner = topLeftCornerAlpha(of: cell, file: "library-card-chip.png")
            expect((chipCorner ?? 0) > 0.9,
                   "Chip card draws opaque square corner at (1, 1) (alpha \(chipCorner ?? -1))")

            // Control: switch App Windows to Classic Light without recreating the collection; corner becomes rounded.
            store.preferences.app.theme.lightID = AppTheme.classicLight.id
            hosting.layoutSubtreeIfNeeded()
            spin()
            let classicCorner = topLeftCornerAlpha(of: cell, file: "library-card-classic.png")
            expect(observedTheme == .classicLight,
                   "Library collection cell updates live to Classic Light (saw \(observedTheme?.id ?? "nil"))")
            expect((classicCorner ?? 1) < 0.5,
                   "control: Classic card rounds corner at (1, 1) (alpha \(classicCorner ?? -1))")

            // Switch to Glass Light without recreating the collection.
            store.preferences.app.theme.lightID = AppTheme.glassLight.id
            hosting.layoutSubtreeIfNeeded()
            spin()
            expect(observedTheme == .glassLight && observedTheme?.card.recipe.frost != nil,
                   "Library collection cell updates live to Glass Light (saw \(observedTheme?.id ?? "nil"))")

            // Command Palette try-on reaches the collection cell and clears cleanly.
            let slot = ThemeTryOn.Slot(destination: .app, dark: false)
            ThemeTryOn.show(AppTheme.chipLight.id, in: slot)
            hosting.layoutSubtreeIfNeeded()
            spin()
            expect(observedTheme == .chipLight,
                   "Library collection cell reflects Command Palette try-on (saw \(observedTheme?.id ?? "nil"))")
            ThemeTryOn.show(nil, in: slot)
            hosting.layoutSubtreeIfNeeded()
            spin()
            expect(observedTheme == .glassLight,
                   "Library collection cell restores saved theme after try-on clears (saw \(observedTheme?.id ?? "nil"))")
        } else {
            expect(false, "Library collection created its cell item")
        }
    }

    /// B1 fallback: host `CollectionCardProbe` in a bare `NSHostingView` with no `.windowAppearance` and no
    /// `NSViewRepresentable` above it so `appearanceThemeID` is nil and `CurrentTheme`'s fallback runs on every macOS.
    static func bareCardFallback(out: URL) {
        let store = WindowAppearanceStore.shared
        let saved = store.preferences
        defer { store.preferences = saved }

        // Legacy keys stay Classic so the pre-fix @AppStorage fallback fails this check on any macOS.
        UserDefaults.standard.set(AppTheme.classicLight.id, forKey: AppTheme.lightKey)
        UserDefaults.standard.set(AppTheme.classicDark.id, forKey: AppTheme.darkKey)

        var prefs = AppearancePreferences()
        prefs.app.theme.mode = .light
        prefs.app.theme.lightID = AppTheme.chipLight.id
        store.preferences = prefs

        var observedTheme: AppTheme?
        let card = CollectionCardProbe { observedTheme = $0 }
            .frame(width: 220, height: 180)
        let hosting = NSHostingView(rootView: AnyView(card))
        hosting.frame = NSRect(x: 0, y: 0, width: 220, height: 180)
        let container = NSView(frame: NSRect(x: 0, y: 0, width: 300, height: 300))
        container.addSubview(hosting)
        let window = makeWindow(width: 300, content: container)
        defer { window.close() }
        hosting.layoutSubtreeIfNeeded()
        spin()

        func topLeftCornerAlpha(file: String) -> CGFloat? {
            hosting.layoutSubtreeIfNeeded()
            guard hosting.bounds.width > 20, hosting.bounds.height > 20,
                  let rep = hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds) else { return nil }
            hosting.cacheDisplay(in: hosting.bounds, to: rep)
            try? rep.representation(using: .png, properties: [:])?.write(to: out.appending(path: file))
            return rep.colorAt(x: 1, y: 1)?.alphaComponent
        }

        expect(observedTheme == .chipLight && observedTheme?.card.recipe.flatEdge != nil && observedTheme?.card.radius == 0,
               "bare NSHostingView fallback reads Chip Light from WindowAppearanceStore (saw \(observedTheme?.id ?? "nil"))")
        let chipCorner = topLeftCornerAlpha(file: "bare-card-chip.png")
        expect((chipCorner ?? 0) > 0.9,
               "bare NSHostingView fallback draws Chip's opaque square corner at (1, 1) (alpha \(chipCorner ?? -1))")

        // Live switch to Classic Light rounds the corner; try-on reaches the bare root too.
        store.preferences.app.theme.lightID = AppTheme.classicLight.id
        hosting.layoutSubtreeIfNeeded()
        spin()
        let classicCorner = topLeftCornerAlpha(file: "bare-card-classic.png")
        expect(observedTheme == .classicLight,
               "bare NSHostingView fallback updates live to Classic Light (saw \(observedTheme?.id ?? "nil"))")
        expect((classicCorner ?? 1) < 0.5,
               "bare NSHostingView control: Classic card rounds corner at (1, 1) (alpha \(classicCorner ?? -1))")

        let slot = ThemeTryOn.Slot(destination: .app, dark: false)
        ThemeTryOn.show(AppTheme.glassLight.id, in: slot)
        hosting.layoutSubtreeIfNeeded()
        spin()
        expect(observedTheme == .glassLight && observedTheme?.card.recipe.frost != nil,
               "bare NSHostingView fallback reflects Command Palette try-on (saw \(observedTheme?.id ?? "nil"))")
        ThemeTryOn.show(nil, in: slot)
        hosting.layoutSubtreeIfNeeded()
        spin()
        expect(observedTheme == .classicLight,
               "bare NSHostingView fallback restores saved theme after try-on clears (saw \(observedTheme?.id ?? "nil"))")
    }
}

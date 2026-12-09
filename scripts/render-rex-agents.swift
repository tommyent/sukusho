// Send to Rex's list drawn to PNGs, light and dark, with made-up agents, for looking at what it draws without running
// the app or asking Rex, and the end of the editor's toolbar with its Send to Rex button. Compiled with the app's sources
// by scripts/render-rex-agents.sh. Each is drawn in a window kept off every display (it stops if one touches a display),
// at the Mac's own scale. The popover's own material isn't there, and the toolbar's buttons are greyed as in an app
// that isn't in front: AppKit dims them while this process isn't the active app, which it never becomes.

import AppKit
import SwiftUI

@main
struct RenderRexAgents {
    /// Kept off every display, and never focusing the field: see render-command-palette.swift.
    final class OffscreenWindow: NSWindow {
        override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect { frameRect }
        override func makeFirstResponder(_ responder: NSResponder?) -> Bool {
            if responder is NSText || responder is NSTextField { return false }
            return super.makeFirstResponder(responder)
        }
    }

    /// A titled window that stays where it was put: AppKit moves one onto the display when its toolbar is laid out.
    final class PinnedOffscreenWindow: NSWindow {
        static let origin = NSPoint(x: -30000, y: -30000)
        override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect { frameRect }
        override func setFrame(_ frameRect: NSRect, display flag: Bool) {
            super.setFrame(NSRect(origin: Self.origin, size: frameRect.size), display: flag)
        }
        override func setFrameOrigin(_ point: NSPoint) { super.setFrameOrigin(Self.origin) }
        override func setFrameTopLeftPoint(_ point: NSPoint) { super.setFrameOrigin(Self.origin) }
        override func center() {}
        // Drawn as the window in front, as the owner sees an editor they work in; it never takes the keyboard.
        override var isKeyWindow: Bool { true }
        override var isMainWindow: Bool { true }
    }

    /// Stops before anything this process shows could reach a display (and the person using this Mac).
    static func abortIfOnDisplay(_ step: String) {
        var count: UInt32 = 0
        CGGetActiveDisplayList(0, nil, &count)
        var displays = [CGDirectDisplayID](repeating: 0, count: Int(count))
        CGGetActiveDisplayList(count, &displays, &count)
        let screens = displays.map(CGDisplayBounds)
        let list = CGWindowListCopyWindowInfo([.optionAll], kCGNullWindowID) as? [[String: Any]] ?? []
        for info in list where (info[kCGWindowOwnerPID as String] as? Int32) == getpid() {
            guard let b = info[kCGWindowBounds as String] as? [String: CGFloat] else { continue }
            let frame = CGRect(x: b["X"] ?? 0, y: b["Y"] ?? 0, width: b["Width"] ?? 0, height: b["Height"] ?? 0)
            if frame.width > 0, screens.contains(where: { $0.intersects(frame) }) {
                print("ABORT: a window touched a display at \(step): \(frame)")
                exit(5)
            }
        }
    }

    @MainActor static func png<Content: View>(_ content: Content, dark: Bool) -> Data? {
        let host = NSHostingView(rootView: content)
        host.sizingOptions = [.intrinsicContentSize]
        let size = host.fittingSize
        let window = OffscreenWindow(contentRect: NSRect(x: -30000, y: -30000, width: size.width, height: size.height),
                                     styleMask: [.borderless], backing: .buffered, defer: true)
        window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        window.ignoresMouseEvents = true
        window.hasShadow = false
        window.contentView = host
        window.orderBack(nil)
        abortIfOnDisplay("order in")
        for _ in 0 ..< 8 {
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
            abortIfOnDisplay("layout")
        }
        host.layoutSubtreeIfNeeded()
        let bounds = host.bounds
        guard let rep = host.bitmapImageRepForCachingDisplay(in: bounds) else { return nil }
        host.cacheDisplay(in: bounds, to: rep)
        window.orderOut(nil)
        return rep.representation(using: .png, properties: [:])
    }

    /// The editor's toolbar as the editor builds it with its inspector closed: the title item (320 pt), then Upload
    /// (or "Link Copied" after an upload), Send to Rex and the inspector's toggle, in a real toolbar of a titled
    /// window `width` wide, kept off every display and drawn with the window's frame. Also says how many toolbar
    /// items AppKit put in the overflow (») menu. The floating chrome's box around the window buttons isn't drawn.
    /// Also, as the editor's button does: whether Send to Rex is on screen, and which list a click on it opens (the
    /// one under the button, or under the toolbar's end); with it in the overflow menu, that menu's item is chosen.
    @MainActor static func toolbar(width: CGFloat, icon: NSImage?, uploadTitle: String, dark: Bool)
        -> (png: Data?, overflowed: Int, rex: String) {
        let place = RexAnchor()
        var opened = "nothing"
        let content = Color(nsColor: .windowBackgroundColor)
            .frame(width: width, height: 20)
            .toolbar(removing: .title)
            .toolbar {
                ToolbarItem(placement: .navigation) {
                    AnnotationEditorTitle(title: "Sukusho Dev: Library", status: "Saved", customName: nil,
                                          defaultName: "Sukusho Dev: Library", onRename: nil)
                }
                .sharedBackgroundVisibility(.hidden)
                ToolbarSpacer(.flexible, placement: .primaryAction)
                ToolbarItemGroup(placement: .primaryAction) {
                    Button {} label: {
                        Label(uploadTitle, systemImage: uploadTitle == "Upload" ? "icloud.and.arrow.up" : "checkmark.icloud")
                            .labelStyle(.titleAndIcon)
                            .padding(.horizontal, 6)
                    }
                    .tint(.accentColor)
                    Button {
                        opened = place.isOnScreen ? "the list under the button" : "the list under the toolbar's end"
                    } label: {
                        RexToolbarLabel(icon: icon)
                            .background(RexAnchorProbe(anchor: place))
                    }
                    .help("Send to Rex")
                    InspectorToolbarToggle(isPresented: false, floatingChrome: true,
                                           diameter: GlassWindowButtonMetrics.height) {}
                }
                .sharedBackgroundVisibility(.hidden)
            }
            // The editor in front, as the owner works in it: this process is never the active app.
            .environment(\.controlActiveState, .key)
        let host = NSHostingController(rootView: content)
        host.sceneBridgingOptions = [.toolbars]
        let size = NSSize(width: width, height: 20)
        let window = PinnedOffscreenWindow(contentRect: NSRect(origin: PinnedOffscreenWindow.origin, size: size),
                                           styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                                           backing: .buffered, defer: true)
        window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.toolbarStyle = .unified
        window.contentViewController = host
        window.setContentSize(size)
        window.orderBack(nil)
        abortIfOnDisplay("toolbar order in")
        for _ in 0 ..< 10 {
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
            abortIfOnDisplay("toolbar layout")
        }
        let items = window.toolbar?.items ?? []
        let visible = window.toolbar?.visibleItems ?? []
        let overflowed = items.filter { item in !visible.contains { $0 === item } }
        var rex = "on screen: \(place.isOnScreen)"
        // Choose Send to Rex as the overflow menu offers it: its menu form, or a group's subitem's.
        let candidates = overflowed.flatMap { ($0 as? NSToolbarItemGroup)?.subitems ?? [$0] }
        if let item = candidates.first(where: { $0.label == "Send to Rex" || $0.menuFormRepresentation?.title == "Send to Rex" }) {
            if let menuItem = item.menuFormRepresentation, let action = menuItem.action {
                NSApp.sendAction(action, to: menuItem.target, from: menuItem)
            } else if let action = item.action {
                NSApp.sendAction(action, to: item.target, from: item)
            } else {
                opened = "no action on its overflow item"
            }
            RunLoop.main.run(until: Date().addingTimeInterval(0.1))
            abortIfOnDisplay("overflow choice")
            rex += "; chosen from the overflow menu: \(opened)"
        } else if !overflowed.isEmpty {
            rex += "; overflowed: \(overflowed.map { "\($0.label) [\(($0 as? NSToolbarItemGroup)?.subitems.map(\.label) ?? [])]" })"
        }
        guard let frame = window.contentView?.superview else { return (nil, overflowed.count, rex) }
        frame.layoutSubtreeIfNeeded()
        guard let rep = frame.bitmapImageRepForCachingDisplay(in: frame.bounds) else { return (nil, overflowed.count, rex) }
        frame.cacheDisplay(in: frame.bounds, to: rep)
        window.orderOut(nil)
        return (rep.representation(using: .png, properties: [:]), overflowed.count, rex)
    }

    static func agent(_ host: String?, _ number: Int, _ title: String, _ app: String, _ state: String,
                      folder: String = "") -> RexAgent {
        RexAgent(host: host, session: "session:sample", block: "block:\(host ?? "here")-\(number)", title: title, app: app,
                 state: state, folder: folder)
    }

    /// Thirteen agents on two Macs, in every state: a title as long as agents write them, one that starts with
    /// Codex's spinner frame, and a pane titled only with its agent's name, which shows its folder.
    static let thirteen: [RexAgentList.Host] = [
        .init(label: nil, agents: [
            agent(nil, 1, "site-lead", "claude-code", "working"),
            agent(nil, 2, "⠴ Read brief and write report | r12-fix-bugs", "codex", "working"),
            agent(nil, 3, "palette-coder", "claude-code", "idle"),
            agent(nil, 4, "Review the export sheet", "grok", "done"),
            agent(nil, 5, "library-reviewer", "codex", "blocked"),
            agent(nil, 6, "Claude Code", "claude-code", "idle", folder: "/Volumes/Work/shop-site"),
        ]),
        .init(label: "mini", agents: [
            agent("mini", 1, "release-lead", "claude-code", "idle"),
            agent("mini", 2, "Compare the two renders and list every difference in a table", "claude-code", "working"),
            agent("mini", 3, "screen-tester", "codex", "error"),
            agent("mini", 4, "docs", "grok", "idle"),
            agent("mini", 5, "bench", "opencode", "working"),
            agent("mini", 6, "notes", "claude-code", "done"),
            agent("mini", 7, "", "codex", "idle", folder: "/Volumes/Work/worker"),
        ]),
    ]

    /// A waiting send's card in each of its states, over a desktop-like backdrop. The cards' glass, a compositor
    /// effect, doesn't show in a drawing made this way (seen 2026-12-09: the card drew bare, and in dark its text
    /// black), so a plain plate stands in for it.
    @MainActor static func cards(dark: Bool, out: URL) -> Int {
        let here = agent(nil, 1, "site-lead", "claude-code", "working")
        let codex = agent(nil, 2, "⠴ Read brief and write report | r12-fix-bugs", "codex", "working")
        let mini = agent("mini", 3, "screen-tester", "codex", "blocked")
        let shot = URL(fileURLWithPath: "/tmp/sukusho-shot.png")
        func held(_ agent: RexAgent, _ wait: RexWait, pictures: Int = 1, prompt: Bool = false, _ message: String) -> RexHeldSend {
            RexHeldSend(agent: agent, pictures: prompt ? [] : Array(repeating: shot, count: pictures),
                        prompt: prompt ? URL(fileURLWithPath: "/tmp/Login fails_agent-prompt") : nil,
                        message: message, waitingFor: wait)
        }
        let states: [(name: String, sends: [RexHeldSend], editing: Bool)] = [
            ("8-card-at-work", [held(here, .work, "The arrow points at the button that does nothing. Find out why.")], false),
            ("8-card-draft-long-message", [held(codex, .draft, pictures: 3,
                "Compare these three screenshots of the export sheet and list every difference in a table, then fix the ones that are bugs.")], false),
            ("8-card-waiting-for-answer", [held(mini, .answer, "Look at this.")], false),
            ("8-card-agent-prompt-no-message", [held(here, .turn, prompt: true, "")], false),
            ("8-card-ended-picture-gone", [held(here, .failed("Its picture is gone."), "Look at this.")], false),
            ("8-card-ended-pane-closed", [held(codex, .closed, "Look at this.")], false),
            ("8-card-changing-message", [held(here, .work, "The arrow points at the button")], true),
            ("12-card-clipboard-text", [held(here, .work, pictures: 0,
                "error: cannot find 'RexOutbox' in scope\n\nWhy does the build fail here?")], false),
            ("8-cards-three-waiting", [held(here, .work, "First."), held(here, .turn, "Second, after the first."),
                                       held(mini, .reach, pictures: 2, "On the mini.")], false),
        ]
        let outbox = RexOutbox(rex: { nil }, interval: .zero)
        let plate = (dark ? Color(white: 0.17) : Color(white: 0.97)).opacity(0.92)
        var written = 0
        func write(_ name: String, _ cards: some View) {
            let view = scene(cards)
            guard let png = png(view, dark: dark) else { print("could not render \(name)"); return }
            try? png.write(to: out.appendingPathComponent("\(name)-\(dark ? "dark" : "light").png"))
            written += 1
        }
        func scene(_ cards: some View) -> some View {
            cards
            .padding(EdgeInsets(top: 40, leading: 90, bottom: 32, trailing: 28))
            .background {
                // A desktop: a picture's colours and some window edges, for the glass to show over.
                ZStack(alignment: .topLeading) {
                    LinearGradient(colors: dark ? [Color(red: 0.10, green: 0.14, blue: 0.30), Color(red: 0.35, green: 0.12, blue: 0.30)]
                                                : [Color(red: 0.55, green: 0.75, blue: 0.95), Color(red: 0.98, green: 0.80, blue: 0.62)],
                                   startPoint: .topLeading, endPoint: .bottomTrailing)
                    RoundedRectangle(cornerRadius: 10).fill(dark ? Color(white: 0.18) : .white)
                        .frame(width: 220, height: 140).offset(x: -20, y: 18)
                    Text("Desktop window behind the card").font(.system(size: 12)).foregroundStyle(dark ? .white : .black)
                        .offset(x: 10, y: 40)
                }
            }
        }
        for state in states {
            write(state.name, VStack(alignment: .trailing, spacing: DS.Space.m) {
                ForEach(state.sends) { RexOutboxCard(send: $0, outbox: outbox, editing: state.editing, standInForGlass: plate) }
            })
        }
        // More than fit in 60% of a 933 pt screen, as the previews' overlay allows them: the column scrolls, newest
        // at the bottom. The sends come in as the app reads them back after a quit, from a throwaway folder.
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("render-rex-outbox-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let many = (1...7).map { held($0.isMultiple(of: 3) ? mini : here, $0 == 1 ? .work : .turn, "Send \($0) of 7.") }
        if (try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)) != nil,
           let data = try? JSONEncoder().encode(many),
           (try? data.write(to: folder.appendingPathComponent("sends.json"))) != nil {
            let kept = RexOutbox(rex: { nil }, interval: .zero, folder: folder)
            write("8-cards-seven-waiting-scroll", RexOutboxColumn(outbox: kept, maxHeight: 560, standInForGlass: plate).frame(height: 560))
        }
        return written
    }

    /// The Library inspector's top, mocked at its ideal 280 pt: the real hide button and the real Send to Rex button,
    /// placed as CaptureLibraryView places them with the floating chrome's fallback metrics, above a stand-in for the
    /// selected picture's thumbnail (the real inspector needs the Library's data, and its glass doesn't draw here).
    /// The kind row ends in the real icon button for `shelf`, as CaptureLibraryInspector's header draws it (sd-k8xx).
    @MainActor static func inspectorMock(dark: Bool, shelf: LibraryInspectorShelfAction = .init(isSaved: true, busy: false))
        -> some View {
        let metrics = GlassWindowButtonMetrics.fallback
        return VStack(alignment: .leading, spacing: 14) {
            RoundedRectangle(cornerRadius: 11)
                .fill(LinearGradient(colors: [.teal, .indigo], startPoint: .topLeading, endPoint: .bottomTrailing))
                .aspectRatio(1.45, contentMode: .fit)
                .overlay { Text("Selected picture (stand-in)").font(.system(size: 12)).foregroundStyle(.white) }
            VStack(alignment: .leading, spacing: 7) {
                Text("Screenshot 2026-12-09 at 5.31 AM").font(DS.TypeScale.inspectorTitle)
                HStack(spacing: 8) {
                    Text("Screenshot").font(.caption).foregroundStyle(.secondary)
                    Spacer(minLength: 0)
                    InspectorIconButton(systemName: shelf.symbol, help: shelf.help,
                                        role: shelf.isDestructive ? .destructive : nil) {}
                        .disabled(!shelf.isEnabled)
                }
            }
            Text("The next section (stand-in) starts here.").font(.caption).foregroundStyle(.tertiary)
        }
        .padding(.horizontal, 16)
        .padding(.top, 52)
        .padding(.bottom, 16)
        .frame(width: 280, alignment: .top)
        .background(dark ? Color(white: 0.17) : Color(white: 0.95))
        .overlay(alignment: .topLeading) {
            GlassPaneToggleButton(title: "Hide Inspector", symbol: "sidebar.right", diameter: metrics.diameter, inPane: true) {}
                .padding(.top, metrics.topInsideFloatingPane)
                .padding(.leading, metrics.paneTrailingInset)
        }
        .overlay(alignment: .topTrailing) {
            LibraryRexButton(pictures: [], diameter: metrics.diameter)
                .padding(.top, metrics.topInsideFloatingPane)
                .padding(.trailing, metrics.paneTrailingInset)
        }
    }

    /// The inspector for a saved capture (the trash can), one that isn't saved (a star), and a saved one while the
    /// Library is busy (the trash, off), side by side.
    @MainActor static func inspector(dark: Bool, out: URL) -> Bool {
        let view = HStack(alignment: .top, spacing: 20) {
            inspectorMock(dark: dark, shelf: .init(isSaved: true, busy: false))
            inspectorMock(dark: dark, shelf: .init(isSaved: false, busy: false))
            inspectorMock(dark: dark, shelf: .init(isSaved: true, busy: true))
        }
        .padding(20)
        .background(dark ? Color(white: 0.08) : Color(white: 0.80))
        guard let png = png(view, dark: dark) else { return false }
        try? png.write(to: out.appendingPathComponent("11-inspector-kind-row-\(dark ? "dark" : "light").png"))
        return true
    }

    static let themes: [(name: String, light: AppTheme, dark: AppTheme)] = [
        ("glass", .glassLight, .glassDark), ("classic", .classicLight, .classicDark), ("chip", .chipLight, .chipDark),
    ]

    /// A theme's ground as the Library shows it: Glass's picture, blurred and dimmed, else the workspace colour.
    @MainActor static func ground(_ theme: AppTheme) -> some View {
        ZStack {
            if theme.chrome.glass, let backdrop = theme.ground.backdrop,
               let picture = NSImage(contentsOfFile: "Screendrop/Glass\(theme.isDark ? "Dark" : "Light").heic") {
                Image(nsImage: picture).resizable().aspectRatio(contentMode: .fill)
                    .blur(radius: backdrop.blur).overlay(Color.black.opacity(backdrop.dim))
            } else {
                theme.ground.workspace.color
            }
        }
        .clipped()
    }

    /// The list as RexAgentPanel shows it, on the theme's panel surface, an agent picked and a message typed.
    @MainActor static func themedList(_ theme: AppTheme, message: String, hosts: [RexAgentList.Host] = thirteen) -> some View {
        RexAgentPicker(message: .constant(message), picked: thirteen[0].agents[1].id,
                       list: RexAgentList(rex: { nil }, hosts: hosts)) { _ in }
            .themedPanelSurface()
            .environment(\.appearanceThemeID, theme.id)
    }

    /// The window server's shadow under the panel, which a drawing made here doesn't have: a SwiftUI one stands in.
    static func standInShadow(_ theme: AppTheme) -> Color { .black.opacity(theme.isDark ? 0.55 : 0.28) }

    /// A screen `screen` big (top-left origin, as SwiftUI lays it out) with `around` on it, and the list where
    /// RexAgentPanel puts it against `anchor`: CommandPalettePanel.place, in AppKit's bottom-up screen space.
    @MainActor static func anchored(_ theme: AppTheme, screen: CGSize, anchor: CGRect, around: some View,
                                    hosts: [RexAgentList.Host] = thirteen) -> some View {
        let list = themedList(theme, message: "", hosts: hosts)
        let measure = NSHostingView(rootView: list)
        measure.appearance = NSAppearance(named: theme.isDark ? .darkAqua : .aqua)
        measure.sizingOptions = [.intrinsicContentSize]
        let size = measure.fittingSize
        let up = CGRect(x: anchor.minX, y: screen.height - anchor.maxY, width: anchor.width, height: anchor.height)
        let placed = CommandPalettePanel.place(size: size, under: up, visible: CGRect(origin: .zero, size: screen))
        return ZStack(alignment: .topLeading) {
            ground(theme)
            around
            list.shadow(color: standInShadow(theme), radius: 18, y: 8)
                .offset(x: placed.minX, y: screen.height - placed.maxY)
        }
        .frame(width: screen.width, height: screen.height, alignment: .topLeading)
        .clipped()
        .environment(\.appearanceThemeID, theme.id)
    }

    /// Send to Rex's list in Glass, Classic and Chip, light and dark (sd-b5n1): alone over the theme's ground, under
    /// the inspector's Send to Rex button, and, near the screen's corner, over a card and moved in.
    @MainActor static func themed(out: URL) -> Int {
        var written = 0
        func write(_ name: String, _ view: some View, dark: Bool) {
            guard let png = png(view, dark: dark) else { print("could not render \(name)"); return }
            try? png.write(to: out.appendingPathComponent("\(name).png"))
            written += 1
        }
        let metrics = GlassWindowButtonMetrics.fallback
        for (name, light, dark) in themes {
            for theme in [light, dark] {
                let mode = theme.isDark ? "dark" : "light"
                WindowAppearanceStore.shared.preferences.app.theme.mode = theme.isDark ? .dark : .light
                write("14-list-\(name)-\(mode)", themedList(theme, message: "The arrow points at the button that does nothing.")
                    .shadow(color: standInShadow(theme), radius: 18, y: 8)
                    .padding(40)
                    .background(ground(theme))
                    .environment(\.appearanceThemeID, theme.id), dark: theme.isDark)
                // The inspector at a 820 × 720 screen's top right; its Rex button is the anchor.
                let screen = CGSize(width: 820, height: 720), inspectorX = screen.width - 280 - 20, inspectorY: CGFloat = 20
                let button = CGRect(x: inspectorX + 280 - metrics.paneTrailingInset - metrics.diameter,
                                    y: inspectorY + metrics.topInsideFloatingPane, width: metrics.diameter, height: metrics.diameter)
                write("14-anchored-inspector-button-\(name)-\(mode)", anchored(theme, screen: screen, anchor: button,
                    around: inspectorMock(dark: theme.isDark).offset(x: inspectorX, y: inspectorY)), dark: theme.isDark)
            }
        }
        // A card in the corner of a 900 × 600 screen: no room under it, so the list opens over it, moved in.
        for theme in [AppTheme.classicLight, .glassDark] {
            WindowAppearanceStore.shared.preferences.app.theme.mode = theme.isDark ? .dark : .light
            let screen = CGSize(width: 900, height: 600)
            let card = CGRect(x: screen.width - 200 - 12, y: screen.height - 150 - 12, width: 200, height: 150)
            let stand = RoundedRectangle(cornerRadius: 10)
                .fill(LinearGradient(colors: [.indigo, .teal], startPoint: .topLeading, endPoint: .bottomTrailing))
                .overlay { Text("Card (stand-in)").font(.system(size: 12)).foregroundStyle(.white) }
                .frame(width: card.width, height: card.height)
                .offset(x: card.minX, y: card.minY)
            write("14-anchored-card-in-corner-\(theme.id)", anchored(theme, screen: screen, anchor: card, around: stand,
                  hosts: [.init(label: nil, agents: Array(thirteen[0].agents.prefix(4)))]), dark: theme.isDark)
        }
        return written
    }

    /// More than the list shows at once: it ends halfway down an agent.
    static let twentyOne = thirteen + [.init(label: "studio", agents: (1...8).map {
        agent("studio", $0, "batch-\($0)", "claude-code", $0.isMultiple(of: 2) ? "working" : "idle")
    })]

    @MainActor static func main() {
        let out = URL(fileURLWithPath: CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : ".")
        try? FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        NSApplication.shared.setActivationPolicy(.prohibited)
        NSApplication.shared.finishLaunching()
        let none: RexAgent.ID? = nil
        let states: [(name: String, hosts: [RexAgentList.Host], picked: RexAgent.ID?, message: String, busy: String?)] = [
            ("1-thirteen-agents", thirteen, none, "", nil),
            ("2-picked-with-message", thirteen, thirteen[0].agents[1].id,
             "The arrow points at the button that does nothing. Find out why and fix it, then tell me what it was.", nil),
            ("3-no-agents", [.init(label: nil), .init(label: "mini")], none, "", nil),
            ("4-a-mac-that-didnt-answer", [.init(label: nil, agents: Array(thirteen[0].agents.prefix(2))),
                                           .init(label: "mini", failure: "Rex didn't answer.")], none, "", nil),
            ("5-more-than-fit", twentyOne, none, "", nil),
            ("6-library-busy", thirteen, thirteen[0].agents[1].id, "Compare these.",
             "The Library is busy: Uploading 2 of 3…"),
        ]
        var written = 0
        for dark in [false, true] {
            WindowAppearanceStore.shared.preferences.app.theme.mode = dark ? .dark : .light
            for state in states {
                // No Rex is asked: the list stays as given.
                let list = RexAgentList(rex: { nil }, hosts: state.hosts)
                let view = RexAgentPicker(message: .constant(state.message), busy: state.busy, picked: state.picked,
                                          list: list) { _ in }
                    .background(dark ? Color(white: 0.16) : Color(white: 0.96))
                    .padding(20)
                    .background(dark ? Color(white: 0.08) : Color(white: 0.80))
                guard let png = png(view, dark: dark) else {
                    print("could not render \(state.name)")
                    continue
                }
                try? png.write(to: out.appendingPathComponent("\(state.name)-\(dark ? "dark" : "light").png"))
                written += 1
            }
        }
        print("Wrote \(written) renders to \(out.path)")
        if CommandLine.arguments.contains("--themes") {
            print("Wrote \(themed(out: out)) themed renders")
            return
        }
        if CommandLine.arguments.contains("--cards") {
            var cards = 0
            for dark in [false, true] {
                WindowAppearanceStore.shared.preferences.app.theme.mode = dark ? .dark : .light
                cards += self.cards(dark: dark, out: out)
                if inspector(dark: dark, out: out) { cards += 1 }
            }
            print("Wrote \(cards) card and inspector renders")
            return
        }
        // The editor's toolbar at its narrowest (712 pt, inspector closed) and its default width (992 pt): with
        // the Rex app's icon read from this Mac's Rex app, and without one; with Upload, and the wider Link Copied.
        if Rex.appIcon == nil { print("no Rex app here: the rex-icon toolbars show the paper plane") }
        for (name, icon) in [("rex-icon", Rex.appIcon), ("no-rex-icon", nil)] {
            for upload in ["Upload", "Link Copied"] {
                // 560 pt is narrower than the editor goes, for the overflow menu's route.
                for width: CGFloat in [560, 712, 992] {
                    for dark in [false, true] {
                        WindowAppearanceStore.shared.preferences.app.theme.mode = dark ? .dark : .light
                        let drawn = toolbar(width: width, icon: icon, uploadTitle: upload, dark: dark)
                        let file = "7-toolbar-\(name)-\(upload == "Upload" ? "upload" : "link-copied")-\(Int(width))-\(dark ? "dark" : "light").png"
                        try? drawn.png?.write(to: out.appendingPathComponent(file))
                        print("\(file): \(drawn.overflowed) item(s) in the overflow menu; Send to Rex \(drawn.rex)")
                    }
                }
            }
        }
        // The editor's toolbar buttons, measured as SwiftUI sizes their labels: the toolbar itself needs the app.
        func width(_ title: String, _ symbol: String) -> CGFloat {
            let label = Label(title, systemImage: symbol).labelStyle(.titleAndIcon).padding(.horizontal, 6)
            return NSHostingController(rootView: label).sizeThatFits(in: NSSize(width: 1000, height: 1000)).width
        }
        print("Label widths: Upload \(width("Upload", "icloud.and.arrow.up")) pt, Send to Rex \(width("Send to Rex", "paperplane")) pt")
    }
}

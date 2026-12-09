// Send to Rex's list drawn to PNGs, light and dark, with made-up agents, for looking at what it draws without running
// the app or asking Rex. Compiled with the app's sources by scripts/render-rex-agents.sh. Each is drawn in a window kept
// off every display (it stops if one touches a display), at the Mac's own scale. The popover's own material isn't there.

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
        // The editor's toolbar buttons, measured as SwiftUI sizes their labels: the toolbar itself needs the app.
        func width(_ title: String, _ symbol: String) -> CGFloat {
            let label = Label(title, systemImage: symbol).labelStyle(.titleAndIcon).padding(.horizontal, 6)
            return NSHostingController(rootView: label).sizeThatFits(in: NSSize(width: 1000, height: 1000)).width
        }
        print("Label widths: Upload \(width("Upload", "icloud.and.arrow.up")) pt, Send to Rex \(width("Send to Rex", "paperplane")) pt")
    }
}

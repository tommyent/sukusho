import Foundation

// What the Library offers for a capture, as values the tests read: the views and menus draw from these.

/// The action at the end of a capture's kind row in the Library inspector (sd-k8xx): the trash can for a saved
/// capture, a star for one that isn't saved, off while the Library is at work on something else.
nonisolated struct LibraryInspectorShelfAction: Equatable, Sendable {
    let symbol: String
    /// Its help text and its accessibility name.
    let help: String
    let isDestructive: Bool
    let isEnabled: Bool

    init(symbol: String, help: String, isDestructive: Bool, isEnabled: Bool) {
        self.symbol = symbol
        self.help = help
        self.isDestructive = isDestructive
        self.isEnabled = isEnabled
    }

    init(isSaved: Bool, busy: Bool) {
        self.init(symbol: isSaved ? "trash" : "star", help: isSaved ? "Move to Trash…" : "Move to Saved",
                  isDestructive: isSaved, isEnabled: !busy)
    }
}

/// A recording's own items in its right-click menu, after Export…, in their order (sd-zgar).
nonisolated enum RecordingMenuItem: String, CaseIterable, Sendable {
    case exportGIF = "Export as GIF…"
    case exportBugReport = "Export Bug Report"
    /// Its bug report's Read line, as the Agent Prompt circle sends it.
    case sendToRex = "Send to Rex…"
    case exportGuide = "Export How-To Guide"
    case showBugReport = "Show Bug Report in Finder"

    /// `hasSession`: a recording package, not a bare movie, which has no bug report.
    static func menu(hasSession: Bool, hasBugReport: Bool, rexInstalled: Bool) -> [Self] {
        allCases.filter { item in
            switch item {
            case .exportGIF: true
            case .exportBugReport, .exportGuide: hasSession
            case .sendToRex: hasSession && rexInstalled
            case .showBugReport: hasSession && hasBugReport
            }
        }
    }

    /// Whether Send to Rex… exports the bug report before it sends it: there's none yet, or the recording was edited
    /// since.
    static func exportsBeforeSending(hasBugReport: Bool, stale: Bool) -> Bool { !hasBugReport || stale }
}

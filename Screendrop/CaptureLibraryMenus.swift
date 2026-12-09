import Foundation

// What the Library offers for a capture, as values the tests read: the views and menus draw from these.

/// The actions at the end of a capture's kind row in the Library inspector (sd-k8xx): the star, as on its card, then the
/// trash can, for every capture (the owner, 2026-12-09); both off while the Library is at work on something else.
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

    static func star(isSaved: Bool, busy: Bool) -> Self {
        Self(symbol: LibrarySaveStar.symbol(isSaved: isSaved), help: LibrarySaveStar.title(isSaved: isSaved),
             isDestructive: false, isEnabled: !busy)
    }

    /// `help`: a clip's is Delete…, as its menu has it: a clip is deleted, not put in the Trash.
    static func trash(busy: Bool, help: String = "Move to Trash…") -> Self {
        Self(symbol: "trash", help: help, isDestructive: true, isEnabled: !busy)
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

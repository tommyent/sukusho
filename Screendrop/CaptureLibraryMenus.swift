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

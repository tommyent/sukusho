import SwiftUI

/// The Saved page shows only saved captures; every other page shows them too, with a filled star (the owner,
/// 2026-12-09: "Stays in view").
nonisolated enum LibraryArchive {
    static func includes(isSaved: Bool, inSavedPage: Bool) -> Bool {
        isSaved || !inSavedPage
    }
}

/// The star on a capture's or clip's card, list row and inspector: the outline adds it to Saved, the filled star takes
/// it out.
nonisolated enum LibrarySaveStar {
    static func symbol(isSaved: Bool) -> String { isSaved ? "star.fill" : "star" }
    /// The filled star is macOS's own yellow (the owner, 2026-12-09: "Yes the fill yellow"); nil keeps the outline gray.
    static func tint(isSaved: Bool) -> Color? { isSaved ? .yellow : nil }
    /// Its help text, its accessibility name, and the menu item that does the same.
    static func title(isSaved: Bool) -> String { isSaved ? "Remove from Saved" : "Add to Saved" }
}

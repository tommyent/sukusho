//
//  EditorKeyChords.swift
//  Screendrop
//

import AppKit

/// The editor's key chords that need exact modifiers, apart from the event monitor so they can be
/// tested.
nonisolated enum EditorKeyChords {
    /// ⌘S, and nothing more: ⌃⌘S is View › Show Sidebar, ⇧⌘S Save As (Astra E3).
    static func isSave(_ flags: NSEvent.ModifierFlags, characters: String?) -> Bool {
        flags.contains(.command)
            && flags.intersection([.shift, .option, .control]).isEmpty
            && characters?.lowercased() == "s"
    }

    /// 1 measures down and 2 across, as in Shottr, so the left hand can hold
    /// them while the right one is on the mouse; ↑/↓ and ←/→ do the same.
    /// Shift (outer size) and Option (sensitive ruler) may be held too; with
    /// Command or Control they are left alone.
    static func measureAxis(keyCode: UInt16, modifiers: NSEvent.ModifierFlags) -> PixelMeasureAxis? {
        guard modifiers.intersection([.command, .control]).isEmpty else { return nil }
        switch keyCode {
        case 19, 123, 124: return .horizontal
        case 18, 125, 126: return .vertical
        default: return nil
        }
    }
}

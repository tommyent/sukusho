import AppKit

/// ⌘Q pressed on the keyboard quits Sukusho only when held, as Chrome's does (the owner, 2026-12-09, sd-22ud): a tap
/// shows "Hold ⌘Q to Quit" and nothing else happens. Held past `threshold`, the quit is decided, and it goes when the
/// keys are let go, so their repeat can't reach the next app and quit that too. Quit chosen in a menu, and quits
/// from outside (an update's relaunch, an install, Vitals, an Apple Event), go at once.
enum QuitHold {
    static let threshold: Duration = .seconds(1)

    /// What the held keys did, as the wait reads them.
    enum Input: Equatable {
        /// Still down: a repeat, or time passing.
        case held
        /// Q or ⌘ let go.
        case released
        /// Another key pressed: the owner is doing something else.
        case otherKey
    }

    /// Whether this quit comes from ⌘Q pressed on the keyboard, the one way to quit that is held.
    static func isHeld(_ event: NSEvent?) -> Bool {
        guard let event, event.type == .keyDown else { return false }
        return event.modifierFlags.intersection([.command, .shift, .option, .control]) == .command
            && event.charactersIgnoringModifiers?.lowercased() == "q"
    }

    /// True to quit, false to stay open, nil to keep waiting, after the keys were down for `heldFor`.
    static func outcome(heldFor: Duration, _ input: Input) -> Bool? {
        switch input {
        case .held: nil
        case .released: heldFor >= threshold
        case .otherKey: false
        }
    }
}

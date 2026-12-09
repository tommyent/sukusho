import AppKit
import Testing

/// Hold ⌘Q to quit (sd-22ud): which quits are held, and what a tap, a hold and another key do.
@MainActor struct QuitHoldTests {
    private static func key(_ type: NSEvent.EventType, _ characters: String, _ modifiers: NSEvent.ModifierFlags,
                            repeat isARepeat: Bool = false) -> NSEvent? {
        NSEvent.keyEvent(with: type, location: .zero, modifierFlags: modifiers, timestamp: 0, windowNumber: 0,
                         context: nil, characters: characters, charactersIgnoringModifiers: characters,
                         isARepeat: isARepeat, keyCode: 12)
    }

    @Test func onlyCommandQOnTheKeyboardIsHeld() {
        #expect(QuitHold.isHeld(Self.key(.keyDown, "q", .command)))
        // Caps Lock on.
        #expect(QuitHold.isHeld(Self.key(.keyDown, "Q", [.command, .capsLock])))
        // Other shortcuts, and Q without ⌘.
        #expect(!QuitHold.isHeld(Self.key(.keyDown, "q", [.command, .option])))
        #expect(!QuitHold.isHeld(Self.key(.keyDown, "q", [.command, .shift])))
        #expect(!QuitHold.isHeld(Self.key(.keyDown, "w", .command)))
        #expect(!QuitHold.isHeld(Self.key(.keyDown, "q", [])))
        // Quit chosen in a menu with the pointer, and a quit from outside, with no key behind it, go at once.
        let click = NSEvent.mouseEvent(with: .leftMouseUp, location: .zero, modifierFlags: [], timestamp: 0,
                                       windowNumber: 0, context: nil, eventNumber: 0, clickCount: 1, pressure: 0)
        #expect(!QuitHold.isHeld(click))
        #expect(!QuitHold.isHeld(nil))
        #expect(!QuitHold.isHeld(Self.key(.keyUp, "q", .command)))
    }

    @Test func aTapStaysAndAHoldQuitsWhenLetGo() {
        // A tap: let go before the threshold.
        #expect(QuitHold.outcome(heldFor: .milliseconds(200), .released) == false)
        #expect(QuitHold.outcome(heldFor: .milliseconds(999), .released) == false)
        // Held: nothing happens while the keys stay down, past the threshold too; the quit goes at the release.
        #expect(QuitHold.outcome(heldFor: .milliseconds(400), .held) == nil)
        #expect(QuitHold.outcome(heldFor: .seconds(3), .held) == nil)
        #expect(QuitHold.outcome(heldFor: .seconds(1), .released) == true)
        #expect(QuitHold.outcome(heldFor: .milliseconds(1500), .released) == true)
        // Another key ends the wait without quitting.
        #expect(QuitHold.outcome(heldFor: .milliseconds(1500), .otherKey) == false)
        #expect(QuitHold.threshold == .seconds(1))
    }
}

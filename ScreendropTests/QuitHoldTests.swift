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

    @Test func aTapStaysAndAHoldPastHalfASecondQuitsWhenLetGo() {
        // A tap: let go before the threshold.
        #expect(QuitHold.outcome(heldFor: .milliseconds(200), .released) == false)
        #expect(QuitHold.outcome(heldFor: .milliseconds(499), .released) == false)
        #expect(!QuitHold.isDecided(heldFor: .milliseconds(499)))
        // Held for 0.5 s the quit is decided (the windows fade); nothing more happens while the keys stay down, and the
        // quit goes at the release.
        #expect(QuitHold.isDecided(heldFor: .milliseconds(500)))
        #expect(QuitHold.outcome(heldFor: .milliseconds(400), .held) == nil)
        #expect(QuitHold.outcome(heldFor: .seconds(3), .held) == nil)
        #expect(QuitHold.outcome(heldFor: .milliseconds(500), .released) == true)
        #expect(QuitHold.outcome(heldFor: .milliseconds(1500), .released) == true)
        // Another key ends the wait without quitting.
        #expect(QuitHold.outcome(heldFor: .milliseconds(1500), .otherKey) == false)
        #expect(QuitHold.threshold == .milliseconds(500) && QuitHold.fade == 0.2)
    }

    @Test func aSecondPressWithinASecondQuitsAtItsRelease() {
        // Counted from the last press's start, as Chrome counts it.
        #expect(!QuitHold.isSecondPress(sinceLast: nil))
        #expect(QuitHold.isSecondPress(sinceLast: .milliseconds(300)))
        #expect(QuitHold.isSecondPress(sinceLast: .milliseconds(999)))
        #expect(!QuitHold.isSecondPress(sinceLast: .seconds(1)))
        #expect(!QuitHold.isSecondPress(sinceLast: .seconds(5)))
        // A tap's release quits; the keys still down wait for it, and another key still keeps Sukusho open.
        #expect(QuitHold.outcome(heldFor: .milliseconds(50), secondPress: true, .released) == true)
        #expect(QuitHold.outcome(heldFor: .milliseconds(50), secondPress: true, .held) == nil)
        #expect(QuitHold.outcome(heldFor: .milliseconds(50), secondPress: true, .otherKey) == false)
    }

    @Test func aDecidedQuitFadesEveryWindowItIsGivenAndKnowsTheirAlpha() {
        let windows = [0.5, 1.0].map { alpha in
            let window = NSWindow(contentRect: NSRect(x: -30000, y: -30000, width: 10, height: 10), styleMask: [.borderless],
                                  backing: .buffered, defer: true)
            window.alphaValue = alpha
            return window
        }
        let start = ContinuousClock.now
        let shown = QuitHold.fadeOut(windows, over: 0.1)
        // Blocking, as Chrome's: done when it returns.
        #expect(ContinuousClock.now - start >= .milliseconds(90))
        #expect(windows.allSatisfy { $0.alphaValue == 0 })
        #expect(shown.map(\.alpha) == [0.5, 1.0])
    }
}

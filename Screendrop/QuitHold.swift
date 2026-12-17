import AppKit
import os

/// ⌘Q pressed on the keyboard quits Sukusho only when held, as Chrome's does (the owner, 2026-12-09, sd-22ud): a tap
/// shows "Hold ⌘Q to Quit" and nothing else happens. Held for `threshold`, the quit is decided and every window fades
/// out; it goes when the keys are let go, so their repeat can't reach the next app and quit that too. A second ⌘Q
/// within `secondPress` of the last quits at once. Quit chosen in a menu, and quits from outside (an update's relaunch,
/// an install, Vitals, an Apple Event), go at once.
enum QuitHold {
    /// Chrome shows its panel for 1.5 s and commits once under its 1 s fuzz factor remains (confirm_quit.h).
    static let threshold: Duration = .milliseconds(500)
    /// Chrome's kTimeDeltaFuzzFactor, counted from the start of the last press.
    static let secondPress: Duration = .seconds(1)
    /// Chrome's kWindowFadeDuration.
    static let fade: TimeInterval = 0.2
    /// The quit's timeline, for timing one: the keys let go, and applicationWillTerminate's start and end.
    static let log = Logger(subsystem: "com.tommyent.Sukusho", category: "quit")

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

    /// Held this long, the quit is decided: the windows fade out, and letting go quits.
    static func isDecided(heldFor: Duration) -> Bool { heldFor >= threshold }

    /// `sinceLast`: the time from the last ⌘Q press to this one, nil for the first.
    static func isSecondPress(sinceLast: Duration?) -> Bool { sinceLast.map { $0 < secondPress } ?? false }

    /// True to quit, false to stay open, nil to keep waiting, after the keys were down for `heldFor`. A second press
    /// quits at any release.
    static func outcome(heldFor: Duration, secondPress: Bool = false, _ input: Input) -> Bool? {
        switch input {
        case .held: nil
        case .released: secondPress || isDecided(heldFor: heldFor)
        case .otherKey: false
        }
    }

    /// Fades the windows out together, as Chrome's FadeAllWindowsAnimation does: blocking, so it plays inside the
    /// hold's own event loop. Returns each window with the alpha it had, to put back.
    @MainActor static func fadeOut(_ windows: [NSWindow], over duration: TimeInterval) -> [(window: NSWindow, alpha: CGFloat)] {
        let shown = windows.map { (window: $0, alpha: $0.alphaValue) }
        if duration > 0 {
            let animation = Fade(duration: duration, animationCurve: .linear)
            animation.step = { progress in for (window, alpha) in shown { window.alphaValue = alpha * (1 - progress) } }
            animation.animationBlockingMode = .blocking
            animation.start()
        }
        for (window, _) in shown { window.alphaValue = 0 }
        return shown
    }

    private final class Fade: NSAnimation {
        var step: (CGFloat) -> Void = { _ in }
        override var currentProgress: NSAnimation.Progress { didSet { step(CGFloat(currentProgress)) } }
    }
}

/// The last warning before Sukusho quits, nil to quit at once (sd-amnt). `unsavedProjects` counts the recording
/// projects with unsaved edits; `unwrittenDrafts` holds the package of each of those whose draft couldn't be written on
/// the way out, so its latest edits go with the quit. Only the others are said to be kept.
struct QuitWarning: Equatable {
    let title: String
    let text: String

    init?(unsavedCaptures: Int, unsavedProjects: Int, unwrittenDrafts: [URL]) {
        // Two Studio windows on one recording fail together.
        let lost = Set(unwrittenDrafts).count
        let kept = max(0, unsavedProjects - unwrittenDrafts.count)
        guard unsavedCaptures > 0 || lost > 0 else { return nil }
        let lostEdits = lost == 1 ? "The latest edits to a recording" : "The latest edits to \(lost) recordings"
        var paragraphs: [String] = []
        if unsavedCaptures > 0 {
            title = unsavedCaptures == 1 ? "You have 1 unsaved capture" : "You have \(unsavedCaptures) unsaved captures"
            paragraphs.append("""
                These captures haven't been saved to your Mac and will be lost if you quit. \
                Turn on Auto Save in Settings to keep every capture automatically.
                """)
            if lost > 0 { paragraphs.append("\(lostEdits) couldn't be saved and will be lost too.") }
        } else {
            title = "\(lostEdits) couldn't be saved"
            paragraphs.append("They'll be lost if Sukusho quits. Choose Cancel to keep Sukusho open and try saving in Studio.")
        }
        if kept > 0 {
            // Unlike captures, these are safe - say so, so the warning above doesn't read as covering them too.
            paragraphs.append("""
                \(kept)\(lost > 0 ? " other" : "") recording project\(kept == 1 ? " has" : "s have") \
                unsaved edits. Those are kept and restored the next time you open them.
                """)
        }
        text = paragraphs.joined(separator: "\n\n")
    }
}

//
//  PreviewAutoCloseClock.swift
//  Screendrop
//

import Foundation

/// Each preview card's auto-close countdown. The pointer anywhere on the stack pauses every countdown, and leaving
/// resumes each with the time it had left (Fable live check E, 2026-11-17: only the card under the pointer was held,
/// so older cards vanished while being reached for).
nonisolated struct PreviewAutoCloseClock<ID: Hashable> {
    private var due: [ID: Date] = [:]
    private var pausedAt: Date?
    private var held: Set<ID> = []
    private var heldForEditor: Set<ID> = []

    var isPaused: Bool { pausedAt != nil }

    func isHeld(_ id: ID) -> Bool { held.contains(id) || heldForEditor.contains(id) }

    /// The card stays until it's closed by hand, or with `forEditor` until the last editor closes.
    mutating func hold(_ id: ID, forEditor: Bool = false) {
        if forEditor { heldForEditor.insert(id) } else { held.insert(id) }
        due[id] = nil
    }

    /// The last editor closed: the cards held for nothing else, which count down again.
    mutating func releaseEditorHolds() -> Set<ID> {
        defer { heldForEditor.removeAll() }
        return heldForEditor.subtracting(held)
    }

    mutating func start(_ id: ID, seconds: TimeInterval, now: Date) {
        due[id] = (pausedAt ?? now).addingTimeInterval(seconds)
    }

    /// The card is gone.
    mutating func forget(_ id: ID) {
        due[id] = nil
        held.remove(id)
        heldForEditor.remove(id)
    }

    /// The stack emptied; a hover in progress still holds the next card.
    mutating func forgetAll() {
        due.removeAll()
        held.removeAll()
        heldForEditor.removeAll()
    }

    mutating func pause(now: Date) {
        if pausedAt == nil { pausedAt = now }
    }

    /// Every countdown moves on by the time the stack was hovered.
    mutating func resume(now: Date) {
        guard let pausedAt else { return }
        let held = now.timeIntervalSince(pausedAt)
        due = due.mapValues { $0.addingTimeInterval(held) }
        self.pausedAt = nil
    }

    /// Seconds left before `id` may close: nil while paused or for a card without a countdown, 0 once it's due.
    func remaining(_ id: ID, now: Date) -> TimeInterval? {
        guard pausedAt == nil, let date = due[id] else { return nil }
        return max(0, date.timeIntervalSince(now))
    }
}

// The colour picker's circular loupe: where it goes beside the pointer, and how Shift shows it in the editor.
import AppKit
import Foundation
import Testing

@Suite
struct PixelLoupeTests {
    /// An 800 × 600 viewport below the editor's 64 pt tool dock.
    private let bounds = CGRect(x: 0, y: 64, width: 800, height: 536)

    @Test func theLoupeSitsAboveThePointerWithThePillBetween() {
        let placed = PixelLoupeLayout.placement(pointer: CGPoint(x: 400, y: 400), in: bounds)
        #expect(PixelLoupeLayout.diameter == 135)
        #expect(placed.loupe == CGRect(x: 332.5, y: 235, width: 135, height: 135))
        #expect(placed.pillCenter == CGPoint(x: 400, y: 374))
        #expect(!placed.isBelow)
        // The pill reaches over the ring's bottom, and keeps clear of the pointer.
        #expect(placed.loupe.maxY - (placed.pillCenter.y - PixelLoupeLayout.pillHeight / 2) == PixelLoupeLayout.pillOverlap)
        #expect(placed.pillCenter.y + PixelLoupeLayout.pillHeight / 2 == 400 - PixelLoupeLayout.gap)
    }

    @Test func nearTheTopItFlipsBelowThePointer() {
        let fits = PixelLoupeLayout.placement(pointer: CGPoint(x: 400, y: 229), in: bounds)
        #expect(!fits.isBelow && fits.loupe.minY == 64)
        let flipped = PixelLoupeLayout.placement(pointer: CGPoint(x: 400, y: 228), in: bounds)
        #expect(flipped.isBelow)
        #expect(flipped.pillCenter == CGPoint(x: 400, y: 254))
        #expect(flipped.loupe == CGRect(x: 332.5, y: 258, width: 135, height: 135))
    }

    @Test func atTheSidesItSlidesInsideWithThePillUnderIt() {
        let left = PixelLoupeLayout.placement(pointer: CGPoint(x: 10, y: 400), in: bounds)
        #expect(left.loupe.minX == 0 && left.pillCenter.x == left.loupe.midX)
        let right = PixelLoupeLayout.placement(pointer: CGPoint(x: 795, y: 400), in: bounds)
        #expect(right.loupe.maxX == 800 && right.pillCenter.x == right.loupe.midX)
        let corner = PixelLoupeLayout.placement(pointer: CGPoint(x: 5, y: 70), in: bounds)
        #expect(corner.isBelow && corner.loupe.minX == 0 && corner.loupe.minY > 70)
        let otherCorner = PixelLoupeLayout.placement(pointer: CGPoint(x: 800, y: 64), in: bounds)
        #expect(otherCorner.isBelow && otherCorner.loupe.maxX == 800)
        // Anywhere in the viewport: inside it sideways, never past its top, never over the pointer's row.
        for x in stride(from: CGFloat(0), through: 800, by: 10) {
            for y in stride(from: CGFloat(64), through: 600, by: 10) {
                let loupe = PixelLoupeLayout.placement(pointer: CGPoint(x: x, y: y), in: bounds).loupe
                #expect(loupe.minX >= 0 && loupe.maxX <= 800 && loupe.minY >= 64 && !(loupe.minY...loupe.maxY).contains(y),
                        "pointer (\(x), \(y))")
            }
        }
    }

    @Test func holdingShiftShowsItWhileHeldAndATapKeepsIt() {
        let start = ContinuousClock.now
        var hold = PixelLoupeShift()
        hold.shift(isDown: true, at: start)
        #expect(hold.isShown)
        // Another modifier changing while Shift stays down doesn't restart the hold.
        hold.shift(isDown: true, at: start + .milliseconds(200))
        hold.shift(isDown: false, at: start + .milliseconds(260))
        #expect(!hold.isShown)

        var tap = PixelLoupeShift()
        tap.shift(isDown: true, at: start)
        tap.shift(isDown: false, at: start + .milliseconds(120))
        #expect(tap.isShown)
        // A hold while it's kept ends it on release, and so does a second tap.
        var held = tap
        held.shift(isDown: true, at: start + .seconds(1))
        held.shift(isDown: false, at: start + .seconds(2))
        #expect(!held.isShown)
        tap.shift(isDown: true, at: start + .seconds(1))
        #expect(tap.isShown)
        tap.shift(isDown: false, at: start + .seconds(1) + .milliseconds(100))
        #expect(!tap.isShown)

        var stray = PixelLoupeShift()
        stray.shift(isDown: false, at: start)
        #expect(!stray.isShown)
    }

    @MainActor @Test func theEditorsLoupeGoesWithTheEyedropper() {
        let probe = PixelProbe()
        probe.updateMeasureModifiers(.shift, announce: false)
        #expect(!probe.showsColorLoupe)
        probe.updateMeasureModifiers([], announce: false)
        probe.isPicking = true
        probe.updateMeasureModifiers(.shift, announce: false)
        probe.updateMeasureModifiers([], announce: false)
        #expect(probe.showsColorLoupe)
        probe.endLoupeShift()
        #expect(!probe.showsColorLoupe)
        probe.updateMeasureModifiers(.shift, announce: false)
        #expect(probe.showsColorLoupe)
        probe.isPicking = false
        #expect(!probe.showsColorLoupe)
        probe.isPicking = true
        #expect(!probe.showsColorLoupe)
    }
}

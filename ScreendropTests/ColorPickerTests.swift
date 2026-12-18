// The screen Color Picker: its shortcut, its floating palette's colours and what ending a session copies, and reading
// a pixel of a wide-gamut screen as sRGB hex.
import AppKit
import Carbon.HIToolbox
import Foundation
import Testing

@Suite
struct ColorPickerTests {
    /// ⇧⌘7, as the owner's ⇧⌘6 is Siri's; a global row of its own in Settings, with no Beta tag.
    @Test func theShortcutIsShiftCommandSeven() {
        let picker = CaptureHotkeyAction.colorPicker
        #expect(picker.defaultShortcut == HotkeyShortcut(modifiers: [.shift, .command], keyCode: Int(kVK_ANSI_7)))
        #expect(picker.defaultShortcut.displayString == "⇧ ⌘ 7")
        #expect(picker.defaultShortcut.displayTokens.joined() == "⇧⌘7")
        #expect(CaptureHotkeyAction.settingsOrder.contains(picker))
        #expect(picker.isGlobal)
        #expect(!picker.isBeta)
        #expect(picker.title == "Color Picker")
        #expect(Set(CaptureHotkeyAction.allCases.map(\.hotKeyID)).count == CaptureHotkeyAction.allCases.count, "no two share an ID")
    }

    /// Someone who already gave ⇧⌘7 to another row keeps it, and the Color Picker waits for keys of its own.
    @Test func itsDefaultYieldsToKeysAlreadyRecorded() throws {
        let name = "color-picker-keys-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let picker = CaptureHotkeyAction.colorPicker, shift7 = picker.defaultShortcut
        #expect(CaptureHotkeyPreferences.shortcut(for: picker, defaults: defaults) == shift7)
        CaptureHotkeyPreferences.saveShortcut(shift7, for: .window, defaults: defaults)
        #expect(CaptureHotkeyPreferences.defaultTakenBy(picker, defaults: defaults) == .window)
        #expect(CaptureHotkeyPreferences.shortcut(for: picker, defaults: defaults) == nil)
        #expect(CaptureHotkeyPreferences.shortcut(for: .window, defaults: defaults) == shift7)
        #expect(CaptureHotkeyPreferences.conflictingAction(for: shift7, excluding: .window, defaults: defaults) == nil)
        // Its own recorded keys are its own, and a reset gives ⇧⌘7 back once it's free.
        let shift8 = HotkeyShortcut(modifiers: [.shift, .command], keyCode: Int(kVK_ANSI_8))
        CaptureHotkeyPreferences.saveShortcut(shift8, for: picker, defaults: defaults)
        #expect(CaptureHotkeyPreferences.shortcut(for: picker, defaults: defaults) == shift8)
        CaptureHotkeyPreferences.resetToDefault(.window, defaults: defaults)
        CaptureHotkeyPreferences.resetToDefault(picker, defaults: defaults)
        #expect(CaptureHotkeyPreferences.shortcut(for: picker, defaults: defaults) == shift7)
        // The launch clean-up leaves a ⇧⌘7 recorded for another row alone: it isn't that row's default.
        CaptureHotkeyPreferences.saveShortcut(shift7, for: .area, defaults: defaults)
        CaptureHotkeyPreferences.dropStoredDefaults(defaults: defaults)
        #expect(CaptureHotkeyPreferences.shortcut(for: .area, defaults: defaults) == shift7)
        #expect(CaptureHotkeyPreferences.shortcut(for: picker, defaults: defaults) == nil)
    }
    @Test func picksAddInOrderAndARepeatOnlyPointsAtItsStripe() {
        var session = ColorPaletteSession()
        #expect(session.add("#feaa09") == .added(0))
        #expect(session.add("#44657E") == .added(1))
        #expect(session.add("#FEAA09") == .duplicate(0), "the same colour in either case is a repeat")
        #expect(session.colors == ["#FEAA09", "#44657E"])
        #expect(session.add("#E15D01") == .added(2))
    }

    @Test func removingTakesTheLastOrTheOneAsked() {
        var session = ColorPaletteSession()
        for hex in ["#222325", "#44657E", "#A6B8BF"] { session.add(hex) }
        #expect(session.removeLast() == "#A6B8BF")
        #expect(session.remove(at: 0) == "#222325")
        #expect(session.remove(at: 5) == nil)
        #expect(session.colors == ["#44657E"])
        #expect(session.removeLast() == "#44657E")
        #expect(session.removeLast() == nil)
    }

    /// Ending a session copies once: one hex alone, several one per line with no trailing newline, nothing when empty
    /// or unchanged since the last copy, and the whole palette again once it changed.
    @Test func endingCopiesOnlyWhatChanged() {
        var session = ColorPaletteSession()
        #expect(session.clipboardPayloadIfChanged() == nil, "nothing picked, nothing copied")
        session.add("#FEAA09")
        #expect(session.clipboardPayloadIfChanged() == "#FEAA09")
        #expect(session.clipboardPayloadIfChanged() == nil, "unchanged since that copy")
        session.add("#44657e")
        session.add("#222325")
        #expect(session.clipboardPayloadIfChanged() == "#FEAA09\n#44657E\n#222325")
        #expect(session.lastCopiedColors == ["#FEAA09", "#44657E", "#222325"])
        #expect(session.clipboardPayloadIfChanged() == nil)
        _ = session.remove(at: 1)
        #expect(session.clipboardPayloadIfChanged() == "#FEAA09\n#222325", "a removal is a change")
        _ = session.removeLast()
        _ = session.removeLast()
        #expect(session.clipboardPayloadIfChanged() == nil, "emptied: nothing to copy")
    }

    @Test func copyAllCopiesTheCurrentListEvenUnchanged() {
        var session = ColorPaletteSession()
        #expect(session.copyAllPayload() == nil)
        session.add("#A6B8BF")
        #expect(session.copyAllPayload() == "#A6B8BF")
        #expect(session.copyAllPayload() == "#A6B8BF", "Copy All is asked for, so it copies again")
        session.add("#E15D01")
        #expect(session.copyAllPayload() == "#A6B8BF\n#E15D01")
        #expect(session.clipboardPayloadIfChanged() == nil, "Copy All counts as the last copy")
    }

    /// A screen frame comes in the display's own profile, such as Display P3: its pixels are converted to sRGB for
    /// the hex, so an sRGB colour on screen reads as itself within one level per channel. Not always: an 8-bit P3
    /// frame can't hold a saturated colour's near-black channel that finely, and #FEAA09 reads #FEAA07.
    @Test(arguments: ["#0A84FF", "#44657E", "#E15D01"])
    func aDisplayP3FrameReadsAsSRGBHex(_ hex: String) throws {
        let value = try #require(Int(hex.dropFirst(), radix: 16))
        let expected = ((value >> 16) & 255, (value >> 8) & 255, value & 255)
        let p3 = try #require(CGColorSpace(name: CGColorSpace.displayP3))
        let srgb = CGColor(srgbRed: CGFloat(expected.0) / 255, green: CGFloat(expected.1) / 255,
                           blue: CGFloat(expected.2) / 255, alpha: 1)
        let context = try #require(CGContext(data: nil, width: 4, height: 4, bitsPerComponent: 8, bytesPerRow: 0, space: p3,
                                             bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(srgb)
        context.fill(CGRect(x: 0, y: 0, width: 4, height: 4))
        let image = try #require(context.makeImage())
        // The stored values aren't the sRGB ones, so reading them as sRGB would be wrong by more than a level.
        let stored = try #require(srgb.converted(to: p3, intent: .defaultIntent, options: nil)?.components)
        #expect(abs(stored[0] * 255 - CGFloat(expected.0)) > 2 || abs(stored[1] * 255 - CGFloat(expected.1)) > 2
                || abs(stored[2] * 255 - CGFloat(expected.2)) > 2)

        let color = try #require(PixelBuffer(image: image)?.color(x: 1, y: 2))
        #expect(abs(Int(color.red) - expected.0) <= 1)
        #expect(abs(Int(color.green) - expected.1) <= 1)
        #expect(abs(Int(color.blue) - expected.2) <= 1)
        #expect(color.alpha == 255)
    }

    /// Stepping 1 physical pixel on a 2x Retina display visits every odd and even pixel without stalling or skipping.
    @Test func nudgingOnRetinaVisitsEveryPhysicalPixel() throws {
        let bounds = CGSize(width: 100, height: 100)
        let pixels = (width: 200, height: 200)
        var point = CGPoint(x: 10.25, y: 20.25) // pixel (20, 40)
        var xs: [Int] = []
        for _ in 0..<4 {
            point = try #require(PixelLoupeLayout.nudgedPoint(from: point, dx: 1, dy: 0, pixelSize: pixels, in: bounds))
            xs.append(Int((point.x * 2).rounded(.down)))
        }
        #expect(xs == [21, 22, 23, 24])
        for _ in 0..<2 {
            point = try #require(PixelLoupeLayout.nudgedPoint(from: point, dx: -1, dy: 0, pixelSize: pixels, in: bounds))
            xs.append(Int((point.x * 2).rounded(.down)))
        }
        #expect(xs == [21, 22, 23, 24, 23, 22])
        // Clamps cleanly at the top-left corner.
        let corner = try #require(PixelLoupeLayout.nudgedPoint(from: CGPoint(x: 0.25, y: 0.25), dx: -10, dy: -10,
                                                               pixelSize: pixels, in: bounds))
        #expect(corner == CGPoint(x: 0.25, y: 0.25))
    }
}

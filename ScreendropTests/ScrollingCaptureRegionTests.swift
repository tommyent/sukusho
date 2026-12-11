import CoreGraphics
import Testing

/// Snap-ahead around windows in front of the scrolled one: they cut the
/// frames' height short instead of turning snap-ahead off. Display-local
/// top-left points, a 1710x1112 display, the selection in the middle of a
/// browser window that runs to the bottom of the display.
@Suite struct ScrollingCaptureRegionTests {
    private let display = CGRect(x: 0, y: 0, width: 1710, height: 1112)
    private let selection = CGRect(x: 600, y: 400, width: 500, height: 300)
    private let target = (frame: CGRect(x: 300, y: 38, width: 1100, height: 1074), isTarget: true)

    private func matching(inFront: [CGRect]) -> ScrollingCaptureRegion.Matching {
        ScrollingCaptureRegion.matching(selection: selection, display: display,
            frontToBackWindows: inFront.map { (frame: $0, isTarget: false) } + [target])
    }

    @Test("A floating window above the selection's columns stops the frames just under it, on a whole point")
    func obstacleAbove() {
        // A dictation panel at the top centre, as on the user's Mac.
        #expect(matching(inFront: [CGRect(x: 735, y: 34, width: 240, height: 160)])
            == .init(rect: CGRect(x: 600, y: 194, width: 500, height: 918), reason: .clipped, obstacles: [0], target: 1))
        // A fractional edge rounds inward, so none of it is captured.
        #expect(matching(inFront: [CGRect(x: 735, y: 34, width: 240, height: 160.4)]).rect
            == CGRect(x: 600, y: 195, width: 500, height: 917))
    }

    @Test("A floating window below the selection's columns stops the frames just above it")
    func obstacleBelow() {
        #expect(matching(inFront: [CGRect(x: 700, y: 900, width: 200, height: 100)])
            == .init(rect: CGRect(x: 600, y: 38, width: 500, height: 862), reason: .clipped, obstacles: [0], target: 1))
    }

    @Test("A window beside the selection's columns doesn't count")
    func obstacleBeside() {
        // A utility panel at the right edge of the display.
        #expect(matching(inFront: [CGRect(x: 1638, y: 572, width: 72, height: 100)])
            == .init(rect: CGRect(x: 600, y: 38, width: 500, height: 1074), reason: .expanded, obstacles: [], target: 1))
    }

    @Test("A window over the selection itself keeps frames to the selection")
    func obstacleOverSelection() {
        #expect(matching(inFront: [CGRect(x: 650, y: 450, width: 100, height: 100)])
            == .init(rect: selection, reason: .frontNotTarget, obstacles: [0]))
    }

    @Test("The Dock in front of a window that runs behind it stops the frames at its top; the nearest windows win")
    func dockAndNearest() {
        let dock = CGRect(x: 300, y: 1040, width: 1100, height: 72)
        #expect(matching(inFront: [dock])
            == .init(rect: CGRect(x: 600, y: 38, width: 500, height: 1002), reason: .clipped, obstacles: [0], target: 1))
        let near = matching(inFront: [CGRect(x: 735, y: 34, width: 240, height: 160), dock,
                                      CGRect(x: 900, y: 100, width: 300, height: 150), CGRect(x: 600, y: 800, width: 50, height: 50)])
        #expect(near.rect == CGRect(x: 600, y: 250, width: 500, height: 550))
        #expect(near.reason == .clipped && near.obstacles == [0, 1, 2, 3])
    }

    @Test("A window over the whole display (the Dock's, Notification Center's) is neither in front of the selection nor an obstacle")
    func systemOverlays() {
        // The Dock's window in the test VM, and Notification Center's here: the display's own frame, layer 20 or 23.
        #expect(matching(inFront: [display])
            == .init(rect: CGRect(x: 600, y: 38, width: 500, height: 1074), reason: .expanded, obstacles: [], target: 1, ignored: [0]))
        #expect(matching(inFront: [display, CGRect(x: 735, y: 34, width: 240, height: 160), display])
            == .init(rect: CGRect(x: 600, y: 194, width: 500, height: 918), reason: .clipped, obstacles: [1], target: 3, ignored: [0, 2]))
    }

    @Test("At the end of the page the output goes on to the window's bottom, short of its chrome and the Dock")
    func rowsBelowTheSelection() {
        let frames = CGRect(x: 600, y: 38, width: 500, height: 1074)
        let output = ScrollingCaptureRegion.output(selection: selection, matching: frames, scale: 2)
        #expect(output.rows == 724..<1324)
        func below(_ output: ScrollingCaptureOutputRect, _ matching: CGRect, window: CGFloat?, usable: CGFloat) -> Range<Int> {
            ScrollingCaptureRegion.rowsBelow(output: output, matching: matching, windowBottom: window, usableBottom: usable, scale: 2)
        }
        // The window ends at the bottom of the display: the frame rows below the selection, but its
        // bottom chrome (the rim and the rounded corners above it).
        #expect(below(output, frames, window: 1112, usable: 1112) == 1324..<2132)
        // A window that runs past the display's bottom has no chrome on it.
        #expect(below(output, frames, window: 1200, usable: 1112) == 1324..<2148)
        // The Dock's full-display window is left out of `matching`; the visible frame stops above its tiles.
        #expect(below(output, frames, window: 1112, usable: 1040) == 1324..<2004)
        // Frames that are the selection (a window in front of it) have nothing below it.
        let own = ScrollingCaptureRegion.output(selection: selection, matching: selection, scale: 2)
        #expect(below(own, selection, window: nil, usable: 1112).isEmpty)
    }

    @Test("A crop that reaches the window's bottom or right edge stops short of its chrome")
    func pageCropKeepsWindowChromeOut() {
        func pageCrop(selection: CGRect, inFront: [CGRect] = [], target: CGRect? = nil) -> ScrollingCaptureRegion.PageCrop {
            let window = target ?? self.target.frame
            let windows = inFront.map { (frame: $0, isTarget: false) } + [(frame: window, isTarget: true)]
            let matching = ScrollingCaptureRegion.matching(selection: selection, display: display, frontToBackWindows: windows)
            return ScrollingCaptureRegion.pageCrop(selection: selection, matching: matching, windows: windows)
        }
        // Inside the window on both edges: the selection is the crop.
        #expect(pageCrop(selection: CGRect(x: 600, y: 400, width: 500, height: 300))
            == .init(rect: CGRect(x: 600, y: 400, width: 500, height: 300), trimsBottomChrome: false, trimsScrollBar: false))
        // Down to the window's bottom (the window ends at 1112, its chrome 8 pt above that).
        #expect(pageCrop(selection: CGRect(x: 600, y: 800, width: 500, height: 312))
            == .init(rect: CGRect(x: 600, y: 800, width: 500, height: 304), trimsBottomChrome: true, trimsScrollBar: false))
        // Out to the window's right edge (1400), past the 12 pt the scroll bar needs.
        #expect(pageCrop(selection: CGRect(x: 600, y: 400, width: 800, height: 300))
            == .init(rect: CGRect(x: 600, y: 400, width: 788, height: 300), trimsBottomChrome: false, trimsScrollBar: true))
        // Past the window's right edge too: the crop ends at the bar's edge, not the selection's.
        #expect(pageCrop(selection: CGRect(x: 600, y: 400, width: 900, height: 300))
            == .init(rect: CGRect(x: 600, y: 400, width: 788, height: 300), trimsBottomChrome: false, trimsScrollBar: true))
        // A window in front of the selection means no window to keep chrome out of.
        let blocked = CGRect(x: 650, y: 450, width: 100, height: 100)
        #expect(pageCrop(selection: selection, inFront: [blocked])
            == .init(rect: selection, trimsBottomChrome: false, trimsScrollBar: false))
        // A Dock over the window's bottom stops the frames above the chrome: nothing to trim.
        let dock = CGRect(x: 300, y: 1040, width: 1100, height: 72)
        #expect(pageCrop(selection: CGRect(x: 600, y: 700, width: 500, height: 400), inFront: [dock])
            == .init(rect: CGRect(x: 600, y: 700, width: 500, height: 400), trimsBottomChrome: false, trimsScrollBar: false))
    }

    @Test("Bottom crop ends at the chrome boundary for selections just inside or past the window")
    func pageCropNearBottomEdge() {
        let display = CGRect(x: 0, y: 0, width: 1710, height: 1200)
        let windows = [target]
        for maxY in Array(1105...1111) + Array(1113...1120) {
            let selection = CGRect(x: 600, y: 800, width: 500, height: CGFloat(maxY - 800))
            let matching = ScrollingCaptureRegion.matching(selection: selection, display: display,
                                                           frontToBackWindows: windows)
            let crop = ScrollingCaptureRegion.pageCrop(selection: selection, matching: matching, windows: windows)
            #expect(crop.rect.maxY == 1104)
            for scale in [CGFloat(1), 2] {
                #expect(ScrollingCaptureRegion.output(selection: crop.rect, matching: matching.rect,
                                                      scale: scale).rows.count == Int(304 * scale))
            }
        }
    }

    @Test("A window over most but not all of the display still counts")
    func almostWholeDisplay() {
        #expect(matching(inFront: [CGRect(x: 0, y: 30, width: 1710, height: 1082)])
            == .init(rect: selection, reason: .frontNotTarget, obstacles: [0]))
    }

    @Test("Window-clamped scrolling selection rejects desktop, ignores full-display overlays, and clamps half-height windows")
    func windowClampedSelectionTargetsAndClamps() throws {
        // 1440x900 display with 70 pt Dock at bottom and 25 pt menu bar at top (`visibleBounds` = y 70..<875).
        // Half-height Chrome window at display top-left x 100..<1100, y 100..<550 -> view bottom-left y 350..<800.
        let displaySize = CGSize(width: 1440, height: 900)
        let visibleBounds = CGRect(x: 0, y: 70, width: 1440, height: 805)
        let fullOverlay = (frame: CGRect(x: 0, y: 0, width: 1440, height: 900), isTarget: false)
        let chromeTopLeft = (frame: CGRect(x: 100, y: 100, width: 1000, height: 450), isTarget: true)
        let picker = ScrollingCaptureWindowSelection.fromDisplayTopLeft(
            windows: [fullOverlay, chromeTopLeft],
            displaySize: displaySize,
            visibleBounds: visibleBounds
        )

        // Bare desktop outside Chrome returns nil (cannot scroll-capture outside a window).
        #expect(picker.target(at: CGPoint(x: 50, y: 500)) == nil)
        #expect(picker.target(at: CGPoint(x: 500, y: 200)) == nil)

        // Pressing inside Chrome locks to Chrome's bounds, clear of the 8 pt bottom chrome (350 + 8 = 358).
        let target = try #require(picker.target(at: CGPoint(x: 200, y: 720)))
        #expect(target.bounds == CGRect(x: 100, y: 358, width: 1000, height: 442))

        // Dragging past Chrome's right edge and far below Chrome's bottom clamps strictly inside Chrome.
        let clamped = ScrollingCaptureWindowSelection.dragRect(
            from: CGPoint(x: 200, y: 720),
            to: CGPoint(x: 1400, y: 100),
            in: target
        )
        #expect(!clamped.snappedToBottom)
        #expect(clamped.rect == CGRect(x: 200, y: 358, width: 900, height: 362))
    }

    @Test("A horizontal drag snaps to the target window's bottom, while diagonal drags stay normal X-Y boxes")
    func horizontalDragSnapsToWindowBottomAndRespectsObstacles() throws {
        let displaySize = CGSize(width: 1440, height: 900)
        let visibleBounds = CGRect(x: 0, y: 70, width: 1440, height: 805)
        // Chrome runs behind the Dock (top-left y 30..<900 -> view y 0..<870; clamped to Dock at y 70).
        // A small floating panel sits in front of Chrome at the bottom-right (top-left x 800..<1050, y 700..<820 -> view y 80..<200).
        let obstacleTopLeft = (frame: CGRect(x: 800, y: 700, width: 250, height: 120), isTarget: false)
        let chromeTopLeft = (frame: CGRect(x: 100, y: 30, width: 1100, height: 870), isTarget: true)
        let picker = ScrollingCaptureWindowSelection.fromDisplayTopLeft(
            windows: [obstacleTopLeft, chromeTopLeft],
            displaySize: displaySize,
            visibleBounds: visibleBounds
        )
        let target = try #require(picker.target(at: CGPoint(x: 200, y: 760)))
        #expect(target.bounds == CGRect(x: 100, y: 70, width: 1100, height: 800))

        // Horizontal swipe with generous downward drift (dx = 500, dy = 80 < 140, aspect 6.25 >= 2.0)
        // stays locked to the window bottom (Dock at y = 70).
        let horiz = ScrollingCaptureWindowSelection.dragRect(
            from: CGPoint(x: 200, y: 760),
            to: CGPoint(x: 700, y: 680),
            in: target
        )
        #expect(horiz.snappedToBottom)
        #expect(horiz.rect == CGRect(x: 200, y: 70, width: 500, height: 690))
        #expect(ScrollingCaptureWindowSelection.isValidSelection(horiz, in: target))

        // Horizontal swipe overlapping the floating panel's columns stops above the panel (y = 200).
        let blocked = ScrollingCaptureWindowSelection.dragRect(
            from: CGPoint(x: 600, y: 760),
            to: CGPoint(x: 950, y: 750),
            in: target
        )
        #expect(blocked.snappedToBottom)
        #expect(blocked.rect == CGRect(x: 600, y: 200, width: 350, height: 560))
        #expect(ScrollingCaptureWindowSelection.isValidSelection(blocked, in: target))

        // Pulling down past the vertical threshold (dy = 160 >= 140) switches to a normal X-Y box (for split panes / composers).
        let vertical = ScrollingCaptureWindowSelection.dragRect(
            from: CGPoint(x: 200, y: 760),
            to: CGPoint(x: 700, y: 600),
            in: target
        )
        #expect(!vertical.snappedToBottom)
        #expect(vertical.rect == CGRect(x: 200, y: 600, width: 500, height: 160))
        #expect(ScrollingCaptureWindowSelection.isValidSelection(vertical, in: target))

        // A 45-degree short diagonal drag (dx = 60, dy = 55) does NOT snap to the bottom, and is too short (< 120 pt) on release.
        let diag = ScrollingCaptureWindowSelection.dragRect(
            from: CGPoint(x: 200, y: 760),
            to: CGPoint(x: 260, y: 705),
            in: target
        )
        #expect(!diag.snappedToBottom)
        #expect(diag.rect == CGRect(x: 200, y: 705, width: 60, height: 55))
        #expect(!ScrollingCaptureWindowSelection.isValidSelection(diag, in: target))

        // On a short 90 pt tall window, the minimum custom height caps to the window's height (90 pt).
        let shortTarget = ScrollingCaptureWindowSelection.Target(
            bounds: CGRect(x: 100, y: 400, width: 400, height: 90),
            frontObstacles: []
        )
        let shortDrag = ScrollingCaptureWindowSelection.DragResult(
            rect: CGRect(x: 120, y: 400, width: 200, height: 90),
            snappedToBottom: false
        )
        #expect(ScrollingCaptureWindowSelection.isValidSelection(shortDrag, in: shortTarget))
    }

    @Test("Fractional window edges round inward so integral selection rects stay inside the target window")
    func fractionalWindowBoundsRoundInward() throws {
        let displaySize = CGSize(width: 1440, height: 900)
        let visibleBounds = CGRect(x: 0, y: 0, width: 1440, height: 900)
        let fractionalChrome = (frame: CGRect(x: 100.4, y: 100.4, width: 800, height: 500), isTarget: true)
        let picker = ScrollingCaptureWindowSelection.fromDisplayTopLeft(
            windows: [fractionalChrome],
            displaySize: displaySize,
            visibleBounds: visibleBounds
        )
        let target = try #require(picker.target(at: CGPoint(x: 200, y: 600)))
        let dragged = ScrollingCaptureWindowSelection.dragRect(
            from: CGPoint(x: 100.4, y: 700),
            to: CGPoint(x: 1200, y: 702),
            in: target
        )
        #expect(dragged.snappedToBottom)
        // Integral rect in display top-left coordinates stays strictly inside fractionalChrome.frame.
        let topLeft = CGRect(
            x: dragged.rect.minX,
            y: displaySize.height - dragged.rect.maxY,
            width: dragged.rect.width,
            height: dragged.rect.height
        ).integral
        #expect(fractionalChrome.frame.contains(topLeft))
    }

    @Test("Full-screen target windows, non-target floating overlays, and secondary displays resolve cleanly")
    func fullScreenOverlaysAndSecondaryDisplay() throws {
        // 1. Native full-screen target window filling the whole display (with Dock's full-display overlay in front).
        let displaySize = CGSize(width: 1920, height: 1080)
        let fullDisplay = CGRect(origin: .zero, size: displaySize)
        let fullScreenPicker = ScrollingCaptureWindowSelection.fromDisplayTopLeft(
            windows: [(frame: fullDisplay, isTarget: false), (frame: fullDisplay, isTarget: true)],
            displaySize: displaySize,
            visibleBounds: fullDisplay
        )
        let fullTarget = try #require(fullScreenPicker.target(at: CGPoint(x: 400, y: 900)))
        #expect(fullTarget.bounds == CGRect(x: 0, y: 8, width: 1920, height: 1072))

        // 2. Non-target floating overlay (e.g. idle dictation HUD) over Chrome does not block pressing on Chrome,
        //    and tiny layer-0 bubbles (< 80 pt) fall through to the browser window behind them.
        let hudTopLeft = (frame: CGRect(x: 735, y: 34, width: 240, height: 160), isTarget: false)
        let tooltipTopLeft = (frame: CGRect(x: 400, y: 200, width: 60, height: 24), isTarget: true)
        let chromeTopLeft = (frame: CGRect(x: 100, y: 30, width: 1200, height: 900), isTarget: true)
        let overlayPicker = ScrollingCaptureWindowSelection.fromDisplayTopLeft(
            windows: [hudTopLeft, tooltipTopLeft, chromeTopLeft],
            displaySize: displaySize,
            visibleBounds: CGRect(x: 0, y: 0, width: 1920, height: 1055)
        )
        // Point inside the HUD (display top-left y ~100 -> view y ~980) still selects Chrome.
        let underHUD = try #require(overlayPicker.target(at: CGPoint(x: 800, y: 980)))
        #expect(underHUD.bounds == CGRect(x: 100, y: 158, width: 1200, height: 892))
        // Point inside the 60x24 tooltip still selects Chrome.
        let underTooltip = try #require(overlayPicker.target(at: CGPoint(x: 420, y: 870)))
        #expect(underTooltip.bounds == CGRect(x: 100, y: 158, width: 1200, height: 892))

        // 3. Secondary display offset from global origin: screen.frame = (1440, 0, 1920, 1080),
        //    visibleFrame = (1440, 0, 1920, 1055) -> view-local visibleBounds = (0, 0, 1920, 1055).
        let secondaryScreen = CGRect(x: 1440, y: 0, width: 1920, height: 1080)
        let secondaryVisible = CGRect(x: 1440, y: 0, width: 1920, height: 1055)
            .offsetBy(dx: -secondaryScreen.minX, dy: -secondaryScreen.minY)
        let secondaryPicker = ScrollingCaptureWindowSelection.fromDisplayTopLeft(
            windows: [(frame: CGRect(x: 50, y: 25, width: 1000, height: 1055), isTarget: true)],
            displaySize: secondaryScreen.size,
            visibleBounds: secondaryVisible
        )
        let secondaryTarget = try #require(secondaryPicker.target(at: CGPoint(x: 200, y: 900)))
        #expect(secondaryTarget.bounds == CGRect(x: 50, y: 8, width: 1000, height: 1047))
    }
}

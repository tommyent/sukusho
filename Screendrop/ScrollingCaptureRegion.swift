import CoreGraphics
import Foundation

/// All rectangles use the display filter's top-left point coordinates.
nonisolated enum ScrollingCaptureRegion {
    /// The frame area frames are captured from, and why.
    struct Matching: Equatable, Sendable {
        enum Reason: String, Sendable {
            /// The selection's columns over the target window's whole visible height.
            case expanded
            /// As expanded, stopped short of windows in front of the target.
            case clipped
            /// The front-most window over the selection isn't one to scroll
            /// (a floating window covering it, say), so frames stay the selection.
            case frontNotTarget
            /// No single window holds the selection.
            case selectionNotInWindow
        }
        let rect: CGRect
        let reason: Reason
        /// Indexes into the windows passed in: those that clipped the
        /// expansion, or the front window that stopped it.
        let obstacles: [Int]
        /// The window frames were expanded over, when there was one.
        var target: Int? = nil
        /// Windows in front that cover the whole display, left out (see `matching`).
        var ignored: [Int] = []
    }

    /// Frames reach above and below the selection, over the target window's
    /// visible height, so a tall video fits whole in one frame. Windows in
    /// front of the target (floating utilities, the Dock) cut that height
    /// short instead of switching it off: the frames stay display captures
    /// with exact pixels, and never include another app's window.
    static func matching(selection: CGRect, display: CGRect,
                         frontToBackWindows windows: [(frame: CGRect, isTarget: Bool)]) -> Matching {
        // A window covering the whole display (the Dock's, Notification
        // Center's) draws mostly nothing, and whatever it draws lands on the
        // selection too, so it's neither the window over the selection nor an
        // obstacle. Each such window is in front of every app, alpha 1.
        let ignored = windows.indices.filter { windows[$0].frame.contains(display) }
        let considered = windows.indices.filter { !ignored.contains($0) }
        guard let index = considered.first(where: { windows[$0].frame.intersects(selection) }) else {
            return Matching(rect: selection, reason: .selectionNotInWindow, obstacles: [], ignored: ignored)
        }
        guard windows[index].isTarget else {
            return Matching(rect: selection, reason: .frontNotTarget, obstacles: [index], ignored: ignored)
        }
        guard windows[index].frame.contains(selection) else {
            return Matching(rect: selection, reason: .selectionNotInWindow, obstacles: [], ignored: ignored)
        }
        let visible = windows[index].frame.intersection(display)
        var top = visible.minY, bottom = visible.maxY
        var obstacles: [Int] = []
        // Nothing in front touches the selection itself, so each window over
        // its columns is wholly above or below it.
        for i in considered where i < index {
            let window = windows[i]
            guard window.frame.minX < selection.maxX && window.frame.maxX > selection.minX
                && window.frame.minY < visible.maxY && window.frame.maxY > visible.minY else { continue }
            if window.frame.maxY <= selection.minY {
                top = max(top, window.frame.maxY)
            } else {
                bottom = min(bottom, window.frame.minY)
            }
            obstacles.append(i)
        }
        // Whole points, rounded inward, so no edge of a window in front is captured.
        let rect = CGRect(x: selection.minX, y: top.rounded(.up), width: selection.width,
                          height: bottom.rounded(.down) - top.rounded(.up)).intersection(display)
        guard rect.contains(selection) else {
            return Matching(rect: selection, reason: .clipped, obstacles: obstacles, target: index, ignored: ignored)
        }
        return Matching(rect: rect, reason: obstacles.isEmpty ? .expanded : .clipped, obstacles: obstacles,
                        target: index, ignored: ignored)
    }

    static func output(selection: CGRect, matching: CGRect, scale: CGFloat) -> ScrollingCaptureOutputRect {
        let left = Int(((selection.minX - matching.minX) * scale).rounded())
        let top = Int(((selection.minY - matching.minY) * scale).rounded())
        return ScrollingCaptureOutputRect(columns: left..<(left + Int((selection.width * scale).rounded())),
            rows: top..<(top + Int((selection.height * scale).rounded())))
    }

    /// The bottom of a window that is window, not page: the last device-pixel row is lighter than
    /// the page above it (VM, 2026-11-08), and above it the rounded corners cut the page away.
    /// On 27.0 at 2x the corners are 12-15 px wide and 11-28 rows tall at Chrome's bottom edge, over
    /// a near-black desktop: full-page captures showed them as black notches at the left and right
    /// edges (owner's captures, 2026-11-14). Eight points clears the corners and the rim.
    static let windowBottomChrome: CGFloat = 8

    /// The overlay scroll bar macOS draws along the right edge of a window's content while it
    /// scrolls, over the page: 18 device px wide, inset about 2 pt, on 27.0. Twelve points clears it.
    static let windowScrollBar: CGFloat = 12

    /// What of the selection is page: a capture that reaches the target window's bottom chrome
    /// (its rim and rounded corners) or the overlay scroll bar along its right edge stops short of
    /// them. Frames may include both - the crop never does, so no frame's rows can carry either
    /// into the stitched output.
    struct PageCrop: Equatable, Sendable {
        let rect: CGRect
        /// The crop stops above the target window's bottom chrome.
        let trimsBottomChrome: Bool
        /// The crop stops short of the target window's right edge, past the scroll bar.
        let trimsScrollBar: Bool
    }

    static func pageCrop(selection: CGRect, matching: Matching, windows: [(frame: CGRect, isTarget: Bool)]) -> PageCrop {
        var rect = selection
        var trimsBottomChrome = false, trimsScrollBar = false
        // A window a point or so short of holding the selection (drawn that little too wide) still
        // has its chrome to keep out; a window in front of the selection is no page to crop.
        let anchor = matching.target ?? (matching.reason == .selectionNotInWindow
            ? windows.indices.first { windows[$0].isTarget && windows[$0].frame.intersects(selection) } : nil)
        if let target = anchor {
            let window = windows[target].frame
            // The corners are only in the frames when they reach the window's bottom themselves.
            if matching.rect.maxY >= window.maxY - 0.5, rect.maxY > window.maxY - windowBottomChrome {
                let trim = max(0, min(rect.maxY - (window.maxY - windowBottomChrome), rect.height - 8))
                rect.size.height -= trim
                trimsBottomChrome = trim > 0
            }
            if rect.maxX > window.maxX - windowScrollBar {
                let trim = max(0, min(rect.maxX - (window.maxX - windowScrollBar), rect.width - 8))
                rect.size.width -= trim
                trimsScrollBar = trim > 0
            }
        }
        return PageCrop(rect: rect, trimsBottomChrome: trimsBottomChrome, trimsScrollBar: trimsScrollBar)
    }

    /// The frame rows below the selection that the output keeps when auto-scroll reaches the end of
    /// the page: down to the bottom of the frames (the target window's visible bottom, short of windows
    /// in front), `windowBottomChrome` above `windowBottom` (the target window's frame), and no lower
    /// than `usableBottom`, the bottom of the display's visible frame, so the Dock's full-display
    /// window, which `matching` leaves out, never ends up in it.
    static func rowsBelow(output: ScrollingCaptureOutputRect, matching: CGRect, windowBottom: CGFloat?,
                          usableBottom: CGFloat, scale: CGFloat) -> Range<Int> {
        let bottom = Int(((min(matching.maxY, usableBottom, (windowBottom ?? .infinity) - windowBottomChrome)
            - matching.minY) * scale).rounded(.down))
        return output.rows.upperBound..<max(output.rows.upperBound, bottom)
    }
}

extension ScrollingCaptureRegion {
    /// The windows on screen other than this app's, front to back, in the
    /// display's top-left points; `targets` are the ones a region may snap to.
    static func frontToBackWindows(on displayID: CGDirectDisplayID, targets: Set<CGWindowID>)
        -> [(frame: CGRect, isTarget: Bool)] {
        let displayBounds = CGDisplayBounds(displayID)
        let pid = ProcessInfo.processInfo.processIdentifier
        return (CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
            as? [[String: Any]] ?? []).compactMap { info in
                guard let id = info[kCGWindowNumber as String] as? UInt32,
                      info[kCGWindowOwnerPID as String] as? Int32 != pid,
                      (info[kCGWindowAlpha as String] as? Double ?? 1) > 0,
                      let bounds = info[kCGWindowBounds as String] as? [String: Any],
                      let frame = CGRect(dictionaryRepresentation: bounds as CFDictionary) else { return nil }
                return (frame.offsetBy(dx: -displayBounds.minX, dy: -displayBounds.minY), targets.contains(id))
            }
    }
}

/// The exported rectangle inside a larger frame, in integer device pixels.
nonisolated struct ScrollingCaptureOutputRect: Sendable {
    let columns: Range<Int>
    let rows: Range<Int>
}

/// Where the live preview strip goes, in AppKit screen coordinates.
nonisolated enum ScrollingCapturePreviewPlacement {
    /// The least height the strip gets beside a short region, so a long capture stays legible.
    static let minimumHeight: CGFloat = 420
    static let gap: CGFloat = 4

    /// Right of the region, else left of it; nil when neither side has room. It starts at the
    /// region's bottom edge and is at least `minimumHeight` tall where the screen allows,
    /// unless that would run over the bar.
    static func frame(beside rect: CGRect, visible: CGRect, avoiding bar: CGRect?, width: CGFloat) -> CGRect? {
        let x: CGFloat
        if rect.maxX + gap + width <= visible.maxX {
            x = rect.maxX + gap
        } else if rect.minX - gap - width >= visible.minX {
            x = rect.minX - gap - width
        } else {
            return nil
        }
        let bottom = Swift.max(rect.minY, visible.minY)
        let tall = CGRect(x: x, y: bottom, width: width,
                          height: Swift.min(Swift.max(rect.height, minimumHeight), visible.maxY - bottom))
        let short = CGRect(x: x, y: bottom, width: width, height: Swift.min(rect.height, visible.maxY - bottom))
        let frame = bar.map(tall.intersects) == true ? short : tall
        return frame.height >= 80 ? frame : nil
    }
}

/// Clamps Scrolling Capture's drag picker to the target window under `mouseDown` and snaps a
/// horizontal drag (`x1 -> x2` at the chosen top `y`) down to that window's visible bottom.
/// All rectangles and points use AppKit view-local coordinates (bottom-left origin on the display).
nonisolated struct ScrollingCaptureWindowSelection: Sendable {
    static let horizontalSnapMaxDY: CGFloat = 140
    static let horizontalSnapMinDX: CGFloat = 40
    static let horizontalSnapMinAspect: CGFloat = 2.0
    static let minimumSnapHeight: CGFloat = 16
    static let minimumCustomWidth: CGFloat = 40
    static let minimumCustomHeight: CGFloat = 120

    struct Target: Equatable, Sendable {
        /// Usable bounds of the target window in view coordinates (inside `visibleBounds`,
        /// clear of `ScrollingCaptureRegion.windowBottomChrome`).
        let bounds: CGRect
        /// Non-overlay windows in front of this target in view coordinates.
        let frontObstacles: [CGRect]
    }

    struct DragResult: Equatable, Sendable {
        let rect: CGRect
        let snappedToBottom: Bool
    }

    let windows: [(frame: CGRect, isTarget: Bool)]
    let displayBounds: CGRect
    let visibleBounds: CGRect

    /// Converts display-local top-left window frames (from `ScrollingCaptureRegion.frontToBackWindows`)
    /// into AppKit view-local bottom-left coordinates for the picker view.
    static func fromDisplayTopLeft(
        windows: [(frame: CGRect, isTarget: Bool)],
        displaySize: CGSize,
        visibleBounds: CGRect
    ) -> ScrollingCaptureWindowSelection {
        let displayBounds = CGRect(origin: .zero, size: displaySize)
        let flipped = windows.map { window -> (frame: CGRect, isTarget: Bool) in
            let r = window.frame
            let viewRect = CGRect(x: r.minX, y: displaySize.height - r.maxY, width: r.width, height: r.height)
            return (viewRect, window.isTarget)
        }
        return ScrollingCaptureWindowSelection(
            windows: flipped,
            displayBounds: displayBounds,
            visibleBounds: visibleBounds.intersection(displayBounds)
        )
    }

    /// The front-most target app window under `point`, or nil on bare desktop.
    /// Full-display non-target overlays (Dock, Notification Center) are ignored, while display-sized
    /// target windows (native full-screen apps) remain selectable. Non-target floating overlays above
    /// `point` (such as idle dictation/recorder panels) don't block selecting the app window beneath.
    func target(at point: CGPoint) -> Target? {
        let considered = windows.filter { !($0.frame.contains(displayBounds) && !$0.isTarget) }
        guard let index = considered.firstIndex(where: { window in
            guard window.isTarget, window.frame.contains(point) else { return false }
            let visible = window.frame.intersection(visibleBounds)
            return !visible.isNull && visible.width >= 80 && visible.height >= 80
        }) else { return nil }
        let raw = considered[index].frame
        let visible = raw.intersection(visibleBounds)
        let chromeBottom = raw.minY + ScrollingCaptureRegion.windowBottomChrome
        let safeBottom = visible.maxY - chromeBottom >= Self.minimumSnapHeight
            ? max(visible.minY, chromeBottom)
            : visible.minY
        // Round inward to whole points so `.integral` in `ScrollingCapturePresenter` can never
        // spill outside the target window's frame or into a front obstacle.
        let minX = visible.minX.rounded(.up)
        let maxX = visible.maxX.rounded(.down)
        let minY = safeBottom.rounded(.up)
        let maxY = visible.maxY.rounded(.down)
        guard maxX - minX >= Self.minimumSnapHeight, maxY - minY >= Self.minimumSnapHeight else {
            return nil
        }
        let bounds = CGRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
        let obstacles = considered[..<index].map { $0.frame.intersection(visibleBounds) }.filter { !$0.isNull && !$0.isEmpty }
        return Target(bounds: bounds, frontObstacles: obstacles)
    }

    /// Selection rectangle for a drag from `start` to `current` clamped strictly inside `target.bounds`.
    /// When the drag is clearly horizontal (`dx >= 40`, `dy < 140`, `dx >= dy * 2.0`), snaps the
    /// bottom edge to `target.bounds.minY` (stopped short of any front obstacle overlapping the
    /// drag's columns below `start.y`).
    static func dragRect(from start: CGPoint, to current: CGPoint, in target: Target) -> DragResult {
        let b = target.bounds
        let sx = min(max(start.x, b.minX), b.maxX)
        let sy = min(max(start.y, b.minY), b.maxY)
        let cx = min(max(current.x, b.minX), b.maxX)
        let cy = min(max(current.y, b.minY), b.maxY)
        let minX = min(sx, cx), maxX = max(sx, cx)
        let dx = maxX - minX
        let dy = abs(cy - sy)
        if dx >= horizontalSnapMinDX, dy < horizontalSnapMaxDY, dx >= dy * horizontalSnapMinAspect {
            var bottom = b.minY
            for obstacle in target.frontObstacles {
                if obstacle.minX < maxX && obstacle.maxX > minX && obstacle.maxY <= sy {
                    bottom = max(bottom, obstacle.maxY.rounded(.up))
                }
            }
            if sy - bottom >= minimumSnapHeight {
                return DragResult(
                    rect: CGRect(x: minX, y: bottom, width: dx, height: sy - bottom),
                    snappedToBottom: true
                )
            }
        }
        return DragResult(
            rect: CGRect(x: minX, y: min(sy, cy), width: dx, height: dy),
            snappedToBottom: false
        )
    }

    /// Whether a released drag is large enough to start a scrolling capture cleanly.
    /// Snapped horizontal swipes need only `minimumCustomWidth` × `minimumSnapHeight`;
    /// unsnapped custom boxes need at least `minimumCustomHeight` (capped to the window's height).
    static func isValidSelection(_ drag: DragResult, in target: Target) -> Bool {
        guard drag.rect.width >= minimumCustomWidth else { return false }
        if drag.snappedToBottom { return drag.rect.height >= minimumSnapHeight }
        return drag.rect.height >= min(minimumCustomHeight, target.bounds.height)
    }
}

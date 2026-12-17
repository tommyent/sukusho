import AppKit
import Testing

/// The area picker as it is used: the pointer moves, presses and drags over the real view, and what it shows is
/// read back from a rendering of its layers. Nothing here looks at how the view draws, only at what comes out, so
/// it holds for a drawn view and a layered one alike. Written after a build shipped whose picker showed no
/// selection while dragging (its redraw never ran) with every test passing.
@Suite @MainActor struct AreaPickerDragTests {
    static let size = CGSize(width: 800, height: 500)
    static let scale: CGFloat = 2

    /// A picker in a window that is never put on screen.
    static func picker(isScreenshot: Bool = true, confirmTitle: String? = nil) -> (NSWindow, RecordingAreaSelectionView) {
        let window = NSWindow(contentRect: NSRect(origin: CGPoint(x: -30_000, y: -30_000), size: size),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.backgroundColor = .clear
        window.isOpaque = false
        let view = RecordingAreaSelectionView(frame: CGRect(origin: .zero, size: size),
                                              pixelScale: CGSize(width: scale, height: scale), backingScale: scale,
                                              isScreenshot: isScreenshot, hintInset: nil, confirmTitle: confirmTitle)
        window.contentView = view
        window.displayIfNeeded()
        return (window, view)
    }

    static func event(_ type: NSEvent.EventType, at point: CGPoint, in window: NSWindow) -> NSEvent {
        NSEvent.mouseEvent(with: type, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                           windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!
    }

    /// What the picker shows over a clear background, at the display's 2x.
    struct Picture: CustomStringConvertible {
        /// Short, so a failed expectation doesn't print six million bytes.
        var description: String { "Picture(\(width) x \(height) px)" }
        let bytes: [UInt8]
        let width: Int
        let height: Int

        @MainActor init(of view: NSView, after window: NSWindow) {
            window.displayIfNeeded()
            let wide = Int(view.bounds.width * AreaPickerDragTests.scale)
            let high = Int(view.bounds.height * AreaPickerDragTests.scale)
            var rendered = [UInt8](repeating: 0, count: wide * high * 4)
            rendered.withUnsafeMutableBytes { raw in
                let context = CGContext(data: raw.baseAddress, width: wide, height: high, bitsPerComponent: 8,
                                        bytesPerRow: wide * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
                context.scaleBy(x: AreaPickerDragTests.scale, y: AreaPickerDragTests.scale)
                view.layer?.render(in: context)
            }
            width = wide
            height = high
            bytes = rendered
        }

        /// Red (premultiplied) and alpha at a point of the view, whose origin is its bottom left.
        func pixel(_ x: CGFloat, _ y: CGFloat) -> (red: Int, alpha: Int) {
            let column = min(width - 1, max(0, Int(x * AreaPickerDragTests.scale)))
            let row = min(height - 1, max(0, height - 1 - Int(y * AreaPickerDragTests.scale)))
            let i = (row * width + column) * 4
            return (Int(bytes[i]), Int(bytes[i + 3]))
        }

        /// Nothing over the screen here: the area being taken.
        func isClear(_ x: CGFloat, _ y: CGFloat) -> Bool { pixel(x, y).alpha == 0 }
        /// The dim over everything outside the area: black at 28%.
        func isDimmed(_ x: CGFloat, _ y: CGFloat) -> Bool {
            let p = pixel(x, y)
            return (60...85).contains(p.alpha) && p.red < 10
        }
        /// A white line or dot: a guide's hairline, the area's border, a handle.
        func isWhite(_ x: CGFloat, _ y: CGFloat) -> Bool {
            let p = pixel(x, y)
            return p.alpha > 200 && p.red > 180
        }

        /// How many pixels are a label's ground: black at 72% over the dim, darker than the dim and no line's colour.
        var labelPixels: Int {
            var count = 0
            for i in stride(from: 0, to: bytes.count, by: 4) where (190...215).contains(bytes[i + 3]) && bytes[i] < 20 {
                count += 1
            }
            return count
        }
    }

    @Test func theGuidesFollowThePointerBeforeAPress() {
        let (window, view) = Self.picker()
        view.mouseMoved(with: Self.event(.mouseMoved, at: CGPoint(x: 200, y: 150), in: window))
        var picture = Picture(of: view, after: window)
        #expect(picture.isWhite(200.25, 400))
        #expect(picture.isWhite(600, 150.25))
        #expect(picture.isDimmed(450, 350))

        view.mouseMoved(with: Self.event(.mouseMoved, at: CGPoint(x: 300, y: 250), in: window))
        picture = Picture(of: view, after: window)
        #expect(picture.isWhite(300.25, 400))
        #expect(picture.isWhite(600, 250.25))
        #expect(picture.isDimmed(200.25, 400))
        #expect(picture.isDimmed(600, 150.25))
    }

    @Test func aDragShowsItsAreaItsBorderItsSizeAndTheGuidesAtThePointer() {
        let (window, view) = Self.picker()
        var taken: CGRect?
        view.onSelect = { taken = $0 }
        view.mouseMoved(with: Self.event(.mouseMoved, at: CGPoint(x: 400, y: 300), in: window))
        let before = Picture(of: view, after: window)
        #expect(before.isDimmed(450, 350))
        // Only the few pixels where the two guides' outlines cross are that dark.
        #expect(before.labelPixels < 50)

        view.mouseDown(with: Self.event(.leftMouseDown, at: CGPoint(x: 400, y: 300), in: window))
        view.mouseDragged(with: Self.event(.leftMouseDragged, at: CGPoint(x: 600, y: 420), in: window))
        let dragging = Picture(of: view, after: window)
        // The area is a hole in the dim, with a white border on its edge.
        #expect(dragging.isClear(450, 350))
        #expect(dragging.isClear(550, 400))
        #expect(dragging.isDimmed(100, 100))
        #expect(dragging.isDimmed(700, 350))
        #expect(dragging.isWhite(400.25, 350))
        #expect(dragging.isWhite(500, 300.25))
        // The guides are at the pointer, and no longer where the button went down.
        #expect(dragging.isWhite(600.25, 100))
        #expect(dragging.isWhite(100, 420.25))
        #expect(dragging.isDimmed(400.25, 100))
        #expect(dragging.isDimmed(100, 300.25))
        // The size label is up.
        #expect(dragging.labelPixels > 300)

        // A longer drag moves all of it.
        view.mouseDragged(with: Self.event(.leftMouseDragged, at: CGPoint(x: 700, y: 460), in: window))
        let further = Picture(of: view, after: window)
        #expect(further.isClear(650, 440))
        #expect(further.isWhite(700.25, 100))
        #expect(further.isDimmed(600.25, 100))

        view.mouseUp(with: Self.event(.leftMouseUp, at: CGPoint(x: 700, y: 460), in: window))
        #expect(taken == CGRect(x: 400, y: 300, width: 300, height: 160))
    }

    @Test func aRecordingAreaWaitsWithHandlesAfterTheDrag() {
        let (window, view) = Self.picker(isScreenshot: false, confirmTitle: "Record")
        var taken: CGRect?
        view.onSelect = { taken = $0 }
        view.mouseDown(with: Self.event(.leftMouseDown, at: CGPoint(x: 200, y: 150), in: window))
        view.mouseDragged(with: Self.event(.leftMouseDragged, at: CGPoint(x: 500, y: 350), in: window))
        #expect(Picture(of: view, after: window).isClear(350, 250))

        view.mouseUp(with: Self.event(.leftMouseUp, at: CGPoint(x: 500, y: 350), in: window))
        let waiting = Picture(of: view, after: window)
        // Not taken yet: the area stays, with a white dot on each corner (9 pt across, so 3 pt out is inside it).
        #expect(taken == nil)
        #expect(waiting.isClear(350, 250))
        #expect(waiting.isWhite(197.5, 147.5))
        #expect(waiting.isWhite(502.5, 352.5))

        // A corner dragged outward grows the area.
        view.mouseDown(with: Self.event(.leftMouseDown, at: CGPoint(x: 500, y: 350), in: window))
        view.mouseDragged(with: Self.event(.leftMouseDragged, at: CGPoint(x: 600, y: 400), in: window))
        view.mouseUp(with: Self.event(.leftMouseUp, at: CGPoint(x: 600, y: 400), in: window))
        let grown = Picture(of: view, after: window)
        #expect(grown.isClear(560, 380))
        #expect(grown.isWhite(602.5, 402.5))
    }
}

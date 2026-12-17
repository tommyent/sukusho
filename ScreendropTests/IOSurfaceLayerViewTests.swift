import AppKit
import QuartzCore
import Testing

/// The editor's canvas and its wallpaper backdrop show their image through this view. A crop, undoing one, or picking
/// another wallpaper gives the view another surface, and the layer went on showing the one before, stretched into the
/// new image's frame: a cropped capture looked resized, and an undone crop looked zoomed in.
@MainActor
struct IOSurfaceLayerViewTests {
    private func surface(width: Int, height: Int) throws -> PurgeableIOSurface {
        try #require(PurgeableIOSurface(width: width, height: height, colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!))
    }

    @Test func theLayerShowsTheSurfaceItWasGivenLast() throws {
        _ = NSApplication.shared
        // Far off every screen, and never ordered in.
        let window = NSWindow(contentRect: NSRect(x: -30_000, y: -30_000, width: 200, height: 200), styleMask: [.borderless],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let host = NSView(frame: NSRect(x: 0, y: 0, width: 200, height: 200))
        host.wantsLayer = true
        window.contentView = host
        let view = IOSurfaceLayerView.SurfaceView(frame: NSRect(x: 0, y: 0, width: 120, height: 80))
        host.addSubview(view)
        func shown() -> AnyObject? {
            window.displayIfNeeded()
            CATransaction.flush()
            return view.layer?.contents as AnyObject?
        }

        let whole = try surface(width: 12, height: 8)
        view.show(whole, gravity: .resize)
        #expect(shown() === whole.surface)

        // The crop: a smaller image takes its place.
        let cropped = try surface(width: 6, height: 5)
        view.show(cropped, gravity: .resize)
        #expect(shown() === cropped.surface, "the layer still shows the image from before the crop")
        // Undo brings the first back.
        view.show(whole, gravity: .resize)
        #expect(shown() === whole.surface)

        // A derived image drawn over it (the progressive blur's) hides the layer's own, and showing it again brings it back.
        view.show(whole, gravity: .resize, drawsContents: false)
        #expect(shown() == nil)
        view.show(whole, gravity: .resizeAspectFill, drawsContents: true)
        #expect(shown() === whole.surface)
        #expect(view.layer?.contentsGravity == .resizeAspectFill)

        view.show(nil, gravity: .resize, drawsContents: false)
        #expect(shown() == nil)
    }

    /// The wallpaper's Dim was a SwiftUI overlay on this view, and on screen it came and went with the order of the
    /// window's layers (two seconds after the editor opened the photo was undimmed, and a later click dimmed it
    /// again). The view lays it over the photo itself, as a subview that covers it.
    @Test func theViewLaysTheDimOverItsOwnSurface() throws {
        _ = NSApplication.shared
        let view = IOSurfaceLayerView.SurfaceView(frame: NSRect(x: 0, y: 0, width: 120, height: 80))
        let photo = try surface(width: 12, height: 8)
        let ground = NSColor(srgbRed: 0.2, green: 0.4, blue: 0.6, alpha: 1)
        func dimColor() -> [CGFloat]? {
            guard let dim = view.dimView, !dim.isHidden else { return nil }
            return dim.layer?.backgroundColor?.converted(to: CGColorSpace(name: CGColorSpace.sRGB)!, intent: .defaultIntent,
                                                         options: nil)?.components?.map { ($0 * 100).rounded() / 100 }
        }

        view.show(photo, gravity: .resizeAspectFill)
        #expect(dimColor() == nil, "no Dim was asked for")

        view.show(photo, gravity: .resizeAspectFill, dimming: .init(color: ground, opacity: 0.5))
        #expect(dimColor() == [0.2, 0.4, 0.6, 0.5])
        #expect(view.subviews.last === view.dimView)
        #expect(view.dimView?.frame == view.bounds)
        #expect(view.layer?.contents as AnyObject? === photo.surface, "the photo is still shown under it")

        // The window is resized: the Dim still covers the photo.
        view.setFrameSize(NSSize(width: 300, height: 200))
        #expect(view.dimView?.frame == NSRect(x: 0, y: 0, width: 300, height: 200))

        // The slider moves with the same photo up.
        view.show(photo, gravity: .resizeAspectFill, dimming: .init(color: ground, opacity: 0.8))
        #expect(dimColor() == [0.2, 0.4, 0.6, 0.8])
        // A ground that is itself see-through keeps its own share.
        view.show(photo, gravity: .resizeAspectFill, dimming: .init(color: ground.withAlphaComponent(0.5), opacity: 0.5))
        #expect(dimColor() == [0.2, 0.4, 0.6, 0.25])

        view.show(photo, gravity: .resizeAspectFill, dimming: .init(color: ground, opacity: 0))
        #expect(dimColor() == nil, "Dim at zero draws nothing")
        view.show(photo, gravity: .resizeAspectFill, dimming: .init(color: ground, opacity: 0.3))
        #expect(dimColor() == [0.2, 0.4, 0.6, 0.3])
        #expect(view.subviews.count == 1)
        // Never in the way of the pointer.
        #expect(view.hitTest(NSPoint(x: 10, y: 10)) == nil)
    }
}

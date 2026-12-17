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
}

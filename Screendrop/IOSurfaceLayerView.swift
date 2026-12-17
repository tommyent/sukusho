import AppKit
import QuartzCore
import SwiftUI

/// Shows a `PurgeableIOSurface` as its layer's contents: Core Animation draws the surface itself and keeps no copy
/// (a `CGImage` given to SwiftUI or a layer is copied once more). It counts as one of the surface's visible holders
/// while its window is on screen and not covered, so a surface nobody can see is volatile and costs nothing until
/// the kernel needs the memory; coming back, an untouched surface shows at once and a purged one is refilled first.
struct IOSurfaceLayerView: NSViewRepresentable {
    let surface: PurgeableIOSurface
    var gravity: CALayerContentsGravity = .resize
    /// When false, participates in window visibility/occlusion tracking without assigning `layer.contents`
    /// (used when SwiftUI `Image` renders a blurred or derived view backed by `surface`).
    var drawsContents = true

    func makeNSView(context: Context) -> SurfaceView {
        let view = SurfaceView()
        view.show(surface, gravity: gravity, drawsContents: drawsContents)
        return view
    }

    func updateNSView(_ view: SurfaceView, context: Context) {
        view.show(surface, gravity: gravity, drawsContents: drawsContents)
    }

    static func dismantleNSView(_ view: SurfaceView, coordinator: ()) {
        view.show(nil, gravity: .resize, drawsContents: false)
    }

    final class SurfaceView: NSView {
        private let holder = SurfaceHolder()
        private var drawsContents = true
        private var observers: [NSObjectProtocol] = []
        /// Runs only while AppKit calls the window visible but other windows cover all of it (`WindowCoverage`):
        /// nothing tells the app when they move away, so it looks again each second.
        private var coverCheck: Timer?

        override init(frame: NSRect) {
            super.init(frame: frame)
            wantsLayer = true
            layerContentsRedrawPolicy = .never
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

        override var wantsUpdateLayer: Bool { true }
        // Pointer events belong to the canvas's gestures and the workspace beneath.
        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func updateLayer() { applyContents() }

        /// Gives the layer the surface held now. With `layerContentsRedrawPolicy = .never` AppKit calls
        /// `updateLayer()` for the first display only and ignores `needsDisplay` after it, so `show` calls this itself:
        /// left to AppKit, the layer kept the surface from before a crop, stretched into the cropped image's frame.
        private func applyContents() {
            guard let layer else { return }
            guard drawsContents else {
                layer.contents = nil
                return
            }
            // Smooth when zoomed in and mipmapped when shrunk, as SwiftUI's resizable image is. The `.resize`
            // gravities scale the surface to the layer's bounds, so `contentsScale` plays no part in sharpness.
            layer.magnificationFilter = .linear
            layer.minificationFilter = .trilinear
            layer.contents = holder.surface?.surface
        }

        func show(_ newSurface: PurgeableIOSurface?, gravity: CALayerContentsGravity, drawsContents: Bool = true) {
            if layer?.contentsGravity != gravity { layer?.contentsGravity = gravity }
            let drawChanged = self.drawsContents != drawsContents
            self.drawsContents = drawsContents
            guard newSurface !== holder.surface || drawChanged else { return }
            holder.hold(newSurface)
            // Counted as visible first, so a purged surface is refilled before the layer reads it.
            updateVisibility()
            applyContents()
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            observers.forEach(NotificationCenter.default.removeObserver)
            observers = []
            if let window {
                let center = NotificationCenter.default
                let update: @Sendable (Notification) -> Void = { [weak self] _ in
                    MainActor.assumeIsolated { self?.updateVisibility() }
                }
                observers = [
                    center.addObserver(forName: NSWindow.didChangeOcclusionStateNotification, object: window,
                                       queue: .main, using: update),
                    center.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil,
                                       queue: .main, using: update),
                    // Another app's windows come forward as it activates; look once they have.
                    center.addObserver(forName: NSApplication.didResignActiveNotification, object: nil,
                                       queue: .main) { [weak self] _ in
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { self?.updateVisibility() }
                    }
                ]
            }
            updateVisibility()
        }

        private func updateVisibility() {
            var covered = false
            let showing = WindowCoverage.isShowing(
                occlusionVisible: window?.occlusionState.contains(.visible) == true,
                appIsActive: NSApp.isActive
            ) {
                covered = WindowCoverage.isCovered(
                    windowNumber: window?.windowNumber ?? 0,
                    ownOpaqueWindows: Set(NSApp.windows.lazy.filter(\.isOpaque).map(\.windowNumber)))
                return covered
            }
            setCoverCheck(covered && holder.surface != nil)
            if holder.setShowing(showing), drawsContents, let layer {
                // Refilled in place: the same surface object, so Core Animation must be told to read it again.
                layer.contents = nil
                layer.contents = holder.surface?.surface
            }
        }

        private func setCoverCheck(_ on: Bool) {
            guard on != (coverCheck != nil) else { return }
            coverCheck?.invalidate()
            coverCheck = nil
            guard on else { return }
            let timer = Timer(timeInterval: 1, repeats: true) { [weak self] timer in
                MainActor.assumeIsolated {
                    guard let self else { return timer.invalidate() }
                    self.updateVisibility()
                }
            }
            timer.tolerance = 0.5
            RunLoop.main.add(timer, forMode: .common)
            coverCheck = timer
        }

        isolated deinit {
            observers.forEach(NotificationCenter.default.removeObserver)
            coverCheck?.invalidate()
        }
    }
}

import AppKit
import QuartzCore
import SwiftUI

/// Shows a `PurgeableIOSurface` as its layer's contents: Core Animation draws the surface itself and keeps no copy
/// (a `CGImage` given to SwiftUI or a layer is copied once more). It counts as one of the surface's visible holders
/// while its window is on screen and not covered, so a surface nobody can see is volatile and costs nothing until
/// the kernel needs the memory; coming back, an untouched surface shows at once and a purged one once it is decoded
/// again, off the main thread, with its `standIn`, or nothing if it has none, in its place until then.
struct IOSurfaceLayerView: NSViewRepresentable {
    let surface: PurgeableIOSurface
    var gravity: CALayerContentsGravity = .resize
    /// When false, participates in window visibility/occlusion tracking without assigning `layer.contents`
    /// (used when SwiftUI `Image` renders a blurred or derived view backed by `surface`).
    var drawsContents = true
    /// A color the view lays over the surface itself (the wallpaper's Dim). As a SwiftUI overlay it came and went:
    /// SwiftUI draws a plain fill into a layer of its own beside this view's, and AppKit put this view's layer back
    /// over it whenever the window's views were rearranged, until SwiftUI next laid its layers out.
    var dimming: Dimming? = nil
    /// Runs when purged pixels have been decoded again, for whatever else draws from the surface.
    var onRefill: @MainActor () -> Void = {}

    struct Dimming: Equatable {
        /// May be a color that differs in light and dark; the view reads it in its own appearance.
        var color: NSColor
        var opacity: Double
    }

    func makeNSView(context: Context) -> SurfaceView {
        let view = SurfaceView()
        view.onRefill = onRefill
        view.show(surface, gravity: gravity, drawsContents: drawsContents, dimming: dimming)
        return view
    }

    func updateNSView(_ view: SurfaceView, context: Context) {
        view.onRefill = onRefill
        view.show(surface, gravity: gravity, drawsContents: drawsContents, dimming: dimming)
    }

    static func dismantleNSView(_ view: SurfaceView, coordinator: ()) {
        view.show(nil, gravity: .resize, drawsContents: false)
    }

    final class SurfaceView: NSView {
        private let holder = SurfaceHolder()
        var onRefill: @MainActor () -> Void = {}
        private var drawsContents = true
        private var dimming: Dimming?
        /// A subview, so it is over the layer's contents whatever order the window's other layers are in.
        private(set) var dimView: NSView?
        private var observers: [NSObjectProtocol] = []
        /// Runs only while AppKit calls the window visible but other windows cover all of it (`WindowCoverage`):
        /// nothing tells the app when they move away, so it looks again each second.
        private var coverCheck: Timer?

        override init(frame: NSRect) {
            super.init(frame: frame)
            wantsLayer = true
            layerContentsRedrawPolicy = .never
            holder.onRefill = { [weak self] in
                self?.retakeContents()
                self?.onRefill()
            }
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
            layer.contents = holder.layerContents
        }

        /// Refilled in place, it is the same surface object, so Core Animation must be told to read it again.
        private func retakeContents() {
            layer?.contents = nil
            applyContents()
        }

        func show(_ newSurface: PurgeableIOSurface?, gravity: CALayerContentsGravity, drawsContents: Bool = true,
                  dimming: Dimming? = nil) {
            if layer?.contentsGravity != gravity { layer?.contentsGravity = gravity }
            if self.dimming != dimming {
                self.dimming = dimming
                applyDimming()
            }
            let drawChanged = self.drawsContents != drawsContents
            self.drawsContents = drawsContents
            guard newSurface !== holder.surface || drawChanged else { return }
            holder.hold(newSurface)
            // Counted as visible first, so the layer doesn't show a purged surface before it is refilled.
            updateVisibility()
            applyContents()
        }

        private func applyDimming() {
            guard let dimming, dimming.opacity > 0 else {
                dimView?.isHidden = true
                return
            }
            let view = dimView ?? {
                let view = NSView(frame: bounds)
                view.wantsLayer = true
                view.autoresizingMask = [.width, .height]
                addSubview(view)
                dimView = view
                return view
            }()
            view.isHidden = false
            effectiveAppearance.performAsCurrentDrawingAppearance {
                let color = dimming.color.cgColor
                view.layer?.backgroundColor = color.copy(alpha: color.alpha * dimming.opacity)
            }
        }

        override func viewDidChangeEffectiveAppearance() {
            super.viewDidChangeEffectiveAppearance()
            applyDimming()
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
            if holder.setShowing(showing) { retakeContents() }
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

import AppKit
import SwiftUI

/// Native magnification recognition owns the pinch lifecycle. The event monitor
/// handles scrolling only; it never interprets magnification events or phases.
struct AnnotationCanvasInputHandler: NSViewRepresentable {
    let tracksPointer: Bool
    /// The tool dock's width, read as the pointer moves: it floats over the canvas's top centre.
    let dockWidth: () -> CGFloat
    let onPointerMove: (CGPoint?) -> Void
    let onPan: (CGFloat, CGFloat) -> Void
    let onZoom: (CGFloat, CGPoint) -> Void
    let onBeginPinch: (CGPoint) -> Void
    let onPinch: (CGFloat) -> Void
    let onEndPinch: () -> Void

    func makeNSView(context: Context) -> InputView {
        let view = InputView()
        updateNSView(view, context: context)
        return view
    }

    func updateNSView(_ view: InputView, context: Context) {
        view.dockWidth = dockWidth
        view.onPointerMove = onPointerMove
        view.onPan = onPan
        view.onZoom = onZoom
        view.onBeginPinch = onBeginPinch
        view.onPinch = onPinch
        view.onEndPinch = onEndPinch
        view.setTracksPointer(tracksPointer)
    }

    static func dismantleNSView(_ view: InputView, coordinator: ()) { view.detach() }

    final class InputView: NSView, NSGestureRecognizerDelegate {
        var dockWidth: () -> CGFloat = { 0 }
        var onPointerMove: ((CGPoint?) -> Void)?
        var onPan: ((CGFloat, CGFloat) -> Void)?
        var onZoom: ((CGFloat, CGPoint) -> Void)?
        var onBeginPinch: ((CGPoint) -> Void)?
        var onPinch: ((CGFloat) -> Void)?
        var onEndPinch: (() -> Void)?

        private lazy var magnifier: NSMagnificationGestureRecognizer = {
            let recognizer = NSMagnificationGestureRecognizer(target: self, action: #selector(magnifyCanvas(_:)))
            recognizer.delegate = self
            return recognizer
        }()
        private var scrollMonitor: Any?
        private var mouseMovedMonitor: Any?
        private var tracksPointer = false
        private var suppressScrollMomentum = false

        override var isFlipped: Bool { true }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            detach()
            guard let root = window?.contentView else { return }
            // A recognizer observes its view and descendants. The transparent
            // input view is a background sibling, so attach to their ancestor
            // and restrict recognition to this canvas in the delegate.
            root.addGestureRecognizer(magnifier)
            scrollMonitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { [weak self] event in
                self?.handleScroll(event) ?? event
            }
            updatePointerMonitor(syncImmediately: tracksPointer)
        }

        func setTracksPointer(_ enabled: Bool) {
            let changed = enabled != tracksPointer
            tracksPointer = enabled
            updatePointerMonitor(syncImmediately: changed && enabled)
        }

        private func updatePointerMonitor(syncImmediately: Bool) {
            guard tracksPointer, let window else {
                if let mouseMovedMonitor { NSEvent.removeMonitor(mouseMovedMonitor) }
                mouseMovedMonitor = nil
                return
            }
            // Remote desktop sessions can deliver mouseMoved without re-triggering
            // SwiftUI's NSTrackingArea after clicking the floating tool dock.
            window.acceptsMouseMovedEvents = true
            if mouseMovedMonitor == nil {
                mouseMovedMonitor = NSEvent.addLocalMonitorForEvents(matching: .mouseMoved) { [weak self] event in
                    self?.handleMouseMoved(event)
                    return event
                }
            }
            if syncImmediately {
                let point = convert(window.mouseLocationOutsideOfEventStream, from: nil)
                if isCanvasPoint(point) {
                    DispatchQueue.main.async { [weak self] in
                        guard let self, self.tracksPointer, let currentWindow = self.window else { return }
                        let current = self.convert(currentWindow.mouseLocationOutsideOfEventStream, from: nil)
                        if self.isCanvasPoint(current) { self.onPointerMove?(current) }
                    }
                }
            }
        }

        private func isCanvasPoint(_ point: CGPoint) -> Bool {
            guard bounds.contains(point) else { return false }
            // Over the dock, an image zoomed in under it isn't hovered: the dock's own hover and cursor win, as they
            // did before this monitor, when SwiftUI's hover ended at the dock's edge.
            let width = dockWidth()
            let dock = CGRect(x: bounds.midX - width / 2, y: AnnotationToolDock.topPadding, width: width,
                              height: AnnotationToolDock.height)
            return !dock.contains(point)
        }

        private func handleMouseMoved(_ event: NSEvent) {
            guard tracksPointer, let window, event.window == window, window.isKeyWindow else { return }
            let point = convert(event.locationInWindow, from: nil)
            onPointerMove?(isCanvasPoint(point) ? point : nil)
        }

        func detach() {
            magnifier.view?.removeGestureRecognizer(magnifier)
            if let scrollMonitor { NSEvent.removeMonitor(scrollMonitor) }
            scrollMonitor = nil
            if let mouseMovedMonitor { NSEvent.removeMonitor(mouseMovedMonitor) }
            mouseMovedMonitor = nil
            onEndPinch?()
            suppressScrollMomentum = false
        }

        deinit {
            if let scrollMonitor { NSEvent.removeMonitor(scrollMonitor) }
            if let mouseMovedMonitor { NSEvent.removeMonitor(mouseMovedMonitor) }
        }

        func gestureRecognizerShouldBegin(_ gestureRecognizer: NSGestureRecognizer) -> Bool {
            guard let window, window.isKeyWindow, !(window.firstResponder is NSTextView) else { return false }
            return bounds.contains(convert(window.mouseLocationOutsideOfEventStream, from: nil))
        }

        @objc private func magnifyCanvas(_ recognizer: NSMagnificationGestureRecognizer) {
            switch recognizer.state {
            case .began:
                guard let window else { return }
                let anchor = convert(window.mouseLocationOutsideOfEventStream, from: nil)
                suppressScrollMomentum = true
                onBeginPinch?(anchor)
                onPinch?(AnnotationCanvasViewport.pinchFactor(for: recognizer.magnification))
            case .changed:
                onPinch?(AnnotationCanvasViewport.pinchFactor(for: recognizer.magnification))
            case .ended:
                onPinch?(AnnotationCanvasViewport.pinchFactor(for: recognizer.magnification))
                onEndPinch?()
            case .cancelled, .failed:
                onEndPinch?()
            default:
                break
            }
        }

        private func handleScroll(_ event: NSEvent) -> NSEvent? {
            guard let window, event.window == window, window.isKeyWindow,
                  !(window.firstResponder is NSTextView) else { return event }
            let anchor = convert(event.locationInWindow, from: nil)
            guard bounds.contains(anchor) else { return event }
            guard magnifier.state != .began, magnifier.state != .changed else { return nil }
            if suppressScrollMomentum {
                if !event.momentumPhase.isEmpty { return nil }
                if event.phase.contains(.began) || !event.hasPreciseScrollingDeltas {
                    suppressScrollMomentum = false
                } else {
                    return nil
                }
            }
            if event.modifierFlags.intersection([.command, .option]).isEmpty {
                onPan?(event.scrollingDeltaX, event.scrollingDeltaY)
            } else {
                onZoom?(exp(event.scrollingDeltaY * 0.0025), anchor)
            }
            return nil
        }
    }
}

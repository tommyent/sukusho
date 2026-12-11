//
//  ScrollingCaptureAutoScroll.swift
//  Screendrop
//

import AppKit

/// Scrolls the region of a Scrolling Capture a step at a time, paced by
/// `AutoScrollPacer` from what was actually stitched.
///
/// Steps are posted as pixel scroll events at a point in the region, tagged
/// so the monitors here can tell them from the user's own scrolling. The
/// pointer is never moved. Scrolling by hand or clicking/dragging outside the
/// bar hands the session back; plain pointer movement does not. A frame that
/// doesn't fit pauses the steps until one is placed again, or hands back if
/// the view stays stuck (at rest or animating); the end of the page finishes
/// the capture, as Done does, and so does the height limit (the presenter's).
/// No key is watched.
/// Watching scrolling needs no permission; only posting does.
final class ScrollingCaptureAutoScroller {
    struct State {
        /// The stitched height, in captured pixels.
        let height: Int
        /// The display time of the newest frame taken, on the stream's clock.
        let lastFrameTime: TimeInterval
        /// The newest stream sample time (idle and identical frames included).
        let lastSampleTime: TimeInterval
        /// The latest frame doesn't fit: no steps until one is placed.
        let isWaiting: Bool
        /// The display time of the first skipped frame in the current waiting run.
        let waitingSince: TimeInterval
        /// False once the height limit is reached and when the session has ended.
        let canContinue: Bool
    }

    /// A step is a quarter of the region's height, 40-240 pt. For regions
    /// 160 pt and taller that's at most a quarter, so the pacer's three steps
    /// without progress stay within three quarters of a region; smaller regions step 40 pt,
    /// a bigger share, so fewer steps fit before frames stop overlapping. The
    /// floor keeps a small region from crawling.
    private static let stepFraction: CGFloat = 0.25
    private static let stepRange: ClosedRange<CGFloat> = 40...240
    /// Marks auto-scroll's own scroll events.
    private static let eventTag: Int64 = 0x5344_4153
    private static let pollInterval: Duration = .milliseconds(30)

    /// Where steps are posted, in Quartz coordinates: the region's centre, then the middle of its
    /// top and bottom quarters. A step that moves nothing stitched is followed by one at the next
    /// point, as an inner scroller under this one (MDN's example boxes) takes the steps while the
    /// page stands still; steps stay at the point that moved the page.
    private let points: [CGPoint]
    private var point = 0
    private let stepPoints: Int32
    private let stepPixels: Int
    private let state: () -> State
    private let bar: () -> CGRect?
    private let onStop: () -> Void
    private let onEndOfPage: () -> Void
    /// Nil before the first step (and when stopped).
    private var pacer: AutoScrollPacer?
    private var monitors: [Any] = []
    private var poller: Task<Void, Never>?
    /// When `start()` ran, on the stream's clock: a pause it starts in is timed from here.
    private var startedAt: TimeInterval = 0
    private(set) var isRunning = false

    /// `region` is the selection in AppKit screen coordinates. `onEndOfPage`
    /// runs after the session is handed back, to finish the capture.
    init(region: CGRect, scale: CGFloat, state: @escaping () -> State,
         bar: @escaping () -> CGRect?, onStop: @escaping () -> Void, onEndOfPage: @escaping () -> Void) {
        // Quartz flips AppKit's y about the main display's height.
        let flip = CGDisplayBounds(CGMainDisplayID()).height
        points = [region.midY, region.maxY - region.height / 8, region.minY + region.height / 8]
            .map { CGPoint(x: region.midX, y: flip - $0) }
        let maxConfirmable = max(8, (region.height * 0.5).rounded())
        let step = min(max((region.height * Self.stepFraction).rounded(), Self.stepRange.lowerBound), Self.stepRange.upperBound, maxConfirmable)
        stepPoints = Int32(step)
        stepPixels = Int((step * scale).rounded())
        self.state = state
        self.bar = bar
        self.onStop = onStop
        self.onEndOfPage = onEndOfPage
        installMonitors()
    }

    /// Posting scroll events to another app needs the Accessibility
    /// permission; the caller checks it first. The first step goes out on the
    /// first poll.
    func start() {
        guard !isRunning, state().canContinue else { return }
        isRunning = true
        startedAt = ScrollingCaptureSampleTiming.now()
        poller = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: Self.pollInterval)
                guard !Task.isCancelled else { break }
                self?.tick()
            }
        }
    }

    /// Hands the session back to the user. Nothing to put back: the pointer
    /// was never moved.
    func stop() {
        guard isRunning else { return }
        isRunning = false
        poller?.cancel()
        poller = nil
        pacer = nil
        onStop()
    }

    /// Ends the session: stops scrolling and removes the monitors.
    func invalidate() {
        stop()
        for monitor in monitors { NSEvent.removeMonitor(monitor) }
        monitors = []
    }

    private func tick() {
        guard isRunning else { return }
        let current = state()
        guard current.canContinue else { return stop() }
        let now = ScrollingCaptureSampleTiming.now()
        // A frame that doesn't fit pauses the steps without wiping the pacer's
        // end-of-page progress: intermittent skips at the bottom still finish,
        // while a prolonged skip (still or animating) hands the session back.
        guard !current.isWaiting else {
            pacer?.pause(at: now)
            if AutoScrollPacer.hasLostTrack(lastFrameTime: max(current.lastFrameTime, startedAt),
                                            waitingSince: max(current.waitingSince, startedAt),
                                            now: now) {
                stop()
            }
            return
        }
        guard var pacer else {
            self.pacer = AutoScrollPacer(stepPixels: stepPixels, height: current.height, now: now)
            return post()
        }
        pacer.resume(at: now)
        let action = pacer.update(height: current.height, lastFrameTime: current.lastFrameTime,
                                  lastSampleTime: current.lastSampleTime, now: now)
        self.pacer = pacer
        switch action {
        case .step: post()
        case .stepElsewhere:
            point = (point + 1) % points.count
            post()
        case .endOfPage:
            stop()
            onEndOfPage()
        case .wait: break
        }
    }

    private func post() {
        // Pixel units scroll the same distance in every app. A negative
        // delta moves the content up, as scrolling down a page does.
        let event = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1,
                            wheel1: -stepPoints, wheel2: 0, wheel3: 0)
        event?.location = points[point]
        event?.setIntegerValueField(.eventSourceUserData, value: Self.eventTag)
        event?.post(tap: .cghidEventTap)
    }

    private func installMonitors() {
        let mask: NSEvent.EventTypeMask = [
            .scrollWheel,
            .leftMouseDown, .rightMouseDown, .otherMouseDown,
            .leftMouseDragged, .rightMouseDragged, .otherMouseDragged
        ]
        if let monitor = NSEvent.addGlobalMonitorForEvents(matching: mask, handler: { [weak self] event in
            self?.handle(event)
        }) {
            monitors.append(monitor)
        }
        if let monitor = NSEvent.addLocalMonitorForEvents(matching: mask, handler: { [weak self] event in
            self?.handle(event)
            return event
        }) {
            monitors.append(monitor)
        }
    }

    private func handle(_ event: NSEvent) {
        guard isRunning else { return }
        let input: AutoScrollPacer.UserInput
        switch event.type {
        case .scrollWheel:
            let isOwn = event.cgEvent?.getIntegerValueField(.eventSourceUserData) == Self.eventTag
            input = isOwn ? .ownScroll : .manualScroll
        case .leftMouseDown, .rightMouseDown, .otherMouseDown:
            input = .pointerDown(inBar: bar()?.contains(NSEvent.mouseLocation) == true)
        case .leftMouseDragged, .rightMouseDragged, .otherMouseDragged:
            input = .pointerDragged(inBar: bar()?.contains(NSEvent.mouseLocation) == true)
        default:
            return
        }
        if AutoScrollPacer.shouldHandBack(for: input) { stop() }
    }
}

import Testing

@Suite struct AutoScrollPacerTests {
    /// A pacer whose first step was posted at t = 10 s, 100 px per step.
    private func pacer() -> AutoScrollPacer { AutoScrollPacer(stepPixels: 100, height: 1000, now: 10) }

    @Test("Nothing happens until a frame shown after the step reaches the engine")
    func waitsForFreshFrame() {
        var p = pacer()
        // Stitched height may already include rows from frames shown before the step.
        #expect(p.update(height: 1100, lastFrameTime: 9.9, now: 10.2) == .wait)
        #expect(p.update(height: 1100, lastFrameTime: 10.05, now: 10.2) == .step)
        // The next step waits again for a frame after it.
        #expect(p.update(height: 1300, lastFrameTime: 10.05, now: 10.25) == .wait)
    }

    @Test("A full step stitched posts the next at once, without waiting to settle")
    func fullStep() {
        var p = pacer()
        #expect(p.update(height: 1050, lastFrameTime: 10.1, now: 10.12) == .wait)
        #expect(p.update(height: 1100, lastFrameTime: 10.15, now: 10.17) == .step)
    }

    @Test("After the view settles, any part of a step carries on: only steps that moved nothing end the page")
    func partialSteps() {
        var most = pacer()
        #expect(most.update(height: 1060, lastFrameTime: 10.1, now: 10.3) == .wait)
        #expect(most.update(height: 1060, lastFrameTime: 10.1, now: 10.1 + AutoScrollPacer.settleTime) == .step)
        // The last of the page: a short step is progress, then three steps move nothing, each at another point.
        var end = pacer()
        #expect(end.update(height: 1030, lastFrameTime: 10.1, now: 10.5) == .step)
        #expect(end.update(height: 1030, lastFrameTime: 10.1, now: 10.5 + AutoScrollPacer.responseTime) == .stepElsewhere)
        #expect(end.update(height: 1030, lastFrameTime: 10.1, now: 10.5 + 2 * AutoScrollPacer.responseTime) == .stepElsewhere)
        #expect(end.update(height: 1030, lastFrameTime: 10.1, now: 10.5 + 3 * AutoScrollPacer.responseTime) == .endOfPage)
    }

    @Test("A step that changes nothing on screen is retried at the region's other points, then ends the page")
    func unanswered() {
        var p = pacer()
        #expect(p.update(height: 1000, lastFrameTime: 9, now: 10.5) == .wait)
        #expect(p.update(height: 1000, lastFrameTime: 9, now: 10 + AutoScrollPacer.responseTime) == .stepElsewhere)
        let retried = 10 + AutoScrollPacer.responseTime
        #expect(p.update(height: 1000, lastFrameTime: 9, now: retried + 0.5) == .wait)
        #expect(p.update(height: 1000, lastFrameTime: 9, now: retried + AutoScrollPacer.responseTime) == .stepElsewhere)
        #expect(p.update(height: 1000, lastFrameTime: 9, now: retried + 2 * AutoScrollPacer.responseTime) == .endOfPage)
    }

    @Test("A step at another point that moves the page is progress: the next goes where it went")
    func innerScrollerHandsOver() {
        // An inner scroller under the first point takes the step: its frames are placed without moving.
        var p = pacer()
        #expect(p.update(height: 1000, lastFrameTime: 10.1, now: 10.1 + AutoScrollPacer.settleTime) == .stepElsewhere)
        // There the page moves a full step.
        #expect(p.update(height: 1100, lastFrameTime: 10.6, now: 10.62) == .step)
        // The budget starts over: two more steps without progress still go elsewhere before the end.
        #expect(p.update(height: 1100, lastFrameTime: 10.6, now: 10.62 + AutoScrollPacer.responseTime) == .stepElsewhere)
    }

    @Test("A view that keeps changing with nothing stitched (a video, or rows already kept) stops after a few steps")
    func unstitched() {
        var p = pacer()
        var now = 10.0
        var actions: [AutoScrollPacer.Action] = []
        for step in 0..<AutoScrollPacer.maximumStepsWithoutProgress {
            // A frame just now, so the view never settles; the step times out.
            now += step == 0 ? AutoScrollPacer.stepTimeout : AutoScrollPacer.retryStepTimeout
            actions.append(p.update(height: 1000, lastFrameTime: now - 0.01, now: now))
        }
        #expect(actions == Array(repeating: .stepElsewhere, count: AutoScrollPacer.maximumStepsWithoutProgress - 1) + [.endOfPage])
    }

    @Test("Changed and still steps share one budget: never more than three steps since the last progress")
    func mixedNoProgress() {
        // Sol's review case: the first step changes the view with nothing
        // stitched, the second changes nothing. Separate counters let a fourth
        // step through.
        var p = pacer()
        #expect(p.update(height: 1000, lastFrameTime: 10.1, now: 10.6) == .stepElsewhere)
        #expect(p.update(height: 1000, lastFrameTime: 10.1, now: 11.7) == .stepElsewhere)
        #expect(p.update(height: 1000, lastFrameTime: 10.1, now: 12.8) == .endOfPage)
        // The other order: unanswered first, then a changed view with nothing stitched.
        var q = pacer()
        #expect(q.update(height: 1000, lastFrameTime: 9, now: 11) == .stepElsewhere)
        #expect(q.update(height: 1000, lastFrameTime: 11.1, now: 11.6) == .stepElsewhere)
        #expect(q.update(height: 1000, lastFrameTime: 11.1, now: 12.7) == .endOfPage)
    }

    @Test("A pause with no new frame for the response time has lost track; one with frames coming hasn't")
    func lostTrack() {
        #expect(!AutoScrollPacer.hasLostTrack(lastFrameTime: 10, now: 10.5))
        #expect(AutoScrollPacer.hasLostTrack(lastFrameTime: 10, now: 10 + AutoScrollPacer.responseTime))
    }

    @Test("Continuous skipped frames lose track after waitingTimeout instead of hanging forever")
    func lostTrackWhileChanging() {
        let start = 10.0
        // Before waitingTimeout, ongoing skipped frames (e.g. a brief hover or transition) stay paused.
        #expect(!AutoScrollPacer.hasLostTrack(lastFrameTime: start + 0.97, waitingSince: start, now: start + 1.0))
        // Once continuous skipped frames reach waitingTimeout, lost track fires even with fresh frames arriving.
        let timedOut = start + AutoScrollPacer.waitingTimeout
        #expect(AutoScrollPacer.hasLostTrack(lastFrameTime: timedOut - 0.03, waitingSince: start, now: timedOut))
        // A still view still loses track at responseTime.
        #expect(AutoScrollPacer.hasLostTrack(lastFrameTime: start, waitingSince: start, now: start + AutoScrollPacer.responseTime))
    }

    @Test("Intermittent skipped frames do not reset end-of-page progress")
    func intermittentSkipsStillEndPage() {
        var p = pacer()
        // Step 1: brief skip, then redrawn with no height change -> settles to stepElsewhere.
        p.pause(at: 10.1)
        p.resume(at: 10.2)
        #expect(p.update(height: 1000, lastFrameTime: 10.2, now: 10.2 + AutoScrollPacer.settleTime) == .stepElsewhere)
        // Step 2: brief skip, then redrawn -> settles to stepElsewhere.
        p.pause(at: 10.55)
        p.resume(at: 10.65)
        #expect(p.update(height: 1000, lastFrameTime: 10.65, now: 10.65 + AutoScrollPacer.settleTime) == .stepElsewhere)
        // Step 3: brief skip, then redrawn -> settles to endOfPage.
        p.pause(at: 11.0)
        p.resume(at: 11.1)
        #expect(p.update(height: 1000, lastFrameTime: 11.1, now: 11.1 + AutoScrollPacer.settleTime) == .endOfPage)
    }

    @Test("Pause duration is excluded from step timeout up to waitingTimeout cap")
    func pauseExcludedAndCapped() {
        var p = pacer()
        // 0.5 s pause mid-step is not counted against stepTimeout (1.25 s).
        p.pause(at: 10.25)
        p.resume(at: 10.75)
        #expect(p.update(height: 1000, lastFrameTime: 11.2, now: 11.25) == .wait)
        #expect(p.update(height: 1000, lastFrameTime: 11.7, now: 10.0 + 0.5 + AutoScrollPacer.stepTimeout) == .stepElsewhere)

        // Pathological repeated flicker cannot extend a step indefinitely past waitingTimeout.
        var flicker = pacer()
        var now = 10.0
        var action: AutoScrollPacer.Action = .wait
        for _ in 0..<60 {
            flicker.pause(at: now)
            now += 0.2
            flicker.resume(at: now)
            now += 0.05
            action = flicker.update(height: 1000, lastFrameTime: now - 0.01, now: now)
            if action != .wait { break }
        }
        #expect(action == .stepElsewhere)
        #expect(now <= 10.0 + AutoScrollPacer.waitingTimeout + AutoScrollPacer.stepTimeout + 0.25)
    }

    @Test("Resuming after a pause with a delayed tick still sees stitched progress immediately")
    func resumeWithDelayedTickSeesProgress() {
        var p = pacer()
        p.pause(at: 10.1)
        // Frame landed at 10.35 with a full step; tick wakes late at 10.48.
        p.resume(at: 10.48)
        #expect(p.update(height: 1100, lastFrameTime: 10.35, lastSampleTime: 10.35, now: 10.48) == .step)
    }

    @Test("Manual scroll and clicks/drags outside the bar hand back; own scroll and bar controls do not")
    func handBackPolicy() {
        #expect(!AutoScrollPacer.shouldHandBack(for: .ownScroll))
        #expect(AutoScrollPacer.shouldHandBack(for: .manualScroll))
        #expect(!AutoScrollPacer.shouldHandBack(for: .pointerDown(inBar: true)))
        #expect(!AutoScrollPacer.shouldHandBack(for: .pointerDragged(inBar: true)))
        #expect(AutoScrollPacer.shouldHandBack(for: .pointerDown(inBar: false)))
        #expect(AutoScrollPacer.shouldHandBack(for: .pointerDragged(inBar: false)))
    }

    @Test("Driver ends the page when frames keep failing verification at the bottom with zero Vision shift")
    func driverEndsAnimatingBottomOfPage() {
        var driver = AutoScrollDriver(stepPixels: 100, pointCount: 3, startedAt: 10.0)
        func state(at t: Double, height: Int = 4000, waiting: Bool = true, waitingSince: Double = 10.0,
                   unmoved: Bool = true) -> AutoScrollDriver.State {
            .init(height: height, lastFrameTime: t - 0.02, lastSampleTime: t, isWaiting: waiting,
                  waitingSince: waitingSince, skippedUnmoved: unmoved, canContinue: true)
        }
        // First tick posts step 1 at point 0 even if an animation is already causing unmoved skips.
        #expect(driver.tick(state: state(at: 10.0), now: 10.0) == .postStep(pointIndex: 0))
        // Step 1 times out after stepTimeout -> probes point 1.
        let t1 = 10.0 + AutoScrollPacer.stepTimeout
        #expect(driver.tick(state: state(at: t1), now: t1) == .postStep(pointIndex: 1))
        // Step 2 times out after retryStepTimeout -> probes point 2.
        let t2 = t1 + AutoScrollPacer.retryStepTimeout
        #expect(driver.tick(state: state(at: t2), now: t2) == .postStep(pointIndex: 2))
        // Step 3 times out after retryStepTimeout -> finishes the capture.
        let t3 = t2 + AutoScrollPacer.retryStepTimeout
        #expect(driver.tick(state: state(at: t3), now: t3) == .endOfPage)
    }

    @Test("A brief loss of Vision consensus after 1.5 s at an animating bottom does not abort end-of-page")
    func driverSurvivesBriefConsensusWobbleAtAnimatingBottom() {
        var driver = AutoScrollDriver(stepPixels: 100, pointCount: 3, startedAt: 10.0)
        func state(at t: Double, unmoved: Bool) -> AutoScrollDriver.State {
            .init(height: 4000, lastFrameTime: t - 0.02, lastSampleTime: t, isWaiting: true,
                  waitingSince: 10.0, skippedUnmoved: unmoved, canContinue: true)
        }
        // Step 1 posted at t = 10.0.
        #expect(driver.tick(state: state(at: 10.0, unmoved: true), now: 10.0) == .postStep(pointIndex: 0))
        // Step 1 times out at 11.25 -> probes point 1.
        let t1 = 10.0 + AutoScrollPacer.stepTimeout
        #expect(driver.tick(state: state(at: t1, unmoved: true), now: t1) == .postStep(pointIndex: 1))
        // Past waitingTimeout (11.625 s), one frame loses consensus (unmoved == false): must wait, not stop.
        #expect(driver.tick(state: state(at: 11.5, unmoved: true), now: 11.5) == .wait)
        #expect(driver.tick(state: state(at: 11.625, unmoved: false), now: 11.625) == .wait)
        // Consensus returns at 11.75 (0.125 s pause): probes point 2, then finishes the page.
        let t2 = t1 + AutoScrollPacer.retryStepTimeout + 0.125
        #expect(driver.tick(state: state(at: 11.75, unmoved: true), now: 11.75) == .wait)
        #expect(driver.tick(state: state(at: t2, unmoved: true), now: t2) == .postStep(pointIndex: 2))
        let t3 = t2 + AutoScrollPacer.retryStepTimeout
        #expect(driver.tick(state: state(at: t3, unmoved: true), now: t3) == .endOfPage)
    }

    @Test("Driver hands back instead of finishing when continuous skips show movement or no consensus (mid-page)")
    func driverHandsBackMidPageWhenSkippedFramesMove() {
        var driver = AutoScrollDriver(stepPixels: 100, pointCount: 3, startedAt: 10.0)
        #expect(driver.tick(state: .init(height: 1000, lastFrameTime: 9.9, lastSampleTime: 10.0,
                                         isWaiting: false, waitingSince: 0, skippedUnmoved: false, canContinue: true),
                            now: 10.0) == .postStep(pointIndex: 0))
        // Page scrolled past exact verification (skippedUnmoved == false); frames keep arriving.
        let mid = 10.0 + AutoScrollPacer.waitingTimeout - 0.1
        #expect(driver.tick(state: .init(height: 1000, lastFrameTime: mid - 0.02, lastSampleTime: mid,
                                         isWaiting: true, waitingSince: 10.1, skippedUnmoved: false, canContinue: true),
                            now: mid) == .wait)
        let timedOut = 10.1 + AutoScrollPacer.waitingTimeout
        #expect(driver.tick(state: .init(height: 1000, lastFrameTime: timedOut - 0.02, lastSampleTime: timedOut,
                                         isWaiting: true, waitingSince: 10.1, skippedUnmoved: false, canContinue: true),
                            now: timedOut) == .stop)
    }

    @Test("Driver preserves end-of-page progress across intermittent skipped frames without wiping the pacer")
    func driverPreservesProgressAcrossIntermittentSkips() {
        var driver = AutoScrollDriver(stepPixels: 100, pointCount: 3, startedAt: 10.0)
        // Step 1 posted at point 0.
        #expect(driver.tick(state: .init(height: 4000, lastFrameTime: 9.9, lastSampleTime: 10.0,
                                         isWaiting: false, waitingSince: 0, skippedUnmoved: false, canContinue: true),
                            now: 10.0) == .postStep(pointIndex: 0))
        // Brief skip then redrawn -> point 1.
        #expect(driver.tick(state: .init(height: 4000, lastFrameTime: 10.1, lastSampleTime: 10.1,
                                         isWaiting: true, waitingSince: 10.1, skippedUnmoved: false, canContinue: true),
                            now: 10.1) == .wait)
        #expect(driver.tick(state: .init(height: 4000, lastFrameTime: 10.2, lastSampleTime: 10.45,
                                         isWaiting: false, waitingSince: 10.1, skippedUnmoved: false, canContinue: true),
                            now: 10.45) == .postStep(pointIndex: 1))
        // Brief skip then redrawn -> point 2.
        #expect(driver.tick(state: .init(height: 4000, lastFrameTime: 10.55, lastSampleTime: 10.55,
                                         isWaiting: true, waitingSince: 10.55, skippedUnmoved: false, canContinue: true),
                            now: 10.55) == .wait)
        #expect(driver.tick(state: .init(height: 4000, lastFrameTime: 10.65, lastSampleTime: 10.90,
                                         isWaiting: false, waitingSince: 10.55, skippedUnmoved: false, canContinue: true),
                            now: 10.90) == .postStep(pointIndex: 2))
        // Brief skip then redrawn -> endOfPage.
        #expect(driver.tick(state: .init(height: 4000, lastFrameTime: 11.0, lastSampleTime: 11.0,
                                         isWaiting: true, waitingSince: 11.0, skippedUnmoved: false, canContinue: true),
                            now: 11.0) == .wait)
        #expect(driver.tick(state: .init(height: 4000, lastFrameTime: 11.1, lastSampleTime: 11.35,
                                         isWaiting: false, waitingSince: 11.0, skippedUnmoved: false, canContinue: true),
                            now: 11.35) == .endOfPage)
    }

    @Test("Stitching again after re-covering kept rows resets the allowance")
    func recoversAfterUnstitched() {
        var p = pacer()
        var now = 10.0
        for step in 0..<(AutoScrollPacer.maximumStepsWithoutProgress - 1) {
            now += step == 0 ? AutoScrollPacer.stepTimeout : AutoScrollPacer.retryStepTimeout
            #expect(p.update(height: 1000, lastFrameTime: now - 0.01, now: now) == .stepElsewhere)
        }
        now += 0.5
        #expect(p.update(height: 1100, lastFrameTime: now - 0.25, now: now) == .step)
        for step in 0..<(AutoScrollPacer.maximumStepsWithoutProgress - 1) {
            now += step == 0 ? AutoScrollPacer.stepTimeout : AutoScrollPacer.retryStepTimeout
            #expect(p.update(height: 1100, lastFrameTime: now - 0.25, now: now) == .stepElsewhere)
        }
    }

    @Test("First unanswered step keeps the full response window; retry probes confirm faster from stream idle samples")
    func idleSamplesConfirmEndOfPage() {
        var p = pacer()
        let t = 10.0
        // First probe waits full responseTime even when stream idle samples arrive past 0.5 s.
        #expect(p.update(height: 1000, lastFrameTime: 9, lastSampleTime: t + 0.5, now: t + 0.5) == .wait)
        // Slow app responds at 0.55 s after the first step: keeps scrolling and does not end.
        var slow = pacer()
        #expect(slow.update(height: 1000, lastFrameTime: 9, lastSampleTime: t + 0.5, now: t + 0.5) == .wait)
        #expect(slow.update(height: 1100, lastFrameTime: t + 0.55, lastSampleTime: t + 0.55, now: t + 0.56) == .step)
        // First probe times out at responseTime (1.0 s), then two retry probes confirm at idleResponseTime (0.375 s each).
        let t1 = t + AutoScrollPacer.responseTime
        #expect(p.update(height: 1000, lastFrameTime: 9, lastSampleTime: t1, now: t1) == .stepElsewhere)
        let t2 = t1 + AutoScrollPacer.idleResponseTime
        #expect(p.update(height: 1000, lastFrameTime: 9, lastSampleTime: t2, now: t2) == .stepElsewhere)
        let t3 = t2 + AutoScrollPacer.idleResponseTime
        #expect(p.update(height: 1000, lastFrameTime: 9, lastSampleTime: t3, now: t3) == .endOfPage)
    }
}

import CoreGraphics
import Foundation
import Testing

/// The recording bar's direction B rules: dark grey off, coloured on, light grey only for a
/// control that can't be used, and a hover that says why (owner's pick, 2026-11-17).
struct RecordingBarStateTests {
    @Test func anInputIsOnOffOrSaysWhyItCantBeUsed() {
        func state(selected: Bool = false, connected: Bool = true, devices: Bool = true, blocked: Bool = false) -> BarToggleState {
            BarInputRules.state(isSelected: selected, selectedIsConnected: connected, hasDevices: devices, isBlocked: blocked)
        }
        #expect(state() == .off)
        #expect(state(selected: true) == .on)
        #expect(state(devices: false) == .unavailable(.noDevice))
        #expect(state(selected: true, connected: false) == .unavailable(.disconnected))
        #expect(state(selected: true, blocked: true) == .unavailable(.blocked), "blocked outranks a choice")
        #expect(state(devices: false, blocked: true) == .unavailable(.blocked))
        #expect(state(selected: true).isOn && !state(blocked: true).isOn)
    }

    /// The countdown lists only what will record: a saved microphone or camera that is missing or
    /// blocked shows as unavailable in the picker and isn't promised in the countdown (Astra SB1).
    @Test func theCountdownListsOnlyWhatWillRecord() {
        let missing = BarInputRules.state(isSelected: true, selectedIsConnected: false, hasDevices: false, isBlocked: false)
        let unplugged = BarInputRules.state(isSelected: true, selectedIsConnected: false, hasDevices: true, isBlocked: false)
        let blocked = BarInputRules.state(isSelected: true, selectedIsConnected: true, hasDevices: true, isBlocked: true)
        let on = BarInputRules.state(isSelected: true, selectedIsConnected: true, hasDevices: true, isBlocked: false)

        let none = BarCountdownInputs(camera: missing, microphone: unplugged, systemAudio: false)
        #expect(!none.camera && !none.microphone && none.isEmpty)
        let blockedMic = BarCountdownInputs(camera: on, microphone: blocked, systemAudio: true)
        #expect(blockedMic.camera && !blockedMic.microphone && blockedMic.systemAudio && !blockedMic.isEmpty)
        #expect(BarCountdownInputs(camera: .off, microphone: on, systemAudio: false).microphone)
    }

    @Test func theHoverNamesTheStateThenTheClickOrTheValue() {
        #expect(BarHoverText.microphone(.on, device: "MacBook Pro Microphone")
            == BarHover("Microphone is on", "MacBook Pro Microphone · click to change or turn off"))
        #expect(BarHoverText.camera(.off, device: nil) == BarHover("Camera is off", "Click to turn on · right-click to choose"))
        #expect(BarHoverText.microphone(.unavailable(.blocked), device: nil).detail == "Click to allow it in System Settings")
        #expect(BarHoverText.camera(.unavailable(.noDevice), device: nil).title == "No camera")
        #expect(BarHoverText.timer(seconds: 3).title == "Timer: 3 seconds")
        #expect(BarHoverText.timer(seconds: 1).title == "Timer: 1 second")
        #expect(BarHoverText.cleanDesktop(.unavailable(.ruledOut)).detail == "A bug report shows the whole desktop")
        #expect(BarHoverText.includeAppWindows(isOn: true)
            == BarHover("Sukusho windows will be captured", "Click to hide them from this recording"))
        #expect(BarHoverText.includeAppWindows(isOn: false)
            == BarHover("Sukusho windows are hidden", "Click to include them in this recording"))
    }

    @Test func clampingKeepsVisibleBarAndPillInsideScreenVisibleFrame() {
        let screen = CGRect(x: 0, y: 40, width: 1440, height: 835)
        let barInPanel = CGRect(x: 130, y: 64, width: 500, height: 52)
        let bannerInPanel = CGRect(x: 250, y: 124, width: 260, height: 30)

        // Dragged past the left edge so Stop and transport buttons would sit off screen.
        let panelLeft = CGRect(x: -350, y: 200, width: 760, height: 182)
        let clampedLeft = BarPanelGeometry.clampedPanelFrame(panelLeft, visibleContentInPanel: barInPanel, to: screen)
        let barAfterLeft = BarPanelGeometry.screenRect(forPanelRect: barInPanel, in: clampedLeft)
        #expect(barAfterLeft.minX == screen.minX)
        #expect(barAfterLeft.maxX <= screen.maxX)

        // Dragged down so the amber pill goes under the Dock (y < 40).
        let contentWithPill = BarPanelGeometry.visibleContentInPanel(
            barFrame: barInPanel, bannerFrame: bannerInPanel, showsBanner: true
        )
        let panelLow = CGRect(x: 340, y: 0, width: 760, height: 182)
        let clampedLow = BarPanelGeometry.clampedPanelFrame(panelLow, visibleContentInPanel: contentWithPill, to: screen)
        let pillAfterLow = BarPanelGeometry.screenRect(forPanelRect: bannerInPanel, in: clampedLow)
        #expect(pillAfterLow.minY == screen.minY)

        // Dragged up so the visible bar goes behind the menu bar (maxY > 875).
        let panelHigh = CGRect(x: 340, y: 800, width: 760, height: 182)
        let clampedHigh = BarPanelGeometry.clampedPanelFrame(panelHigh, visibleContentInPanel: barInPanel, to: screen)
        let barAfterHigh = BarPanelGeometry.screenRect(forPanelRect: barInPanel, in: clampedHigh)
        #expect(barAfterHigh.maxY == screen.maxY)
    }

    @Test func theBarsChoiceLastsOneRecording() {
        for settings in [true, false] {
            var choice = RecordingAppWindowsChoice()
            #expect(choice.includes(settings: settings) == settings)
            choice.set(!settings)
            #expect(choice.includes(settings: settings) == !settings)

            choice = RecordingAppWindowsChoice()
            choice.applyBugReport(true, settings: settings)
            #expect(choice.includes(settings: settings))
            choice.applyBugReport(false, settings: settings)
            #expect(choice.includes(settings: settings) == settings)

            choice.applyBugReport(true, settings: settings)
            choice.set(!settings)
            choice.applyBugReport(false, settings: settings)
            #expect(choice.includes(settings: settings) == !settings)
        }
    }

    @MainActor
    @Test(arguments: [false, true])
    func enabledBugReportIncludesAppWindowsWhenPickerOpens(afterClearingChoice: Bool) {
        let defaults = UserDefaults.standard
        let includeKey = ScreendropPreferences.includeAppWindowsInCapturesKey
        let bugReportKey = ScreendropPreferences.recordingBugReportKey
        let previousInclude = defaults.object(forKey: includeKey)
        let previousBugReport = defaults.object(forKey: bugReportKey)
        let exclusion = PreviewWindowCaptureExclusion.shared
        defer {
            defaults.set(previousInclude, forKey: includeKey)
            defaults.set(previousBugReport, forKey: bugReportKey)
            exclusion.endRecordingChoice()
        }
        defaults.set(false, forKey: includeKey)
        defaults.set(true, forKey: bugReportKey)
        exclusion.endRecordingChoice()

        if afterClearingChoice {
            exclusion.beginRecordingChoice()
            exclusion.recordingChoice.set(false)
            exclusion.endRecordingChoice()
            #expect(!PreviewWindowCaptureExclusion.includesAppWindowsInCaptures)
        }

        exclusion.beginRecordingChoice()
        #expect(PreviewWindowCaptureExclusion.includesAppWindowsInCaptures)
        #expect(!ScreendropPreferences.includeAppWindowsInCaptures)
    }

    /// A picker with Bug Report off starts from Settings and keeps its manual choice for one take.
    @MainActor
    @Test func capturesFollowTheBarsChoiceAndSettingsIsLeftAlone() {
        let key = ScreendropPreferences.includeAppWindowsInCapturesKey
        let bugReportKey = ScreendropPreferences.recordingBugReportKey
        let previous = UserDefaults.standard.object(forKey: key)
        let previousBugReport = UserDefaults.standard.object(forKey: bugReportKey)
        let exclusion = PreviewWindowCaptureExclusion.shared
        defer {
            UserDefaults.standard.set(previous, forKey: key)
            UserDefaults.standard.set(previousBugReport, forKey: bugReportKey)
            exclusion.endRecordingChoice()
        }
        UserDefaults.standard.set(false, forKey: bugReportKey)
        for settings in [true, false] {
            UserDefaults.standard.set(settings, forKey: key)
            exclusion.beginRecordingChoice()
            #expect(PreviewWindowCaptureExclusion.includesAppWindowsInCaptures == settings)
            exclusion.recordingChoice.set(!settings)
            #expect(PreviewWindowCaptureExclusion.includesAppWindowsInCaptures == !settings)
            #expect(UserDefaults.standard.bool(forKey: key) == settings, "Settings is left as it was")
            exclusion.endRecordingChoice()
            #expect(PreviewWindowCaptureExclusion.includesAppWindowsInCaptures == settings)
        }
    }

    @Test func visibleBarMidpointResolvesDisplayEvenWhenTransparentPanelOverlapsSeam() {
        let left = CGRect(x: 0, y: 0, width: 1440, height: 900)
        let right = CGRect(x: 1440, y: 0, width: 1440, height: 900)
        // 760pt panel centered at x = 1750 spans [1370, 2130], overlapping the left display by 70pt,
        // while the visible 500pt bar spans [1500, 2000] entirely on the right display.
        let panel = CGRect(x: 1370, y: 100, width: 760, height: 182)
        let barInPanel = CGRect(x: 130, y: 64, width: 500, height: 52)
        let visibleBar = BarPanelGeometry.screenRect(forPanelRect: barInPanel, in: panel)
        #expect(panel.intersects(left))
        #expect(BarPanelGeometry.screenIndex(forVisibleBar: visibleBar, screenFrames: [left, right]) == 1)
    }

    @Test func satelliteFlipsBelowTopEdgeBarAndClampsToDisplay() {
        let visible = CGRect(x: 0, y: 40, width: 1440, height: 835)
        let composerSize = CGSize(width: 360, height: 240)

        // Bottom-centered bar: composer sits 12pt above the bar.
        let lowBar = CGRect(x: 470, y: 88, width: 500, height: 52)
        let above = BarPanelGeometry.satelliteOrigin(size: composerSize, anchoringTo: lowBar, gap: 12, within: visible)
        #expect(above == CGPoint(x: 540, y: lowBar.maxY + 12))

        // Top-edge bar near the right edge: flips 12pt below the bar and clamps inside maxX.
        let topRightBar = CGRect(x: 1120, y: 815, width: 320, height: 52)
        let below = BarPanelGeometry.satelliteOrigin(size: composerSize, anchoringTo: topRightBar, gap: 12, within: visible)
        #expect(below.y == topRightBar.minY - 12 - composerSize.height)
        #expect(below.x + composerSize.width == visible.maxX)
        #expect(below.y >= visible.minY && below.y + composerSize.height <= visible.maxY)
    }

    @Test func deferredClampRunsOnceAfterButtonReleaseWithoutAnotherMove() {
        var clamp = DeferredBarClamp()
        let screen = CGRect(x: 0, y: 40, width: 1440, height: 835)

        // Immediate clamp when no button is held.
        let ranImmediately = clamp.request(isPrimaryMouseDown: false)
        #expect(ranImmediately)
        #expect(!clamp.isPending)

        // Narrow countdown bar at the right edge widens into recording controls while the user
        // holds the left button on the desktop: clamping defers until release.
        let panelAtRightEdge = CGRect(x: 920, y: 200, width: 760, height: 182)
        let widerRecordingBarInPanel = CGRect(x: 110, y: 64, width: 540, height: 52)
        let ranWhileHeld = clamp.request(isPrimaryMouseDown: true)
        #expect(!ranWhileHeld)
        #expect(clamp.isPending)
        let consumedWhileHeld = clamp.consumeIfReady(isPrimaryMouseDown: true)
        #expect(!consumedWhileHeld)
        #expect(clamp.isPending)

        // Releasing a stationary button produces no further move or geometry notification; the
        // pending clamp consumes once and brings the wider bar back inside the screen.
        let consumedOnRelease = clamp.consumeIfReady(isPrimaryMouseDown: false)
        #expect(consumedOnRelease)
        #expect(!clamp.isPending)
        let consumedAgain = clamp.consumeIfReady(isPrimaryMouseDown: false)
        #expect(!consumedAgain)
        let clamped = BarPanelGeometry.clampedPanelFrame(
            panelAtRightEdge,
            visibleContentInPanel: widerRecordingBarInPanel,
            to: screen
        )
        let finalBar = BarPanelGeometry.screenRect(forPanelRect: widerRecordingBarInPanel, in: clamped)
        #expect(finalBar.maxX == screen.maxX)

        // Hiding cancels any pending clamp.
        let deferredBeforeHide = clamp.request(isPrimaryMouseDown: true)
        #expect(!deferredBeforeHide)
        clamp.cancel()
        let consumedAfterCancel = clamp.consumeIfReady(isPrimaryMouseDown: false)
        #expect(!consumedAfterCancel)
    }
}

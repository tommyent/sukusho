//
//  CaptureCoordinator.swift
//  Screendrop
//
//  Created by Fayaz Ahmed Aralikatti on 26/04/26.
//

import AppKit
import ScreenCaptureKit
import SwiftUI

/// What a Capture Text run produced. `cancelled` and `noTextFound` look the
/// same to a caller handed a plain optional, but a Shortcut needs to tell the
/// user which one happened.
enum CaptureTextOutcome {
    case cancelled
    case captureFailed(String)
    case noTextFound
    case recognitionFailed
    case copied(String)
}

/// Single long-lived coordinator that manages the capture → preview flow.
@Observable
final class CaptureCoordinator {
    
    static let shared = CaptureCoordinator()
    
    /// Set by the App to open the preview window. Returns the URL the
    /// capture was imported to in history, so awaitable capture callers
    /// (App Intents) can hand the finished file to their result.
    var onShowPreview: ((URL, CGDirectDisplayID?, CaptureSource?) async -> URL)?
    
    private init() {}
    
    // MARK: - Capture Actions

    func captureFullscreen() {
        Task { await performCaptureFullscreen(reportFailure: true) }
    }

    func captureWindow() {
        Task { await performCaptureWindow(reportFailure: true) }
    }

    func captureArea() {
        Task { await performCaptureArea(reportFailure: true) }
    }

    func captureText() {
        Task { await performCaptureText(reportFailure: true) }
    }

    /// Starts a scrolling capture, or finishes the one in progress: the app
    /// being scrolled has the keyboard, so pressing the shortcut again is the
    /// keyboard way to say Done.
    func captureScrolling() {
        if ScrollingCapturePresenter.shared.isRunning {
            ScrollingCapturePresenter.shared.finish()
        } else {
            Task { await performCaptureScrolling() }
        }
    }

    /// Starts the screen Color Picker, or ends the one in progress: as with Scrolling Capture, pressing the shortcut
    /// again is a way to say Done, and copies what was picked.
    func pickColors() {
        if ScreenColorPickerPresenter.shared.isActive {
            ScreenColorPickerPresenter.shared.finish()
        } else if ScreenRecordingManager.ensureScreenCapturePermission(to: "pick colors from the screen") {
            ScreenColorPickerPresenter.shared.start()
        }
    }

    // MARK: - Awaitable Capture Actions

    /// Awaitable variants for callers (App Intents / Shortcuts) that need the
    /// resulting file back to hand off to a following action. Both routes
    /// funnel through the same finish-capture path as the hotkey/menu bar
    /// triggers, so history import, sound, and preview behavior stay
    /// identical either way.
    @discardableResult
    func captureFullscreenAwaiting() async -> ScreencaptureOutcome {
        await performCaptureFullscreen(reportFailure: false)
    }

    @discardableResult
    func captureWindowAwaiting() async -> ScreencaptureOutcome {
        await performCaptureWindow(reportFailure: false)
    }

    @discardableResult
    func captureAreaAwaiting() async -> ScreencaptureOutcome {
        await performCaptureArea(reportFailure: false)
    }

    /// Returns the recognized text rather than a URL - Capture Text produces
    /// no file, and a Shortcuts action that hands back a string is what makes
    /// it composable with the rest of a workflow. The outcome distinguishes a
    /// cancelled selection from a region that simply had no text in it, which
    /// a Shortcut needs to report accurately.
    @discardableResult
    func captureTextAwaiting() async -> CaptureTextOutcome {
        await performCaptureText(reportFailure: false)
    }

    @discardableResult
    private func performCaptureFullscreen(reportFailure: Bool) async -> ScreencaptureOutcome {
        ScreenColorPickerPresenter.shared.finish()
        guard ScreenRecordingManager.ensureScreenCapturePermission(to: "take screenshots") else { return .cancelled }
        let displayID = ActiveDisplayResolver.activeDisplayID(preferPointer: false)
        PreviewWindowPlacement.shared.setTargetDisplayID(displayID)

        guard await CaptureCountdownPresenter.shared.runIfNeeded(
            seconds: ScreendropPreferences.captureDelaySeconds,
            displayID: displayID
        ) else { return .cancelled }
        let source = CaptureSourceProbe(tracksPointer: false).finish(.display(displayID))
        switch await ScreenshotManager.shared.captureFullscreen(displayID: displayID) {
        case .done(let url):
            return .done(await finishCapture(url: url, displayID: displayID, source: source))
        case .cancelled:
            return .cancelled
        case .failed(let reason):
            if reportFailure { presentCaptureFailureAlert(reason: reason) }
            return .failed(reason: reason)
        }
    }

    @discardableResult
    private func performCaptureWindow(reportFailure: Bool) async -> ScreencaptureOutcome {
        ScreenColorPickerPresenter.shared.finish()
        guard ScreenRecordingManager.ensureScreenCapturePermission(to: "take screenshots") else { return .cancelled }
        // The self-timer is handled by screencapture's `-T` so the delay
        // happens *after* the window is picked, not before.
        let probe = CaptureSourceProbe(tracksPointer: true)
        let outcome = await ScreenshotManager.shared.captureWindow(
            includeShadow: ScreendropPreferences.captureWindowShadow,
            delaySeconds: ScreendropPreferences.captureDelaySeconds
        )
        let source = probe.finish(.window)
        switch outcome {
        case .done(let url):
            let displayID = ActiveDisplayResolver.activeDisplayID(preferPointer: true)
            return .done(await finishCapture(url: url, displayID: displayID, source: source))
        case .cancelled:
            return .cancelled
        case .failed(let reason):
            if reportFailure { presentCaptureFailureAlert(reason: reason) }
            return .failed(reason: reason)
        }
    }

    /// Sukusho's own picker draws the area (Shift snaps to a box, Option
    /// magnifies); `screencapture` then takes it, so the file, its DPI and the
    /// self-timer are the same as with the system crosshair.
    @discardableResult
    private func performCaptureArea(reportFailure: Bool) async -> ScreencaptureOutcome {
        guard ScreenRecordingManager.ensureScreenCapturePermission(to: "take screenshots") else { return .cancelled }
        guard !ScreendropPreferences.areaCaptureUsesSystemPicker else {
            return await performSystemCaptureArea(reportFailure: reportFailure)
        }
        // The windows as they are before the picker's own panels go up.
        let probe = CaptureSourceProbe(tracksPointer: false)
        let picked = await RecordingAreaSelectionPresenter.shared.selectScreenshotArea(windows: probe.windows.map(\.bounds))
        guard let rect = picked else { return .cancelled }
        let source = probe.finish(.region(rect))
        let displayID = ActiveDisplayResolver.activeDisplayID(preferPointer: true)
        switch await ScreenshotManager.shared.captureArea(
            rect, delaySeconds: ScreendropPreferences.captureDelaySeconds
        ) {
        case .done(let url):
            return .done(await finishCapture(url: url, displayID: displayID, source: source))
        case .cancelled:
            return .cancelled
        case .failed(let reason):
            if reportFailure { presentCaptureFailureAlert(reason: reason) }
            return .failed(reason: reason)
        }
    }

    /// The system crosshair, kept behind `areaCaptureUsesSystemPicker`.
    @discardableResult
    private func performSystemCaptureArea(reportFailure: Bool) async -> ScreencaptureOutcome {
        ScreenColorPickerPresenter.shared.finish()
        guard ScreenRecordingManager.ensureScreenCapturePermission(to: "take screenshots") else { return .cancelled }
        // The self-timer is handled by screencapture's `-T` so the delay
        // happens *after* the area is drawn, not before.
        let probe = CaptureSourceProbe(tracksPointer: true)
        let outcome = await ScreenshotManager.shared.captureArea(
            delaySeconds: ScreendropPreferences.captureDelaySeconds
        )
        let source = probe.finish(outcome.url.flatMap(CaptureSourceProbe.capturedRect).map { .region($0) } ?? .area)
        switch outcome {
        case .done(let url):
            let displayID = ActiveDisplayResolver.activeDisplayID(preferPointer: true)
            return .done(await finishCapture(url: url, displayID: displayID, source: source))
        case .cancelled:
            return .cancelled
        case .failed(let reason):
            if reportFailure { presentCaptureFailureAlert(reason: reason) }
            return .failed(reason: reason)
        }
    }

    /// No self-timer: the capture runs for as long as the user scrolls.
    /// Returns the reserved History URL immediately while PNG encoding finishes in the background
    /// (no awaitable scrolling caller exists today).
    @discardableResult
    private func performCaptureScrolling() async -> URL? {
        ScreenColorPickerPresenter.shared.finish()
        // The app being scrolled is frontmost when the capture starts.
        let probe = CaptureSourceProbe(tracksPointer: false)
        guard let capture = await ScrollingCapturePresenter.shared.run() else { return nil }
        let source = probe.finish(.display(capture.displayID))
        return await ScreenshotPreviewStack.shared.addComposedCapture(
            capture.image,
            scale: capture.scale,
            displayID: capture.displayID,
            source: source,
            playSound: ScreendropPreferences.playSounds
        )
    }
    /// Capture Text is the odd one out: it recognizes the text inside the drawn
    /// area, puts it on the clipboard, and throws the image away. It
    /// deliberately skips `finishCapture` - there is no file to import into
    /// history, no preview card to raise, and no after-capture action to run -
    /// so the toast and the capture sound are its only feedback.
    ///
    /// The area is drawn in the same picker as Capture Area (Shift snaps to a
    /// box, Option magnifies), or with the system crosshair behind
    /// `areaCaptureUsesSystemPicker`. The self-timer is handled by
    /// screencapture's `-T`, so the delay happens after the area is drawn,
    /// matching Capture Area.
    @discardableResult
    private func performCaptureText(reportFailure: Bool) async -> CaptureTextOutcome {
        guard ScreenRecordingManager.ensureScreenCapturePermission(to: "capture text") else { return .cancelled }
        // Pre-warm Vision in the interactive worker while the user aims and drags the Capture Text box.
        if VisionWorker.shouldUseSubprocess {
            Task(priority: .userInitiated) { _ = await VisionWorkerClient.interactive.send(.warmUp) }
        } else {
            ImageTextWarmUp.shared.start()
        }
        let delay = ScreendropPreferences.captureDelaySeconds
        let outcome: ScreencaptureOutcome
        var area: CGRect?
        if ScreendropPreferences.areaCaptureUsesSystemPicker {
            outcome = await ScreenshotManager.shared.captureArea(delaySeconds: delay)
        } else {
            let windows = CaptureSourceProbe(tracksPointer: false).windows.map(\.bounds)
            guard let rect = await RecordingAreaSelectionPresenter.shared.selectScreenshotArea(windows: windows) else {
                return .cancelled
            }
            area = rect
            outcome = await ScreenshotManager.shared.captureArea(rect, delaySeconds: delay)
        }
        let url: URL
        switch outcome {
        case .done(let file):
            url = file
        case .cancelled:
            return .cancelled
        case .failed(let reason):
            if reportFailure { presentCaptureFailureAlert(reason: reason) }
            return .captureFailed(reason)
        }
        defer { try? FileManager.default.removeItem(at: url) }

        // Resolved before recognition runs, so the toast lands on the display
        // the user was just drawing on rather than wherever the pointer
        // drifted to while Vision worked.
        let displayID = ActiveDisplayResolver.activeDisplayID(preferPointer: true)
        CaptureTextFeedbackPresenter.shared.showReading(displayID: displayID)
        // A table or a list keeps its shape; anything else is read line by line, as always.
        // Text captured at 1× is read at 2× inside the worker; the area, and so the scale, is unknown behind the
        // system picker.
        let capturedResult = await CapturedDocumentText.captureText(at: url, area: area)
        var blocks = capturedResult.blocks
        // Paragraphs rather than the screen's lines, unless the user keeps them (Settings › Screenshots).
        let keepsLines = ScreendropPreferences.captureTextKeepsLineBreaks
        if !keepsLines { blocks = blocks.map(CaptureTextParagraphs.reflowed) }
        let candidateText: String? = if let blocks {
            CapturedDocumentText.plainText(blocks)
        } else if let read = capturedResult.plainText {
            keepsLines ? read : CaptureTextParagraphs.reflowed(read)
        } else {
            nil
        }

        if CapturedDocumentText.shouldPreferQRCodes(capturedResult.qrCodes, overText: candidateText) {
            let qrText = CapturedDocumentText.qrPayloadText(capturedResult.qrCodes)
            let openURL = capturedResult.qrCodes.count == 1 ? CapturedDocumentText.safeWebURL(from: qrText) : nil
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(qrText, forType: .string)
            CaptureTextFeedbackPresenter.shared.showCopiedQRCode(
                payload: qrText,
                count: capturedResult.qrCodes.count,
                openURL: openURL,
                displayID: displayID
            )
            if ScreendropPreferences.playSounds {
                CaptureFeedbackSound.play()
            }
            return .copied(qrText)
        }

        guard let text = candidateText else {
            CaptureTextFeedbackPresenter.shared.showRecognitionFailed(displayID: displayID)
            return .recognitionFailed
        }

        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            CaptureTextFeedbackPresenter.shared.showNoTextFound(displayID: displayID)
            if ScreendropPreferences.playSounds {
                NSSound.beep()
            }
            return .noTextFound
        }

        NSPasteboard.general.clearContents()
        // Paste takes the structured version where an app accepts it; Paste and Match Style
        // takes the plain one.
        if let blocks { NSPasteboard.general.setString(CapturedDocumentText.html(blocks), forType: .html) }
        NSPasteboard.general.setString(text, forType: .string)
        CaptureTextFeedbackPresenter.shared.showCopied(text: text, displayID: displayID)
        if ScreendropPreferences.playSounds {
            CaptureFeedbackSound.play()
        }
        return .copied(text)
    }

    func recordFullscreen(_ display: SCDisplay) {
        Task {
            guard await CaptureCountdownPresenter.shared.runIfNeeded(
                seconds: ScreendropPreferences.recordingStartDelaySeconds,
                displayID: display.displayID,
                beforeRecording: true
            ) else { return }
            ScreenRecordingManager.shared.startRecording(source: ScreenRecordingSource(kind: .fullscreen(display)))
        }
    }

    func recordWindow(_ window: SCWindow) {
        Task {
            let displayID = ActiveDisplayResolver.activeDisplayID(preferPointer: true)
            guard await CaptureCountdownPresenter.shared.runIfNeeded(
                seconds: ScreendropPreferences.recordingStartDelaySeconds,
                displayID: displayID,
                beforeRecording: true
            ) else { return }
            ScreenRecordingManager.shared.startRecording(source: ScreenRecordingSource(kind: .window(window)))
        }
    }

    func recordArea(_ display: SCDisplay) {
        // The picker already left to make room for the selection, so when
        // the selection or its countdown is cancelled nothing else turns off
        // the camera it warmed.
        // The drawn area waits for Record, so it can be adjusted first; the countdown, if any, follows Record.
        RecordingAreaSelectionPresenter.shared.selectArea(on: display, confirmTitle: "Record") { rect in
            guard let rect else {
                PreviewWindowCaptureExclusion.shared.endRecordingChoice()
                Task { await CameraRecordingManager.shared.stopPreview() }
                return
            }
            Task {
                guard await CaptureCountdownPresenter.shared.runIfNeeded(
                    seconds: ScreendropPreferences.recordingStartDelaySeconds,
                    displayID: display.displayID,
                    beforeRecording: true
                ) else {
                    PreviewWindowCaptureExclusion.shared.endRecordingChoice()
                    await CameraRecordingManager.shared.stopPreview()
                    return
                }
                let started = ScreenRecordingManager.shared.startRecording(
                    source: ScreenRecordingSource(kind: .area(display: display, rect: rect))
                )
                if !started, !ScreenRecordingManager.shared.isActive {
                    PreviewWindowCaptureExclusion.shared.endRecordingChoice()
                    await CameraRecordingManager.shared.stopPreview()
                }
            }
        }
    }
    
    // MARK: - Failure alert

    private func presentCaptureFailureAlert(reason: String) {
        let model = ScreencaptureFailureAlert(
            reason: reason,
            hasScreenCapturePermission: CGPreflightScreenCaptureAccess()
        )
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = model.title
        alert.informativeText = model.text
        if model.opensScreenRecordingSettings {
            alert.addButton(withTitle: "Open System Settings")
            alert.addButton(withTitle: "Cancel")
            if alert.runModal() == .alertFirstButtonReturn,
               let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
                NSWorkspace.shared.open(url)
            }
        } else {
            alert.addButton(withTitle: "OK")
            alert.runModal()
        }
    }

    // MARK: - Preview

    @discardableResult
    @MainActor
    private func finishCapture(url: URL, displayID: CGDirectDisplayID?, source: CaptureSource?) async -> URL {
        if ScreendropPreferences.playSounds {
            CaptureFeedbackSound.play()
        }
        let historyURL = await showPreview(url: url, displayID: displayID, source: source)
        // History keeps its own copy, and the preview card, editor, copy, save,
        // upload, pin and Shortcuts all get that copy, so the temp original is
        // no longer used. Keep it only when the import failed and it is still
        // the file the preview points at.
        if historyURL != url {
            try? FileManager.default.removeItem(at: url)
        }
        return historyURL
    }

    @discardableResult
    private func showPreview(url: URL, displayID: CGDirectDisplayID?, source: CaptureSource?) async -> URL {
        guard let onShowPreview else {
            let historyURL = ScreenshotHistoryStore.shared.importScreenshot(from: url, source: source)
            await ScreenshotPreviewStack.shared.add(url: historyURL)
            if AfterCaptureActions.isEnabled(.showOverlay, for: .screenshot) {
                PreviewPanelPresenter.shared.show(displayID: displayID)
            }
            return historyURL
        }

        return await onShowPreview(url, displayID, source)
    }
}

@MainActor
enum CaptureFeedbackSound {
    private static let sound: NSSound? = {
        let url = URL(fileURLWithPath: "/System/Library/Components/CoreAudio.component/Contents/SharedSupport/SystemSounds/system/Screen Capture.aif")
        return NSSound(contentsOf: url, byReference: true)
    }()

    static func play() {
        guard let sound else { return }

        sound.stop()
        sound.currentTime = 0
        sound.play()
    }
}

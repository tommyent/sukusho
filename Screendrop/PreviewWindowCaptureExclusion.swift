//
//  PreviewWindowCaptureExclusion.swift
//  Screendrop
//
//  Created by Codex on 27/04/26.
//

import AppKit
import Observation

@MainActor
@Observable
final class PreviewWindowCaptureExclusion {
    static let shared = PreviewWindowCaptureExclusion()

    /// Whether Sukusho's own screenshots and recordings show its windows. Opt in via Settings; the recording bar can
    /// change it for its one recording (`recordingChoice`). Other apps and screen sharing see them (Fable #9);
    /// a private window (`registerPrivate`) only asks them not to. Sukusho's ScreenCaptureKit
    /// captures leave its windows out by filter (`RecordingDesktopFilter`), and its `screencapture`
    /// runs hide them for as long as the run lasts.
    static var includesAppWindowsInCaptures: Bool {
        shared.recordingChoice.includes(settings: ScreendropPreferences.includeAppWindowsInCaptures)
    }

    /// The recording bar's choice, from the bar opening to its recording ending; at rest it follows Settings.
    var recordingChoice = RecordingAppWindowsChoice() {
        didSet { if recordingChoice != oldValue { refreshRegisteredWindows() } }
    }

    func beginRecordingChoice() {
        var choice = RecordingAppWindowsChoice()
        choice.applyBugReport(
            ScreendropPreferences.recordingBugReport,
            settings: ScreendropPreferences.includeAppWindowsInCaptures
        )
        recordingChoice = choice
    }

    /// The bar closed or its recording ended: Settings decides again.
    func endRecordingChoice() { recordingChoice = RecordingAppWindowsChoice() }

    private let registeredWindows = NSHashTable<NSWindow>.weakObjects()
    private let privateWindows = NSHashTable<NSWindow>.weakObjects()
    /// `screencapture` runs in progress; while any is, the windows are hidden unless included.
    @ObservationIgnored private var ownCaptureCount = 0

    private init() {}

    /// Registers any Screendrop-owned window whose capture visibility should
    /// follow the production preference.
    func register(window: NSWindow?) {
        guard let window else { return }

        registeredWindows.add(window)
        applyCaptureVisibility(to: window)
    }

    func registerPrivate(window: NSWindow?) {
        guard let window else { return }
        privateWindows.add(window)
        register(window: window)
    }

    /// Applies a changed preference immediately to windows that already
    /// exist, rather than waiting for them to be recreated.
    func refreshRegisteredWindows() {
        for window in registeredWindows.allObjects {
            applyCaptureVisibility(to: window)
        }
    }

    /// Hides the windows from the `screencapture` run about to start, which can't filter by app.
    func beginOwnCapture() {
        ownCaptureCount += 1
        if ownCaptureCount == 1 { refreshRegisteredWindows() }
    }

    func endOwnCapture() {
        ownCaptureCount = max(0, ownCaptureCount - 1)
        if ownCaptureCount == 0 { refreshRegisteredWindows() }
    }

    /// Whether Sukusho's own captures leave this window out.
    func hidesFromOwnCaptures(_ window: NSWindow) -> Bool {
        !Self.includesAppWindowsInCaptures && registeredWindows.contains(window)
    }

    private func applyCaptureVisibility(to window: NSWindow) {
        if ownCaptureCount > 0 {
            window.sharingType = Self.includesAppWindowsInCaptures ? .readOnly : .none
        } else {
            window.sharingType = privateWindows.contains(window) ? .none : .readOnly
        }
    }
}

//
//  ScreendropApp.swift
//  Screendrop
//
//  Created by Fayaz Ahmed Aralikatti on 26/04/26.
//

import os
import SwiftUI
import UniformTypeIdentifiers
import UserNotifications
import Carbon

/// Started by `AppEntry`, after the one-time Screendrop import.
struct ScreendropApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var appDelegate
    @Environment(\.openWindow) var openWindow
    @AppStorage(ScreendropPreferences.showMenuBarIconKey) private var showMenuBarIcon = true

    var body: some Scene {
        let _ = configurePreviewPresentation()

        MenuBarExtra(isInserted: $showMenuBarIcon.ignoringUnchangedWrites()) {
            MenuBarView()
        } label: {
            MenuBarIconLabel()
        }

        Window("Sukusho Library", id: "CAPTURE_LIBRARY") {
            CaptureLibraryWindow()
                .windowAppearance(.app)
        }
        .defaultSize(width: 1180, height: 760)
        .defaultLaunchBehavior(.suppressed)
        .restorationBehavior(.disabled)
        .commands {
            CommandGroup(replacing: .appInfo) {
                Button("About Sukusho") { AboutWindowController.show() }
                CheckForUpdatesCommand()
            }
            CommandGroup(after: .newItem) { ShowLibraryCommand() }
            CommandGroup(replacing: .appSettings) {
                Button("Settings…") { SettingsWindowController.show(tab: .general) }
                    .keyboardShortcut(",", modifiers: .command)
                #if THEME_TUNER
                Button("Theme Tuner…") { openWindow(id: ThemeTunerView.windowID) }   // no shortcut, so none can clash
                #endif
            }
            // Fable's #6: the menu bar holds the app, so its shortcuts can be found there.
            CommandMenu("Capture") { CaptureMenuItems() }
            SidebarCommands()
            InspectorCommands()
            CommandGroup(before: .toolbar) {
                CommandPaletteCommand()
                Divider()
                AnnotationEditorZoomCommands()
                LibraryCardSizeCommands()
            }
        }

        #if THEME_TUNER
        Window("Theme Tuner", id: ThemeTunerView.windowID) { ThemeTunerView() }
            .windowResizability(.contentSize)
            .defaultLaunchBehavior(.suppressed)
            .restorationBehavior(.disabled)
        #endif

        WindowGroup("Sukusho Annotate", id: "ANNOTATION_EDITOR", for: URL.self) { value in
            AnnotationEditorWindow(url: value)
                .windowAppearance(.editors)
        }
        .commands {
            // After New, not Save: this app's File menu drops the .saveItem
            // group (after or replacing), so Save As… never showed there.
            CommandGroup(after: .newItem) {
                AnnotationEditorSaveCommand()
                AnnotationEditorSaveAsCommand()
                AnnotationEditorRevertCommand()
            }
            CommandMenu("Format") {
                AnnotationEditorTextSizeCommands()
            }
            CommandMenu("Tools") {
                AnnotationEditorToolCommands()
            }
        }
        .windowResizability(.contentSize)
        .defaultSize(width: 1100, height: 760)

        WindowGroup("Sukusho Recording Editor", id: "VIDEO_EDITOR", for: URL.self) { value in
            RecordingStudioWindow(url: value)
                .windowAppearance(.editors)
        }
        .commands {
            CommandGroup(after: .newItem) {
                RecordingStudioSaveCommand()
                RecordingStudioAgentPromptCommand()
                RecordingStudioRevertCommand()
            }
            StudioCommands()
        }
        .windowResizability(.contentSize)
        .defaultWindowPlacement { _, context in
            let screen = context.defaultDisplay.visibleRect
            let size = CGSize(width: min(1360, screen.width), height: min(860, screen.height))
            return WindowPlacement(CGPoint(x: screen.midX - size.width / 2, y: screen.midY - size.height / 2),
                                   size: size)
        }
    }

    /// Canonicalizes an editor URL (resolving symlinks, standardizing path components, and
    /// matching the filesystem's directory flag) so `openWindow(id: "VIDEO_EDITOR", value:)`
    /// deduplicates every path alias to the same recording package into one Studio window.
    nonisolated static func canonicalEditorURL(_ url: URL) -> URL {
        let resolved = url.resolvingSymlinksInPath().standardizedFileURL
        var isDirectory: ObjCBool = false
        if FileManager.default.fileExists(atPath: resolved.path, isDirectory: &isDirectory) {
            return URL(fileURLWithPath: resolved.path, isDirectory: isDirectory.boolValue)
        }
        return resolved
    }

    /// Validates a recording package opened from Finder (inside Recordings or elsewhere).
    /// Returns the resolved package URL when valid, `nil` for non-recording URLs, or throws
    /// when a `.sukushorec` / `.screendroprec` fails package safety checks.
    nonisolated static func validatedRecordingPackage(at url: URL) throws -> URL? {
        guard SukushoFileNames.isRecordingExtension(url.pathExtension.lowercased()) else { return nil }
        return try RecordingPackageMedia.validateRenderInputs(in: url).packageDirectory
    }

    @MainActor
    private func configurePreviewPresentation() {
        CaptureLibraryModel.shared.installOpener { [openWindow] in
            openWindow(id: "CAPTURE_LIBRARY")
        }
        PreviewPanelPresenter.shared.onAnnotate = { [openWindow] url in
            openWindow(id: "ANNOTATION_EDITOR", value: url)
        }
        let openVideoEditor: (URL) -> Void = { [openWindow] url in
            let editorURL = Self.canonicalEditorURL(ScreenshotHistoryStore.shared.editorURL(for: url))
            openWindow(id: "VIDEO_EDITOR", value: editorURL)
            // Refocusing an existing Studio window does not run its load task
            // again. New windows dismiss their card after a successful load.
            if StudioProjectRegistry.shared.hasLoadedEditor(for: editorURL) {
                ScreenshotPreviewStack.shared.dismissVideo(for: editorURL)
            }
        }
        PreviewPanelPresenter.shared.onEditVideo = openVideoEditor
        // The menu bar extra has no scene of its own, so it reaches Studio
        // through this opener.
        RecordingProjectOpener.shared.openHandler = openVideoEditor

        CaptureCoordinator.shared.onShowPreview = { [openWindow] url, displayID, source in
            // Set the editor openers first so auto-annotate can fire during add.
            PreviewPanelPresenter.shared.onAnnotate = { url in
                openWindow(id: "ANNOTATION_EDITOR", value: url)
            }
            PreviewPanelPresenter.shared.onEditVideo = openVideoEditor

            let historyURL = ScreenshotHistoryStore.shared.importScreenshot(from: url, source: source)
            await ScreenshotPreviewStack.shared.add(url: historyURL)

            if AfterCaptureActions.isEnabled(.showOverlay, for: .screenshot) {
                PreviewPanelPresenter.shared.show(displayID: displayID)
            }

            return historyURL
        }

        appDelegate.onOpenFiles = { [openWindow] urls in
            for url in urls {
                do {
                    if let packageURL = try Self.validatedRecordingPackage(at: url) {
                        openVideoEditor(packageURL)
                        continue
                    }
                } catch {
                    FailureAlert.present(message: "Couldn't open recording", error: error)
                    continue
                }
                if UTType(filenameExtension: url.pathExtension)?.conforms(to: .image) == true {
                    let historyURL = ScreenshotHistoryStore.shared.importScreenshot(from: url, title: url.deletingPathExtension().lastPathComponent)
                    openWindow(id: "ANNOTATION_EDITOR", value: historyURL)
                }
            }
        }

        ScreenRecordingManager.shared.onFinishRecording = { session, displayID in
            Task { @MainActor in
                // A recording session is already an editable project: the
                // screen, camera, audio, and event tracks do not need to be
                // flattened before Studio can open them. Rendering here made
                // Stop behave like Export and blocked short recordings behind
                // a full-resolution transcode.
                let historyURL = await ScreenshotHistoryStore.shared.importRecordingSession(session)
                RecordingProjectStore.shared.reload()
                // A bug report goes straight to its Agent Prompt: no preview card, after-capture actions or Studio.
                if session.loadCaptureManifest()?.isBugReport == true {
                    // With Include app logs on, the user sees the log and chooses before it joins the prompt.
                    await RecordingAppLogsReview.collect(for: session)
                    // The Library comes forward to say why it failed; the bar is gone and the app was behind.
                    if await CaptureLibraryModel.shared.exportBugReport(session) == nil { CaptureLibraryModel.shared.show() }
                    return
                }
                ScreenshotPreviewStack.shared.addVideo(url: historyURL)
                if AfterCaptureActions.isEnabled(.showOverlay, for: .recording) {
                    PreviewPanelPresenter.shared.show(displayID: displayID)
                }
            }
        }
    }
}

// MARK: - App Delegate

/// Quits Sukusho and opens it again, for permissions macOS applies only at launch, such as Input Monitoring.
enum AppRelaunch {
    /// When the quitting copy asked for Settings › Shortcuts, read by whichever copy opens next: a new one at launch, or
    /// one already running when the helper's open reaches it as a reopen. Two minutes old, it's stale.
    private static let reopenKey = "appRelaunch.showShortcutsRequestedAt"
    /// Belongs to the quit `request` starts: every way that quit is cancelled clears it (`cancel`).
    private static var isRequested = false

    /// Quits as Quit does, so unsaved work is asked about first; a quit that's cancelled reopens nothing.
    static func request() {
        isRequested = true
        NSApp.terminate(nil)
    }

    /// The quit was cancelled, so a later Quit only quits.
    static func cancel() {
        isRequested = false
    }

    /// From applicationWillTerminate: a shell waits up to a minute for this process to end, then opens the app again; if
    /// this process is still running by then, it opens nothing. A plain open, so Launch Services reuses a copy that's
    /// already running (it gets a reopen) rather than starting a second.
    static func reopenIfRequested() {
        guard isRequested else { return }
        CFPreferencesSetAppValue(reopenKey as CFString, Date().timeIntervalSince1970 as CFNumber, kCFPreferencesCurrentApplication)
        CFPreferencesAppSynchronize(kCFPreferencesCurrentApplication)
        let reopen = Process()
        reopen.executableURL = URL(fileURLWithPath: "/bin/sh")
        reopen.arguments = [
            "-c", "i=0; while kill -0 \"$1\" 2>/dev/null; do [ $i -ge 300 ] && exit 1; sleep 0.2; i=$((i+1)); done; exec /usr/bin/open \"$2\"",
            "sh", String(ProcessInfo.processInfo.processIdentifier), Bundle.main.bundleURL.path,
        ]
        try? reopen.run()
    }

    /// True once after Relaunch Sukusho, at the launch or reopen that follows it: then Settings › Shortcuts opens. The
    /// request comes from another process, the copy that quit, so it's read past this process's cached preferences.
    /// (In a two-process probe on 27.3 a copy already running saw it even without synchronizing; this doesn't rely on
    /// that.)
    static func takeShowShortcutsRequest() -> Bool {
        let app = kCFPreferencesCurrentApplication
        CFPreferencesAppSynchronize(app)
        guard let requestedAt = (CFPreferencesCopyAppValue(reopenKey as CFString, app) as? NSNumber)?.doubleValue else { return false }
        CFPreferencesSetAppValue(reopenKey as CFString, nil, app)
        CFPreferencesAppSynchronize(app)
        return Date().timeIntervalSince1970 - requestedAt < 120
    }

    /// When this run started from Relaunch Sukusho and showed Shortcuts.
    private static var landedAt: TimeInterval?

    /// At launch, before any reopen can arrive: whether Relaunch Sukusho asked for Settings › Shortcuts.
    static func takeLaunchRequest() -> Bool {
        guard takeShowShortcutsRequest() else { return false }
        landedAt = ProcessInfo.processInfo.systemUptime
        return true
    }

    /// At a reopen: Shortcuts when Relaunch asked for it now (a copy already running got the helper's open), or when
    /// this run landed from Relaunch in the last few seconds. Then the reopen is the helper's own open after another
    /// open won the race and launched this copy, or a Dock click during the relaunch, and the Library mustn't come up
    /// over Shortcuts (VM, keys-vm4 F1).
    static func reopenShowsShortcuts() -> Bool {
        if takeShowShortcutsRequest() { return true }
        guard let landedAt else { return false }
        return ProcessInfo.processInfo.systemUptime - landedAt < 5
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    private var launchNotices = LaunchNoticeDelivery()
    private var openedFilesAtLaunch = false
    /// When ⌘Q was last pressed, for a second press that quits at once.
    private var lastQuitPress: ContinuousClock.Instant?
    /// The windows a decided quit faded out, with their alpha: back before anything the quit asks, or if it's cancelled.
    private var quitHiddenWindows: [(window: NSWindow, alpha: CGFloat)] = []

    /// Files handed to us via Finder's "Open With" (or `open -a Sukusho`)
    /// before `onOpenFiles` is wired up, e.g. a cold launch where SwiftUI's
    /// scene body - and therefore the `openWindow` closure - hasn't run yet.
    private var pendingOpenURLs: [URL] = []
    var onOpenFiles: (([URL]) -> Void)? {
        didSet {
            guard let onOpenFiles, !pendingOpenURLs.isEmpty else { return }
            let urls = pendingOpenURLs
            pendingOpenURLs = []
            onOpenFiles(urls)
        }
    }

    /// The notification delegate has to be in place *before* launch
    /// finishes, or the system handles clicks on export notifications
    /// itself - activating the app and never calling us back to reveal the
    /// file. `applicationDidFinishLaunching` is already too late.
    func applicationWillFinishLaunching(_ notification: Notification) {
        UNUserNotificationCenter.current().delegate = RecordingExportNotificationDelegate.shared
        // Before the Library opens, so it doesn't appear in the other appearance first.
        WindowAppearanceStore.shared.applyAppAppearance()
        // No window here uses tabs, so View has no "Show Tab Bar" or "Show All Tabs" (Fable 15).
        NSWindow.allowsAutomaticWindowTabbing = false
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        #if DEBUG
        if RecordingExportBenchmark.runIfRequested() { return }
        #endif
        HotkeyManager.shared.registerHotkeys()
        // The Library's Grid/List choice, saved before List view went (sd-vkd).
        UserDefaults.standard.removeObject(forKey: "captureLibrary.layout")
        // Bug report used to turn Settings' "Include Sukusho windows" on itself; now it changes one recording, so a
        // Settings value it wrote goes back (sd-c98g).
        if UserDefaults.standard.bool(forKey: ScreendropPreferences.recordingBugReportAddedAppWindowsKey) {
            UserDefaults.standard.set(false, forKey: ScreendropPreferences.includeAppWindowsInCapturesKey)
        }
        UserDefaults.standard.removeObject(forKey: ScreendropPreferences.recordingBugReportAddedAppWindowsKey)
        CaptureLibraryIndex.shared.start()
        FileRequestsModel.shared.start()
        ShakeToUpload.shared.update()
        MenuBarDropMonitor.shared.start()
        // Results the last session left for a paste or an upload: nothing needs them now.
        try? FileManager.default.removeItem(at: ImageOptimizer.shared.outputDirectory)
        try? FileManager.default.removeItem(at: ShelfReceivedFiles.root)
        StageTray.shared.isInUse = { file in
            DropZoneCoordinator.shared.activeRun?.rows.contains { $0.source.path == file.path } == true
        }
        StageTray.shared.deleteLeftovers()
        AgentAccess.shared.start()
        ClipboardMonitor.shared.update()
        // Send to Rex's sends kept from before a quit: their cards, and their waiting, go on.
        RexOutbox.showCards()
        // shortcut: a fixed 3 s lets the Library or an editor open first, so Sparkle's question on the second
        // launch lands in front of it, not behind (seen in the VM); start it from that window's appearance if one ever opens later.
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) { UpdaterManager.shared.start() }
        RecordingRecoveryCoordinator.recoverInterruptedRecordings()
        let launchEvent = NSAppleEventManager.shared().currentAppleEvent
        let launchReason = launchEvent?.paramDescriptor(forKeyword: keyAEPropData)?.enumCodeValue
        // An agent's helper starting Sukusho keeps it in the menu bar, as a login launch does.
        let launchedInBackground = launchReason == keyAELaunchedAsLogInItem
            || launchReason == keyAELaunchedAsServiceItem
            || CommandLine.arguments.contains(AgentAccess.launchArgument)
        // Taken now, so a reopen that arrives before the block below still knows this run came from Relaunch.
        let relaunched = AppRelaunch.takeLaunchRequest()
        // Let Finder's open-file event reach its editor without also opening a
        // Library. Login/service launches keep the existing quiet menu-bar mode.
        DispatchQueue.main.async { [weak self] in
            guard let self, !launchedInBackground, !self.openedFilesAtLaunch else { return }
            // Relaunched from Settings › Shortcuts: back where the user was.
            if relaunched { return SettingsWindowController.show(tab: .shortcuts) }
            CaptureLibraryModel.shared.show()
        }
        // An agent's helper starts quietly.
        if !CommandLine.arguments.contains(AgentAccess.launchArgument) {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
                self.launchNotices.isDue = true
                self.showLaunchNoticesIfActive()
            }
        }
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        // Let the Dock reopen the Library before handing the clash notice the keyboard.
        DispatchQueue.main.async { self.showLaunchNoticesIfActive() }
    }

    private func showLaunchNoticesIfActive() {
        guard launchNotices.takeIfDue(isActive: NSApp.isActive) else { return }
        UnsupportedOSNotice.showIfNeeded()
        ShortcutClashNotice.showIfNeeded(after: UnsupportedOSNotice.panel)
    }

    func applicationWillTerminate(_ notification: Notification) {
        QuitHold.log.notice("applicationWillTerminate begins")
        VisionWorkerClient.terminateAllImmediately()
        AgentAccess.shared.stop()
        AppRelaunch.reopenIfRequested()
        QuitHold.log.notice("applicationWillTerminate ends")
    }

    /// Finder "Open With" / `open -a Sukusho file.png` entry point.
    func application(_ application: NSApplication, open urls: [URL]) {
        openedFilesAtLaunch = true
        guard let onOpenFiles else {
            pendingOpenURLs.append(contentsOf: urls)
            return
        }
        onOpenFiles(urls)
    }

    /// Finder, Spotlight and the Dock all reopen the same Library window.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        // Relaunch Sukusho's open reached this copy, already running, or this copy has only just landed from it.
        if AppRelaunch.reopenShowsShortcuts() {
            SettingsWindowController.show(tab: .shortcuts)
            return false
        }
        CaptureLibraryModel.shared.show()
        return false
    }

    /// Guard against silently losing captures. Screenshots that were never
    /// saved to disk (Auto Save off and not manually saved) only live in the
    /// temporary directory, so quitting discards them. Warn before that
    /// happens.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        // ⌘Q pressed on the keyboard quits only when held (sd-22ud); the checks below come after the hold.
        if let press = NSApp.currentEvent, QuitHold.isHeld(press), !quitKeysHeld(since: press) {
            showQuitWindows()
            return .terminateCancel
        }
        let reply = quitReply(sender)
        if reply == .terminateCancel {
            showQuitWindows()
            AppRelaunch.cancel()
        }
        return reply
    }

    /// Shows "Hold ⌘Q to Quit" and waits for the keys, as Chrome does: held for `QuitHold.threshold`, the quit is
    /// decided and the windows fade out; true once the keys are let go then. False at a release before it, or another
    /// key. A second ⌘Q within `QuitHold.secondPress` hides the windows at once and quits at the release. The keys'
    /// repeats are taken here, so none reaches the Quit menu item again.
    private func quitKeysHeld(since press: NSEvent) -> Bool {
        let start = ContinuousClock.now
        let second = QuitHold.isSecondPress(sinceLast: lastQuitPress.map { start - $0 })
        lastQuitPress = start
        if second {
            hideQuitWindows(over: 0)
        } else {
            CaptureTextFeedbackPresenter.shared.showDone("Hold ⌘Q to Quit", detail: "Sukusho stays open unless you keep holding.",
                                                         symbol: "power", displayID: ActiveDisplayResolver.activeDisplayID())
        }
        var hidden = second
        while true {
            let event = NSApp.nextEvent(matching: [.keyDown, .keyUp, .flagsChanged],
                                        until: Date(timeIntervalSinceNow: 0.05), inMode: .eventTracking, dequeue: true)
            let input: QuitHold.Input
            switch event?.type {
            case .keyDown?: input = event?.keyCode == press.keyCode ? .held : .otherKey
            case .keyUp?: input = event?.keyCode == press.keyCode ? .released : .held
            // ⌘ let go, or a key let go where Sukusho doesn't hear it (another app came to the front), leaves ⌘ up.
            default: input = NSEvent.modifierFlags.contains(.command) ? .held : .released
            }
            let heldFor = ContinuousClock.now - start
            if !hidden, QuitHold.isDecided(heldFor: heldFor) {
                hidden = true
                hideQuitWindows(over: QuitHold.fade)
            }
            if let quit = QuitHold.outcome(heldFor: heldFor, secondPress: second, input) {
                let ms = Int(heldFor / .milliseconds(1))
                QuitHold.log.notice("""
                    ⌘Q \(input == .released ? "let go" : "ended by another key", privacy: .public) after \(ms) ms, \
                    second press: \(second, privacy: .public): \(quit ? "quits" : "stays open", privacy: .public)
                    """)
                return quit
            }
        }
    }

    /// Fades out every window but the menu bar icon's, with the toast, as a decided quit does.
    private func hideQuitWindows(over duration: TimeInterval) {
        CaptureTextFeedbackPresenter.shared.dismissWorking()
        let shown = NSApp.windows.filter { $0.isVisible && $0.alphaValue > 0 && $0.className != "NSStatusBarWindow" }
        quitHiddenWindows = QuitHold.fadeOut(shown, over: duration)
    }

    private func showQuitWindows() {
        for (window, alpha) in quitHiddenWindows { window.alphaValue = alpha }
        quitHiddenWindows = []
    }

    private func quitReply(_ sender: NSApplication) -> NSApplication.TerminateReply {
        // Saved Studio projects save without closing first, so the review
        // below finds only failed ones and an export still gets its prompt.
        StudioProjectRegistry.shared.autosaveAll()
        // Annotation edits have no draft, so ask about each dirty editor
        // first. Once all are saved or discarded (their windows closed), run
        // this again for the checks below; it replies itself if it defers.
        if EditorCloseGuard.reviewBeforeQuit(completion: { approved in
            let reply = approved ? self.applicationShouldTerminate(sender) : .terminateCancel
            if reply == .terminateCancel { AppRelaunch.cancel() }
            if reply != .terminateLater {
                sender.reply(toApplicationShouldTerminate: reply == .terminateNow)
            }
        }) {
            showQuitWindows()
            return .terminateLater
        }

        // Studio's draft is debounced. Flushing here means quitting never
        // costs the last edit - the project reopens on its draft. A draft that
        // can't be written is lost, and the warning below says so.
        let unwrittenDrafts = StudioProjectRegistry.shared.flushDrafts()
        if StudioProjectRegistry.shared.hasUnsavedMovieEdits {
            showQuitWindows()
            NSApp.activate(ignoringOtherApps: true)

            let alert = NSAlert()
            alert.alertStyle = .warning
            alert.messageText = "Some video edits can't be saved"
            alert.informativeText = "Videos that aren't recording projects lose their edits when Sukusho quits. Export them first if you want to keep them."
            alert.addButton(withTitle: "Cancel")
            alert.addButton(withTitle: "Quit Anyway")

            guard alert.runModal() == .alertSecondButtonReturn else {
                return .terminateCancel
            }
        }
        let unsavedProjectCount = StudioProjectRegistry.shared.unsavedProjectCount
        let unsavedCount = ScreenshotPreviewStack.shared.unsavedItems.count
        let warning = QuitWarning(unsavedCaptures: unsavedCount, unsavedProjects: unsavedProjectCount,
                                  unwrittenDrafts: unwrittenDrafts)
        if StudioProjectRegistry.shared.hasRunningWork {
            showQuitWindows()
            NSApp.activate(ignoringOtherApps: true)

            let alert = NSAlert()
            alert.alertStyle = .warning
            alert.messageText = "An export or upload is still in progress"
            alert.informativeText = "Quitting cancels it. The recording itself is kept."
            alert.addButton(withTitle: "Cancel")
            alert.addButton(withTitle: "Quit Anyway")

            guard alert.runModal() == .alertSecondButtonReturn else {
                return .terminateCancel
            }
        }
        // Lost edits are warned about before the paths below that quit without asking.
        if !unwrittenDrafts.isEmpty, let warning, !confirmQuit(warning) {
            return .terminateCancel
        }
        if ScreenRecordingManager.shared.isActive {
            showQuitWindows()
            NSApp.activate(ignoringOtherApps: true)

            let alert = NSAlert()
            alert.alertStyle = .warning
            alert.messageText = "A screen recording is still in progress"
            alert.informativeText = unsavedCount > 0
                ? "Sukusho will finish and save the recording before quitting. You also have \(unsavedCount) unsaved capture\(unsavedCount == 1 ? "" : "s") that will be discarded."
                : "Sukusho will finish and save the recording before quitting. This can take a moment for a long recording."
            alert.addButton(withTitle: "Cancel")
            alert.addButton(withTitle: "Finish Recording and Quit")

            guard alert.runModal() == .alertSecondButtonReturn else {
                return .terminateCancel
            }

            ScreenRecordingManager.shared.finishForTermination { session in
                Task { @MainActor in
                    if let session {
                        _ = await ScreenshotHistoryStore.shared.importRecordingSession(session)
                    }
                    await ScreenshotPreviewStack.shared.waitForPendingImageSaves()
                    sender.reply(toApplicationShouldTerminate: true)
                }
            }
            return .terminateLater
        }

        if ScreenshotPreviewStack.shared.hasPendingImageSaves {
            Task { @MainActor in
                await ScreenshotPreviewStack.shared.waitForPendingImageSaves()
                sender.reply(toApplicationShouldTerminate: true)
            }
            return .terminateLater
        }

        // Already asked above when a draft couldn't be written.
        guard unwrittenDrafts.isEmpty, let warning else { return .terminateNow }
        return confirmQuit(warning) ? .terminateNow : .terminateCancel
    }

    /// Shows the warning over the windows a held ⌘Q faded out; true for Quit Anyway.
    private func confirmQuit(_ warning: QuitWarning) -> Bool {
        showQuitWindows()
        NSApp.activate(ignoringOtherApps: true)

        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = warning.title
        alert.informativeText = warning.text

        // Cancel is the default (and leftmost-safe) action so an accidental
        // Return never discards work.
        alert.addButton(withTitle: "Cancel")
        alert.addButton(withTitle: "Quit Anyway")

        return alert.runModal() == .alertSecondButtonReturn
    }
}

extension FocusedValues {
    /// The Library's card width, for View › Bigger Cards and Smaller Cards.
    @Entry var captureLibraryCardWidth: Binding<Double>?
}

/// The Library's card size, as its status bar slider sets it.
enum LibraryCardWidth {
    static let range = LibraryGridMetrics.widthRange

    static func stepped(_ width: Double, by direction: Int) -> Double? {
        let viewport = CaptureLibraryModel.shared.cardViewportWidth
        let effectiveViewport = viewport > 0 ? viewport : CGFloat(range.upperBound) + 2 * LibraryGridMetrics.edgeMargin
        let grid = LibraryGridMetrics(width: effectiveViewport, cardWidth: width)
        return grid.preferredWidthForStep(by: direction)
    }
}

/// View › Bigger Cards and Smaller Cards for the Library, on the keys the editor uses for zoom.
/// Only there while the Library is focused, so the editor and Studio keep ⌘+ and ⌘−.
struct LibraryCardSizeCommands: View {
    @FocusedValue(\.captureLibraryCardWidth) private var cardWidth
    @FocusedValue(\.annotationEditor) private var editorReference

    var body: some View {
        if editorReference?.value == nil, let cardWidth {
            let bigger = LibraryCardWidth.stepped(cardWidth.wrappedValue, by: 1)
            let smaller = LibraryCardWidth.stepped(cardWidth.wrappedValue, by: -1)
            Button("Bigger Cards") { if let bigger { cardWidth.wrappedValue = bigger } }
                .keyboardShortcut("+", modifiers: .command)
                .disabled(bigger == nil)
            Button("Smaller Cards") { if let smaller { cardWidth.wrappedValue = smaller } }
                .keyboardShortcut("-", modifiers: .command)
                .disabled(smaller == nil)
        }
    }
}

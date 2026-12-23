//
//  MenuBarView.swift
//  Screendrop
//
//  Created by Fayaz Ahmed Aralikatti on 26/04/26.
//

import AppKit
import AVFoundation
import ScreenCaptureKit
import SwiftUI

/// The capture commands with their global shortcuts, in the menu-bar menu and the app's Capture
/// menu. The shortcuts are registered system-wide by `HotkeyManager`; a menu shows them.
struct CaptureMenuItems: View {
    var body: some View {
        // Shortcuts change in Settings; this re-reads them.
        let _ = HotkeyManager.shared.revision
        Button {
            CaptureCoordinator.shared.captureFullscreen()
        } label: {
            Label(MenuBarView.title("Capture Fullscreen", for: .fullscreen), systemImage: "macwindow")
        }
        .keyboardShortcut(MenuBarView.shortcut(for: .fullscreen))

        Button {
            CaptureCoordinator.shared.captureWindow()
        } label: {
            Label(MenuBarView.title("Capture Window", for: .window), systemImage: "macwindow.on.rectangle")
        }
        .keyboardShortcut(MenuBarView.shortcut(for: .window))

        Button {
            CaptureCoordinator.shared.captureArea()
        } label: {
            Label(MenuBarView.title("Capture Area", for: .area), systemImage: "rectangle.dashed")
        }
        .keyboardShortcut(MenuBarView.shortcut(for: .area))

        Button {
            CaptureCoordinator.shared.captureText()
        } label: {
            Label(MenuBarView.title("Capture Text", for: .textCapture), systemImage: "text.viewfinder")
        }
        .keyboardShortcut(MenuBarView.shortcut(for: .textCapture))

        Button {
            CaptureCoordinator.shared.pickColors()
        } label: {
            Label(MenuBarView.title("Color Picker", for: .colorPicker), systemImage: "eyedropper")
        }
        .keyboardShortcut(MenuBarView.shortcut(for: .colorPicker))

        Button {
            CaptureCoordinator.shared.captureScrolling()
        } label: {
            Label(
                MenuBarView.title(ScrollingCapturePresenter.shared.isRunning ? "Finish Scrolling Capture" : "Scrolling Capture",
                                  for: .scrollingCapture),
                systemImage: "rectangle.expand.vertical"
            )
        }
        .keyboardShortcut(MenuBarView.shortcut(for: .scrollingCapture))
        .badge(Text("Beta"))   // a menu item's badge, as macOS marks new things in menus
        // A recording and a scrolling capture both use the region
        // highlight, so neither starts while the other runs.
        .disabled(ScreenRecordingManager.shared.isActive)

        // While recording, the item stops it, as Scrolling Capture's
        // finishes it (design pass choice 13).
        if ScreenRecordingManager.shared.isActive {
            Button {
                ScreenRecordingManager.shared.stopRecording()
            } label: {
                Label("Stop Recording", systemImage: "stop.circle")
            }
            .disabled(ScreenRecordingManager.shared.state == .finishing)
        } else {
            Button {
                RecordingBarPresenter.shared.showPicker()
            } label: {
                Label(MenuBarView.title("Record Screen", for: .screenRecording), systemImage: "record.circle")
            }
            .keyboardShortcut(MenuBarView.shortcut(for: .screenRecording))
            .disabled(ScrollingCapturePresenter.shared.isRunning)
        }
    }
}

struct MenuBarView: View {
    @State private var historyStore = ScreenshotHistoryStore.shared
    @State private var projectStore = RecordingProjectStore.shared
    @State private var dropZone = DropZoneCoordinator.shared
    @State private var stageTray = StageTray.shared

    var body: some View {
        // Shortcuts change in Settings; this re-reads them.
        let _ = HotkeyManager.shared.revision
        Group {
            if let run = dropZone.activeRun {
                Button {
                    ShakeToUpload.shared.showActivePipelineRun()
                } label: {
                    if run.phase.isActive {
                        let pct = Int((run.fraction * 100).rounded())
                        Label("Drop Zone: \(run.pipeline.name) (\(pct)%)", systemImage: "arrow.triangle.2.circlepath")
                    } else if let summary = run.summary {
                        Label("Drop Zone: \(summary.title)", systemImage: summary.isFailure ? "exclamationmark.triangle" : "checkmark.circle")
                    } else {
                        Label("Drop Zone: \(run.pipeline.name)", systemImage: "tray.and.arrow.down")
                    }
                }
                Divider()
            }

            if !stageTray.entries.isEmpty {
                Button {
                    ShakeToUpload.shared.openStageTray()
                } label: {
                    Label("Stage Tray (\(stageTray.entries.count == 1 ? "1 File" : "\(stageTray.entries.count) Files"))", systemImage: "tray.full")
                }
                Divider()
            }

            CaptureMenuItems()

            Divider()

            Button {
                CaptureLibraryModel.shared.show()
            } label: {
                Label(MenuBarView.title("Show Library", for: .library), systemImage: "square.grid.2x2")
            }
            // Shown here, registered system-wide by `HotkeyManager`: a menu's own shortcut
            // only fires while Sukusho is the front app.
            .keyboardShortcut(Self.shortcut(for: .library))

            Button {
                CaptureLibrarySidebarSelection.show(.dropZone)
                CaptureLibraryModel.shared.show()
            } label: {
                Label("Pipelines…", systemImage: "flowchart")
            }

            // The ⌃⌘V popup, for the frontmost app, as its global shortcut opens it (Fable #10).
            Button {
                ClipboardPopupPresenter.shared.show()
            } label: {
                Label(MenuBarView.title(CaptureHotkeyAction.clipboardHistory.title, for: .clipboardHistory), systemImage: "list.clipboard")
            }
            .keyboardShortcut(Self.shortcut(for: .clipboardHistory))

            Menu {
                projectsMenuContent
            } label: {
                Label("Recordings", systemImage: "film.stack")
            }

            Menu {
                historyMenuContent
            } label: {
                Label("Recent Captures", systemImage: "clock.arrow.circlepath")
            }

            Button {
                openScreenshotsFolder()
            } label: {
                Label("Open Save Folder", systemImage: "folder")
            }

            Divider()

            Button {
                openSettings(tab: .general)
            } label: {
                Label("Settings…", systemImage: "gearshape")
            }
            .keyboardShortcut(",", modifiers: [.command])

            Button {
                UpdaterManager.shared.checkForUpdates()
            } label: {
                Label("Check for Updates…", systemImage: "arrow.down.circle")
            }
            .disabled(!UpdaterManager.shared.canCheckForUpdates)

            Divider()

            Button("Quit Sukusho") {
                NSApplication.shared.terminate(nil)
            }
            .keyboardShortcut("q")
        }
        .task {
            historyStore.reload()
            projectStore.reload()
        }
    }

    /// Reopening a recording is the common case after the first edit, so the
    /// recents land here rather than behind Settings.
    @ViewBuilder
    private var projectsMenuContent: some View {
        if projectStore.projects.isEmpty {
            Text("No recordings")
        } else {
            ForEach(projectStore.recentProjects) { project in
                Button(projectMenuTitle(for: project)) {
                    RecordingProjectOpener.shared.open(project.session)
                }
            }

            Divider()
        }

        Button {
            CaptureLibraryModel.shared.show(filter: .recordings)
        } label: {
            Label("Show All Recordings…", systemImage: "square.grid.2x2")
        }
    }

    private func projectMenuTitle(for project: RecordingProjectSummary) -> String {
        let name = truncatedMenuTitle(project.displayName)
        return project.hasUnsavedDraft ? "\(name) - Unsaved" : name
    }

    @ViewBuilder
    private var historyMenuContent: some View {
        if historyStore.recentItems.isEmpty {
            Text("No captures")
        } else {
            ForEach(historyStore.recentItems) { item in
                Button(historyMenuTitle(for: item)) {
                    showHistoryPreview(item)
                }
            }

            Divider()
        }

        Button {
            CaptureLibraryModel.shared.show(filter: .all)
        } label: {
            Label("Show All Captures…", systemImage: "rectangle.stack")
        }
    }

    private func showHistoryPreview(_ item: ScreenshotHistoryItem) {
        Task {
            if item.isVideo {
                ScreenshotPreviewStack.shared.previewExistingVideo(url: item.url)
            } else {
                await ScreenshotPreviewStack.shared.previewExistingImage(url: item.url)
            }
            PreviewPanelPresenter.shared.show(displayID: ActiveDisplayResolver.activeDisplayID(preferPointer: false))
        }
    }

    private func openSettings(tab: SettingsTab) {
        SettingsWindowController.show(tab: tab)
    }

    private func openScreenshotsFolder() {
        let directory = ScreendropPreferences.exportDirectory

        do {
            try FileManager.default.createDirectory(
                at: directory,
                withIntermediateDirectories: true
            )
        } catch {
            showOpenScreenshotsFolderError(directory: directory, errorDescription: error.localizedDescription)
            return
        }

        if !NSWorkspace.shared.open(directory) {
            showOpenScreenshotsFolderError(directory: directory, errorDescription: nil)
        }
    }

    private func showOpenScreenshotsFolderError(directory: URL, errorDescription: String?) {
        let alert = NSAlert()
        alert.messageText = "Could not open screenshots folder."
        alert.informativeText = errorDescription ?? directory.path
        alert.alertStyle = .warning
        alert.addButton(withTitle: "OK")
        alert.runModal()
    }

    private func historyMenuTitle(for item: ScreenshotHistoryItem) -> String {
        let name = item.displayName ?? item.fileName
        let limit = 30

        guard name.count > limit else {
            return name
        }

        let url = URL(fileURLWithPath: name)
        let pathExtension = url.pathExtension
        let suffix = pathExtension.isEmpty ? "" : ".\(pathExtension)"
        let baseName = url.deletingPathExtension().lastPathComponent
        let allowedBaseLength = max(8, limit - suffix.count - 1)

        return "\(baseName.prefix(allowedBaseLength))…\(suffix)"
    }

    /// Menus get unusably wide with full session names, which carry a
    /// timestamp and a uniquing suffix.
    private func truncatedMenuTitle(_ name: String) -> String {
        let limit = 34
        guard name.count > limit else { return name }
        return "\(name.prefix(limit - 1))…"
    }
}

/// File › Show Library, re-read when a shortcut changes, as the Capture menu is.
struct ShowLibraryCommand: View {
    var body: some View {
        let _ = HotkeyManager.shared.revision
        Button(MenuBarView.title("Show Library", for: .library)) { CaptureLibraryModel.shared.show() }
            .keyboardShortcut(MenuBarView.shortcut(for: .library))
    }
}

extension MenuBarView {
    /// The item's title, with the action's shortcut after it when `shortcut(for:)` can't show it in the shortcut column.
    /// Call it in a body that reads `HotkeyManager.shared.revision`: a child view with fixed inputs keeps a stale title
    /// while the shortcut column moves on (m1, 26.5.1; reproduced headless on 27.3).
    static func title(_ title: String, for action: CaptureHotkeyAction) -> String {
        HotkeyShortcut.menuTitle(title, adding: shortcut(for: action) == nil ? CaptureHotkeyPreferences.shortcut(for: action) : nil)
    }

    /// The action's global shortcut, shown beside its menu item so it can
    /// be learnt there (design pass choice 13). Nil when cleared, or for keys
    /// a menu can't show, such as function keys.
    static func shortcut(for action: CaptureHotkeyAction) -> KeyboardShortcut? {
        guard let hotkey = CaptureHotkeyPreferences.shortcut(for: action),
              let label = hotkey.displayTokens.last else { return nil }
        let key: KeyEquivalent
        switch label {
        case "↩": key = .return
        case "⇥": key = .tab
        case "Space": key = .space
        case "⌫": key = .delete
        case "⌦": key = .deleteForward
        case "⎋": key = .escape
        case "←": key = .leftArrow
        case "→": key = .rightArrow
        case "↑": key = .upArrow
        case "↓": key = .downArrow
        default:
            guard label.count == 1, let character = label.lowercased().first else { return nil }
            key = KeyEquivalent(character)
        }
        var modifiers: EventModifiers = []
        if hotkey.modifiers.contains(.command) { modifiers.insert(.command) }
        if hotkey.modifiers.contains(.option) { modifiers.insert(.option) }
        if hotkey.modifiers.contains(.control) { modifiers.insert(.control) }
        if hotkey.modifiers.contains(.shift) { modifiers.insert(.shift) }
        return KeyboardShortcut(key, modifiers: modifiers)
    }
}

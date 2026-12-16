//
//  AnnotationEditorActivationPolicy.swift
//  Screendrop
//

import AppKit
import Darwin

/// Manages the app's activation policy so that regular windows (annotation
/// editor, settings) show the Dock icon and appear in Cmd-Tab.  Uses
/// reference counting so the policy stays `.regular` until *all* windows leave.
@MainActor
enum AppActivationPolicy {
    private static var activeWindowCount = 0
    /// The open editors, which keep the preview stack in its tab.
    private static var editorCount = 0
    private static var idleTrimTask: Task<Void, Never>?

    /// True when no regular app windows (Library, editors, Settings) are open.
    static var isIdle: Bool { activeWindowCount == 0 }

    /// Call when a regular window (annotation editor, video editor, settings, etc.) appears.
    /// Pass `hidePreview: true` for editing flows launched from the preview panel,
    /// and `activate: false` to show the Dock icon without taking focus.
    static func enter(hidePreview: Bool = false, activate: Bool = true) {
        idleTrimTask?.cancel()
        idleTrimTask = nil
        activeWindowCount += 1
        if hidePreview {
            editorCount += 1
            EditorCIContext.editorOpened()
            // The overlay stays on screen but tucks into the peek tab so it
            // doesn't sit on top of the editor. The panel is never ordered out,
            // so there's no show/hide race when the editor closes.
            ScreenshotPreviewStack.shared.collapse()
        }
        NSApp.setActivationPolicy(.regular)
        guard activate else { return }
        NSApp.unhide(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    /// Call when a regular window closes.
    /// Pass `restorePreview: true` for editing flows launched from the preview panel.
    static func leave(restorePreview: Bool = false) {
        activeWindowCount = max(0, activeWindowCount - 1)
        if restorePreview {
            editorCount = max(0, editorCount - 1)
            EditorCIContext.editorClosed()
            if editorCount == 0 { ScreenshotPreviewStack.shared.editorsClosed() }
        }
        guard activeWindowCount == 0 else { return }

        Task { @MainActor in
            guard activeWindowCount == 0 else { return }
            NSApp.setActivationPolicy(.accessory)
        }
        scheduleIdleTrim()
    }

    /// Releases transient caches and asks libmalloc to return empty pages to macOS
    /// once no regular windows or popups are visible. Cancelled immediately if a window opens.
    static func scheduleIdleTrim() {
        guard activeWindowCount == 0 else { return }
        idleTrimTask?.cancel()
        idleTrimTask = Task { @MainActor in
            await CaptureLibraryThumbnails.shared.removeAll()
            CloudThumbnails.removeAll()
            EditorCIContext.clearCachesIfIdle()

            do { try await Task.sleep(for: .milliseconds(1500)) } catch { return }
            guard activeWindowCount == 0 else { return }
            ClipboardHistoryModel.shared.trimWhenIdle()
            // In the Dec 13 memory tests these relief calls returned 0 bytes: the cache
            // clears above are what free memory. Kept as a cheap no-harm nudge.
            await Task.detached(priority: .utility) {
                Darwin.malloc_zone_pressure_relief(nil, 0)
            }.value

            // Second pass after AppKit/SwiftUI deferred window teardown finishes.
            do { try await Task.sleep(for: .milliseconds(2500)) } catch { return }
            guard activeWindowCount == 0 else { return }
            await Task.detached(priority: .utility) {
                Darwin.malloc_zone_pressure_relief(nil, 0)
            }.value
        }
    }
}

/// Legacy alias so existing annotation editor callsites still compile.
typealias AnnotationEditorActivationPolicy = AppActivationPolicy

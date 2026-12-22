//
//  DropZoneCoordinator.swift
//  Screendrop
//
//  Wires `DropPipelineRun` to Sukusho's live services (ImageOptimizer,
//  PixelBuffer, ImageTextRecognizer, ShelfFileSave, VideoFileActions,
//  CloudLibraryModel), tracks the active/recent run for the menu bar icon
//  progress ring and Library Drop Zone, and monitors file drags over
//  Sukusho's menu bar icon so dropping there opens the unified Drop Grid
//  without requiring a shake.
//

import AppKit
import SwiftUI

@MainActor
@Observable
final class DropZoneCoordinator {
    static let shared = DropZoneCoordinator()

    private(set) var activeRun: DropPipelineRun?
    /// Observed by the Library Drop Zone & floating panel when Share Options need confirmation.
    var pendingShareRunID: UUID?

    private init() {}

    var isRunning: Bool {
        activeRun?.phase.isActive == true
    }

    /// 0...1 while a chained drop run is active; nil when idle (menu bar shows the normal icon).
    var menuBarFraction: Double? {
        guard let run = activeRun, run.phase.isActive else { return nil }
        return run.fraction
    }

    func liveExecutor() -> DropPipelineExecutor {
        let exportDirectory = ScreendropPreferences.exportDirectory
        let supportsGalleries = CloudLibraryModel.shared.supportsGalleries
        return DropPipelineExecutor(
            defaultWebPLossless: {
                UserDefaults.standard.object(forKey: OptimizePreferences.webPLosslessKey) as? Bool ?? true
            },
            webPQuality: {
                Int((UserDefaults.standard.object(forKey: OptimizePreferences.webPQualityKey) as? NSNumber)?.doubleValue
                    ?? OptimizePreferences.defaultQuality)
            },
            jpegQuality: {
                Int((UserDefaults.standard.object(forKey: OptimizePreferences.jpegQualityKey) as? NSNumber)?.doubleValue
                    ?? OptimizePreferences.defaultQuality)
            },
            effort: { OptimizePreferences.effort },
            defaultExportFolder: { exportDirectory },
            resizeImage: { url, maxEdge in
                await DropPipelineExecutor.defaultResize(url: url, maxPixelSize: maxEdge)
            },
            hasTransparency: { url in
                await DropPipelineExecutor.defaultHasTransparency(url: url)
            },
            optimizeFile: { url, target, effort in
                try await ImageOptimizer.shared.optimize(url, to: target, effort: effort)
            },
            optimizeImage: { image, name, target, effort in
                try await ImageOptimizer.shared.optimize(image, named: name, to: target, effort: effort)
            },
            recognizeText: { url in
                await ImageTextRecognizer.recognizeText(at: url)
            },
            saveFile: { result, original, sourceID, outputID, replacing, folder in
                ShelfFileSave.save(result, of: original, identity: sourceID, outputIdentity: outputID,
                                   replacing: replacing, in: folder)
            },
            copyFiles: { urls in
                try MainActor.assumeIsolated {
                    try VideoFileActions.copyFilesToClipboard(from: urls)
                }
            },
            copyText: { text in
                DispatchQueue.main.async {
                    let pasteboard = NSPasteboard.general
                    pasteboard.clearContents()
                    pasteboard.setString(text, forType: .string)
                }
            },
            uploadFiles: { files, isGallery, _ in
                await Self.uploadToCloud(files: files, gallery: isGallery, options: .savedDefaults)
            },
            canShareGallery: { files in
                ShakeShelfFiles.canShareGallery(files, workerSupportsGalleries: supportsGalleries)
            }
        )
    }

    /// True while a run is actively executing or waiting on Share Options confirmation.
    var isBusy: Bool {
        guard let run = activeRun else { return false }
        if run.phase.isActive { return true }
        if case .needsShareOptions = run.phase { return true }
        return false
    }

    @discardableResult
    func startRun(files: [URL], pipeline: DropPipeline, optionOverridesShare: Bool = false) -> DropPipelineRun? {
        if let existing = activeRun, isBusy {
            CaptureTextFeedbackPresenter.shared.showDone(
                "A Chain Is Still Running",
                detail: "Wait for “\(existing.pipeline.name)” to finish, or stop it from the menu bar.",
                symbol: "hourglass",
                displayID: ActiveDisplayResolver.activeDisplayID(preferPointer: true)
            )
            return nil
        }
        activeRun?.discard(keeping: files)
        let run = DropPipelineRun(
            files: files,
            pipeline: pipeline,
            optionOverridesShare: optionOverridesShare,
            executor: liveExecutor()
        )
        run.onReplace = { StageTray.shared.follow($0, to: $1) }
        activeRun = run
        StageTray.shared.deleteLeaving()
        run.start()
        watchCompletion(of: run)
        return run
    }

    func resumeShare(for run: DropPipelineRun, files: [URL], gallery: Bool, options: CloudUploadOptions) {
        run.resumeShare(files: files, gallery: gallery) { uploadFiles, isGallery in
            await Self.uploadToCloud(files: uploadFiles, gallery: isGallery, options: options)
        }
    }

    func clearFinishedRun() {
        guard let run = activeRun, !run.phase.isActive else { return }
        run.discard()
        activeRun = nil
        StageTray.shared.deleteLeaving()
    }

    private func watchCompletion(of run: DropPipelineRun) {
        Task { [weak self, weak run] in
            while let run, run.phase.isActive {
                try? await Task.sleep(for: .milliseconds(80))
            }
            guard let self, let run, self.activeRun === run else { return }
            Self.presentRecoveryAlert(for: run)
        }
    }

    private static func presentRecoveryAlert(for run: DropPipelineRun) {
        guard let summary = run.summary, !summary.recoveryURLs.isEmpty else { return }
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = summary.isFailure
            ? summary.title
            : (summary.recoveryURLs.count == 1 ? "Original Couldn’t Be Moved to the Trash"
                : "Originals Couldn’t Be Moved to the Trash")
        if case .stopped = run.phase {
            alert.informativeText = "\(summary.title) · \(summary.detail)"
        } else {
            alert.informativeText = summary.detail
        }
        alert.addButton(withTitle: "Reveal in Finder")
        alert.addButton(withTitle: "OK")
        if alert.runModal() == .alertFirstButtonReturn {
            NSWorkspace.shared.activateFileViewerSelecting(summary.recoveryURLs)
        }
    }

    private static func uploadToCloud(files: [URL], gallery: Bool, options: CloudUploadOptions) async -> (copied: Int, failed: Bool) {
        await MainActor.run {
            CloudUploader.shared.isConfigured && CloudLibraryModel.shared.fileUploads == nil
        } ? await withCheckedContinuation { continuation in
            Task { @MainActor in
                let cloud = CloudLibraryModel.shared
                if gallery {
                    cloud.shareGallery(files, options: options) { link in
                        continuation.resume(returning: (link != nil ? 1 : 0, link == nil))
                    }
                } else {
                    cloud.uploadFiles(files, options: options) { copied, failed in
                        continuation.resume(returning: (copied, failed))
                    }
                }
            }
        } : (0, true)
    }
}

/// Watches file drags across the screen and opens the unified Drop Grid below Sukusho's
/// menu bar icon whenever dragged files enter the icon's frame — no shake needed.
@MainActor
final class MenuBarDropMonitor {
    static let shared = MenuBarDropMonitor()

    private var monitor: Any?
    private var dragCountAtPress = 0
    private var pressDragsFiles: Bool?

    private init() {}

    func start() {
        guard monitor == nil else { return }
        monitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .leftMouseDragged]) { event in
            let isPress = event.type == .leftMouseDown
            MainActor.assumeIsolated { MenuBarDropMonitor.shared.handle(isPress: isPress) }
        }
    }

    func stop() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
    }

    private static var statusItemWindows: [NSWindow] {
        NSApp.windows.filter { window in
            window.isVisible && String(describing: type(of: window)).contains("StatusBar")
        }
    }

    static var resultAnchor: CGRect? {
        let screens = NSScreen.screens
        // The menu action follows the click. Keyboard and accessibility activation use the main display.
        let usedDisplay: CGRect?
        switch NSApp.currentEvent?.type {
        case .leftMouseDown, .leftMouseUp:
            let pointer = NSEvent.mouseLocation
            usedDisplay = screens.first { $0.frame.contains(pointer) }?.frame
        default:
            usedDisplay = nil
        }
        return resultAnchor(usedDisplay: usedDisplay, mainDisplay: screens.first?.frame, in: statusItemWindows.map(\.frame))
    }

    static func resultAnchor(usedDisplay: CGRect?, mainDisplay: CGRect?, in frames: [CGRect]) -> CGRect? {
        for display in [usedDisplay, mainDisplay].compactMap({ $0 }) {
            if let frame = frames.first(where: { display.contains(CGPoint(x: $0.midX, y: $0.midY)) }) {
                return frame
            }
        }
        return nil
    }

    static func dropAnchor(at pointer: CGPoint, in frames: some Sequence<CGRect>) -> CGRect? {
        frames.first { frame in
            // Let an upward drag reach the icon from just below the menu bar.
            CGRect(x: frame.minX - 6, y: frame.minY - 8, width: frame.width + 12, height: frame.height + 10)
                .contains(pointer)
        }
    }

    private func handle(isPress: Bool) {
        let pasteboard = NSPasteboard(name: .drag)
        if isPress {
            dragCountAtPress = pasteboard.changeCount
            pressDragsFiles = nil
            return
        }
        guard !ShakeToUpload.shared.isPanelOpen else { return }
        if pressDragsFiles == nil, pasteboard.changeCount != dragCountAtPress,
           let types = pasteboard.types, !types.isEmpty {
            pressDragsFiles = ShelfDrag.carriesFiles(types)
        }
        guard pressDragsFiles == true,
              let statusFrame = Self.dropAnchor(at: ShakeToUpload.currentPointer, in: Self.statusItemWindows.lazy.map(\.frame))
        else { return }
        ShakeToUpload.shared.showShelfUnderMenuBar(anchor: statusFrame)
    }
}

/// Renders Sukusho's normal template menu bar icon at rest, or a crisp 18×18 template
/// circular progress ring while a chained drop run is executing.
struct MenuBarIconLabel: View {
    @State private var coordinator = DropZoneCoordinator.shared

    var body: some View {
        if let fraction = coordinator.menuBarFraction {
            Image(nsImage: Self.progressRingImage(fraction: fraction))
                .accessibilityLabel("Sukusho Drop Zone, \(Int((fraction * 100).rounded())) percent complete")
        } else {
            Image("MenuBarIcon")
                .accessibilityLabel("Sukusho")
        }
    }

    static func progressRingImage(fraction: Double) -> NSImage {
        let size = NSSize(width: 18, height: 18)
        let clamped = min(max(fraction, 0.04), 1.0)
        let image = NSImage(size: size, flipped: false) { rect in
            let center = NSPoint(x: rect.midX, y: rect.midY)
            let radius: CGFloat = 6.5

            // Subtle track ring
            let track = NSBezierPath()
            track.appendArc(withCenter: center, radius: radius, startAngle: 0, endAngle: 360)
            track.lineWidth = 2.0
            NSColor.black.withAlphaComponent(0.32).setStroke()
            track.stroke()

            // Active clockwise arc starting from 12 o'clock (90° in AppKit coordinates)
            let arc = NSBezierPath()
            arc.appendArc(withCenter: center, radius: radius, startAngle: 90, endAngle: 90 - CGFloat(clamped * 360), clockwise: true)
            arc.lineWidth = 2.4
            arc.lineCapStyle = .round
            NSColor.black.setStroke()
            arc.stroke()

            // Center dot
            let dot = NSBezierPath(ovalIn: NSRect(x: center.x - 1.8, y: center.y - 1.8, width: 3.6, height: 3.6))
            NSColor.black.setFill()
            dot.fill()
            return true
        }
        image.isTemplate = true
        return image
    }
}

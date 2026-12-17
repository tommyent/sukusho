//
//  ScreenshotManager.swift
//  Screendrop
//
//  Created by Fayaz Ahmed Aralikatti on 26/04/26.
//

import SwiftUI
import CoreGraphics
import ImageIO

/// Manages all screenshot capture operations at native Retina resolution.
@Observable
final class ScreenshotManager {
    
    static let shared = ScreenshotManager()
    
    private init() {}
    
    // MARK: - Fullscreen Capture
    
    /// Captures the requested display at full native (Retina) resolution using
    /// the native `screencapture` tool.
    ///
    /// ScreenCaptureKit's display capture re-composites windows itself and drops
    /// the WindowServer's inter-window drop shadows, so windows over a light
    /// background lose their edges. `screencapture` captures the real on-screen
    /// composite (shadows included), matching the window/area capture paths.
    func captureFullscreen(displayID: CGDirectDisplayID?) async -> ScreencaptureOutcome {
        let displayIndex = Self.screencaptureDisplayIndex(for: displayID)
        let outcome = await runScreencapture(args: ["-D", "\(displayIndex)"])
        guard let url = outcome.url else { return outcome }

        // On notched Macs, a fullscreen capture with the menu bar hidden leaves a
        // solid black strip across the top. Trim it (no-op when it isn't black).
        trimEmptyMenuBarIfNeeded(at: url, displayID: displayID)
        return outcome
    }

    /// Maps a `CGDirectDisplayID` to the 1-based index `screencapture -D`
    /// expects (1 = main display, 2 = secondary, …). `CGGetActiveDisplayList`
    /// returns the main display first, matching that ordering.
    private static func screencaptureDisplayIndex(for displayID: CGDirectDisplayID?) -> Int {
        guard let displayID else { return 1 }

        var count: UInt32 = 0
        guard CGGetActiveDisplayList(0, nil, &count) == .success, count > 0 else { return 1 }

        var displays = [CGDirectDisplayID](repeating: 0, count: Int(count))
        guard CGGetActiveDisplayList(count, &displays, &count) == .success else { return 1 }

        if let index = displays.firstIndex(of: displayID) {
            return index + 1
        }
        return 1
    }
    
    // MARK: - Window Capture
    
    /// Uses the native macOS screencapture tool for interactive window selection.
    /// `-w` = click a window, `-o` = no shadow, `-t png` = lossless PNG.
    /// `delaySeconds` maps to screencapture's `-T`, which (like the system
    /// Screenshot app) fires *after* the window has been picked.
    func captureWindow(includeShadow: Bool = false, delaySeconds: Int = 0) async -> ScreencaptureOutcome {
        var args = ["-w"]
        if !includeShadow {
            args.append("-o")
        }
        args.append(contentsOf: delayArguments(delaySeconds))
        return await runScreencapture(args: args)
    }
    
    // MARK: - Area Capture
    
    /// Uses the native macOS screencapture tool for interactive area drag selection.
    /// `-s` = drag to select area, `-t png` = lossless PNG. `delaySeconds` maps
    /// to `-T`, firing after the area has been drawn.
    func captureArea(delaySeconds: Int = 0) async -> ScreencaptureOutcome {
        return await runScreencapture(args: ["-s"] + delayArguments(delaySeconds))
    }

    /// Captures an area already chosen in Sukusho's own picker: `-R` takes
    /// it in global points from the main display's top-left corner. The delay
    /// fires before the capture, as it does after a drag with `-s`.
    ///
    /// `-R` captures whole points (a 102-point-tall area starting on a half
    /// point came out 103 points tall, VM, macOS 27.0.1), so the whole points
    /// around the area are captured and the extra pixels cut off.
    func captureArea(_ rect: CGRect, delaySeconds: Int = 0) async -> ScreencaptureOutcome {
        let outer = rect.integral
        let values = [outer.minX, outer.minY, outer.width, outer.height].map { String(Int($0)) }
        let outcome = await runScreencapture(
            args: ["-R", values.joined(separator: ",")] + delayArguments(delaySeconds)
        )
        guard let url = outcome.url else { return outcome }
        if outer != rect { cropCapture(at: url, of: outer, to: rect) }
        return outcome
    }

    /// Rewrites the PNG of `outer` (in points) as the part of it showing
    /// `rect`, keeping its properties (DPI). Left as it is when it can't be read.
    private func cropCapture(at url: URL, of outer: CGRect, to rect: CGRect) {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else { return }
        let scale = CGFloat(image.width) / outer.width
        let pixels = CGRect(
            x: ((rect.minX - outer.minX) * scale).rounded(), y: ((rect.minY - outer.minY) * scale).rounded(),
            width: (rect.width * scale).rounded(), height: (rect.height * scale).rounded()
        )
        guard let cropped = image.cropping(to: pixels),
              let destination = CGImageDestinationCreateWithURL(url as CFURL, "public.png" as CFString, 1, nil) else {
            return
        }
        CGImageDestinationAddImage(destination, cropped, CGImageSourceCopyPropertiesAtIndex(source, 0, nil))
        CGImageDestinationFinalize(destination)
    }

    /// Builds the `-T <seconds>` delay arguments, or none when the timer is off.
    private func delayArguments(_ seconds: Int) -> [String] {
        seconds > 0 ? ["-T", "\(seconds)"] : []
    }
    
    // MARK: - screencapture CLI runner
    
    /// Runs `/usr/sbin/screencapture` silently off the main thread: the file on success, else a cancel or a failure.
    private func runScreencapture(args: [String]) async -> ScreencaptureOutcome {
        CameraRecordingManager.shared.hidePreviewForScreenshot()
        PreviewWindowCaptureExclusion.shared.beginOwnCapture()
        defer {
            CameraRecordingManager.shared.restorePreviewAfterScreenshot()
            PreviewWindowCaptureExclusion.shared.endOwnCapture()
        }
        let filePath = generateTempPath(extension: "png")
        
        return await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                let process = Process()
                process.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
                process.arguments = args + ["-x", "-t", "png", filePath]
                let errors = Pipe()
                process.standardError = errors
                let file = URL(fileURLWithPath: filePath)
                
                do {
                    try process.run()
                    let message = String(decoding: errors.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
                    process.waitUntilExit()
                    continuation.resume(returning: ScreencaptureOutcome.classify(
                        args: args, file: file, exitStatus: process.terminationStatus,
                        fileExists: FileManager.default.fileExists(atPath: filePath), message: message
                    ))
                } catch {
                    print("screencapture failed: \(error)")
                    continuation.resume(returning: ScreencaptureOutcome.classify(
                        args: args, file: file, exitStatus: nil, fileExists: false,
                        message: error.localizedDescription
                    ))
                }
            }
        }
    }
    
    // MARK: - Notch trimming

    /// Loads the PNG at `url`, trims the empty black menu-bar strip left on
    /// notched displays, and rewrites the file in place when a trim happened.
    /// Preserves the original image properties (e.g. DPI) written by
    /// `screencapture`. A no-op when there's nothing to trim or the feature is
    /// disabled.
    private func trimEmptyMenuBarIfNeeded(at url: URL, displayID: CGDirectDisplayID?) {
        guard let displayID,
              let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
            return
        }

        let trimmed = NotchBarTrimmer.trimmingEmptyMenuBar(image, displayID: displayID)
        // Same reference back means nothing was trimmed - leave the file as-is.
        guard trimmed !== image else { return }

        let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil)
        guard let destination = CGImageDestinationCreateWithURL(
            url as CFURL,
            "public.png" as CFString,
            1,
            nil
        ) else {
            return
        }

        CGImageDestinationAddImage(destination, trimmed, properties)
        CGImageDestinationFinalize(destination)
    }

    // MARK: - Composed Captures

    /// Writes an image Screendrop composed itself, such as a stitched
    /// scrolling capture, to a temp PNG alongside the `screencapture` ones.
    /// Records the display scale as DPI, as `screencapture` does, so a Retina
    /// capture keeps its real size.
    func writeCapture(_ image: CGImage, scale: CGFloat) async -> URL? {
        // Encoding suspends the caller, so reserve a unique name before another capture starts.
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(SukushoFileNames.prefix)_\(UUID()).png")
        return await Task.detached(priority: .userInitiated) {
            autoreleasepool { Self.writePNG(image, to: url, scale: scale) }
        }.value
    }

    nonisolated static func writePNG(_ image: CGImage, to url: URL, scale: CGFloat) -> URL? {
        guard let destination = CGImageDestinationCreateWithURL(
            url as CFURL,
            "public.png" as CFString,
            1,
            nil
        ) else {
            return nil
        }

        let dpi = 72 * scale
        let properties: [CFString: Any] = [kCGImagePropertyDPIWidth: dpi, kCGImagePropertyDPIHeight: dpi]
        CGImageDestinationAddImage(destination, image, properties as CFDictionary)
        return CGImageDestinationFinalize(destination) ? url : nil
    }

    nonisolated static func makePreviewThumbnail(of image: CGImage, maxPixelSize: Int = 640) -> CGImage? {
        let maxSide = max(image.width, image.height)
        guard maxSide > 0 else { return nil }
        if maxSide <= maxPixelSize { return image }
        let scale = Double(maxPixelSize) / Double(maxSide)
        let width = max(1, Int((Double(image.width) * scale).rounded()))
        let height = max(1, Int((Double(image.height) * scale).rounded()))
        let space = image.colorSpace.flatMap { $0.model == .rgb && $0.supportsOutput ? $0 : nil }
            ?? CGColorSpace(name: CGColorSpace.sRGB)!
        let bitmapInfo = CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: space, bitmapInfo: bitmapInfo) else { return nil }
        context.interpolationQuality = .medium
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        return context.makeImage()
    }

    // MARK: - Helpers
    
    /// Generates a unique temp file path for screenshots.
    private func generateTempPath(extension ext: String) -> String {
        ScreenshotFileNaming.uniqueURL(
            for: ScreenshotFileNaming.fileName(extension: ext),
            in: URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
        ).path
    }
}

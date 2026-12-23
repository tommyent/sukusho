//
//  ShakeDetector.swift
//  Screendrop
//
//  Shake to upload: tells a shake of the pointer from an ordinary drag, from
//  its horizontal positions alone, says which files a shelf may share as a
//  gallery, and reads the files a drag carries. Apart from the app, so all
//  three can be tested without events, the drag pasteboard or a Worker.
//

import AppKit
import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// Fires on `reversals` horizontal turns within `window` seconds, each stroke between
/// them at least `minimumStroke` points long. A turn counts once the pointer has come
/// back `minimumStroke` from its furthest point, so jitter and the small corrections
/// of aiming at a drop target never count.
nonisolated struct ShakeDetector: Sendable {
    /// A wrist shake is about 3 to 6 strokes a second, 50 to 200 points each; a hand
    /// tremor or a correction near a target is under 30.
    var minimumStroke: CGFloat = 40
    var reversals = 3
    /// Three turns in half a second is a shake of 2 Hz or faster: slower wiggles are aiming.
    var window: TimeInterval = 0.5

    private var direction: CGFloat = 0
    /// The furthest point of the stroke so far, and when the pointer was there.
    private var extreme: (x: CGFloat, time: TimeInterval)?
    /// Before the first stroke: the range covered, to tell its direction.
    private var low: CGFloat = .infinity
    private var high: CGFloat = -.infinity
    private var turns: [TimeInterval] = []
    private var lastTime: TimeInterval?

    init() {}

    /// Adds a pointer sample; true when it completes a shake, which starts the count over.
    mutating func add(x: CGFloat, time: TimeInterval) -> Bool {
        // A pause ends the shake.
        if let lastTime, time - lastTime > window { reset() }
        lastTime = time
        guard let current = extreme, direction != 0 else {
            low = min(low, x)
            high = max(high, x)
            if high - low >= minimumStroke {
                direction = x == high ? 1 : -1
                extreme = (x, time)
            }
            return false
        }
        if (x - current.x) * direction > 0 {
            extreme = (x, time)
        } else if (current.x - x) * direction >= minimumStroke {
            turns.append(current.time)
            direction = -direction
            extreme = (x, time)
            if turns.count > reversals { turns.removeFirst() }
            if turns.count == reversals, let first = turns.first, current.time - first <= window {
                reset()
                return true
            }
        }
        return false
    }

    mutating func reset() {
        direction = 0
        extreme = nil
        low = .infinity
        high = -.infinity
        turns = []
        lastTime = nil
    }
}

nonisolated enum ShakeShelfFiles {
    /// The files a drag carries, in its order; anything on the pasteboard that isn't a file is left out.
    /// A drop reads them from the drop's own pasteboard, inside the drop.
    static func fileURLs(on pasteboard: NSPasteboard) -> [URL] {
        pasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
    }

    /// Several images, all of a kind Image I/O reads, can go up as one gallery when
    /// the Worker has galleries; a gallery's images need a thumbnail each.
    static func canShareGallery(_ files: [URL], workerSupportsGalleries: Bool) -> Bool {
        guard workerSupportsGalleries, CloudGalleryAPI.canShare(count: files.count, includesRecording: false) else { return false }
        let readable = Set(CGImageSourceCopyTypeIdentifiers() as? [String] ?? [])
        return files.allSatisfy { file in
            guard let type = UTType(filenameExtension: file.pathExtension) else { return false }
            return type.conforms(to: .image) && readable.contains(type.identifier)
        }
    }

    /// Names what a drop held that isn't a file.
    static func leftOutDetail(_ folders: [URL]) -> String {
        folders.map(\.lastPathComponent).joined(separator: ", ")
            + ". Drop the files inside \(folders.count == 1 ? "it" : "them") instead."
    }

    /// True only for a deliberate Option-click on Save. VoiceOver activates controls with Control-Option-Space
    /// (or via Accessibility without a mouse event), which must stay ordinary Save.
    static func wantsFolderPicker(eventType: NSEvent.EventType?, modifiers: NSEvent.ModifierFlags) -> Bool {
        guard eventType == .leftMouseUp || eventType == .leftMouseDown else { return false }
        return modifiers.intersection([.option, .control, .command, .shift]) == .option
    }

    /// Explicit keyboard route (⇧⌘S) for Save to Folder…, independent of Option-click and VoiceOver activation.
    static func isSaveToFolderShortcut(eventType: NSEvent.EventType?, characters: String?, modifiers: NSEvent.ModifierFlags) -> Bool {
        guard eventType == .keyDown, characters?.lowercased() == "s" else { return false }
        return modifiers.intersection([.command, .shift, .option, .control]) == [.command, .shift]
    }
}

/// Pure drop-target geometry and drag-operation rules for the shake shelf, kept here so hostless tests cover them.
nonisolated enum ShakeShelfDrop {
    /// The visible glass pill inside the panel's outer shadow margin.
    static func pillFrame(in bounds: CGRect, margin: CGFloat) -> CGRect {
        let inset = max(0, margin)
        guard bounds.width > inset * 2, bounds.height > inset * 2 else { return bounds }
        return bounds.insetBy(dx: inset, dy: inset)
    }

    /// Where the steps card opens beside the tray: to the left, else to the right. With room on neither side the tray
    /// moves over, as far as it has to. Frames have `margin` around the glass on every side; the cards stand 10 pt apart.
    static func stepsPlace(tray: CGRect, steps: CGSize, in bounds: CGRect, margin: CGFloat) -> (tray: CGRect, steps: CGRect) {
        let overlap = 2 * margin - 10
        var tray = tray
        var x = tray.minX + overlap - steps.width
        if x < bounds.minX {
            x = tray.maxX - overlap
            if x + steps.width > bounds.maxX {
                // Whichever side needs the shorter move.
                let right = bounds.minX - (tray.minX + overlap - steps.width), left = x + steps.width - bounds.maxX
                tray.origin.x += right <= left ? right : -left
                x = right <= left ? bounds.minX : tray.maxX - overlap
            }
        }
        let y = max(tray.maxY - steps.height, bounds.minY)
        return (tray, CGRect(x: x, y: y, width: steps.width, height: steps.height))
    }

    /// Drag operation reported while a file drag is inside the shelf's visible pill.
    /// Over a tile: `.copy` (showing the `+` badge) when the source allows it, else `.generic` or whatever the source allows.
    /// Over the pill's inset, tile gaps, or caption: still a non-empty operation (`.generic`, no `+` badge) so macOS keeps
    /// the shelf as the exclusive drag destination and never lets the drag fall through to Finder behind it; releasing
    /// outside a tile is still rejected in `prepareForDragOperation`.
    static func dragOperation(overTile: Bool, sourceMask: NSDragOperation) -> NSDragOperation {
        guard !sourceMask.isEmpty else { return [] }
        if overTile {
            if sourceMask.contains(.copy) { return .copy }
            if sourceMask.contains(.generic) { return .generic }
            return sourceMask
        }
        if sourceMask.contains(.generic) { return .generic }
        if sourceMask.contains(.copy) { return .copy }
        return sourceMask
    }

    /// The index of the tile rect containing `point`, or nil over gaps, inset or caption.
    static func tileIndex(at point: CGPoint, in rects: [CGRect]) -> Int? {
        rects.firstIndex { $0.contains(point) }
    }

    /// The shelf caption below the tiles: names the targeted button while hovering so a large Finder
    /// drag thumbnail can't hide which action will run.
    static func caption(fileNames: [String], targetedTitle: String?, targetedIsShare: Bool,
                        offersShare: Bool, isUploading: Bool) -> String {
        let what = fileNames.count == 1 ? fileNames[0] : "\(fileNames.count) files"
        if let targetedTitle {
            return targetedIsShare ? "\(targetedTitle) · \(what) · ⌥ skips options" : "\(targetedTitle) · \(what)"
        }
        if isUploading { return "\(what) · still uploading the last ones" }
        return offersShare ? "\(what) · ⌥ skips options" : what
    }
}

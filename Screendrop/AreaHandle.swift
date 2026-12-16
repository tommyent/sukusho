import AppKit
import CoreGraphics
import Foundation
import QuartzCore

/// The eight handles of an area being adjusted: four corners and four edges.
nonisolated enum AreaHandle: CaseIterable, Sendable {
    case bottomLeft, bottom, bottomRight, right, topRight, top, topLeft, left

    static let size: CGFloat = 9

    /// Where this handle sits on `area`, in the same (unflipped) coordinates.
    func rect(in area: CGRect) -> CGRect {
        let x: CGFloat = switch self {
        case .bottomLeft, .left, .topLeft: area.minX
        case .bottom, .top: area.midX
        case .bottomRight, .right, .topRight: area.maxX
        }
        let y: CGFloat = switch self {
        case .bottomLeft, .bottom, .bottomRight: area.minY
        case .left, .right: area.midY
        case .topLeft, .top, .topRight: area.maxY
        }
        return CGRect(x: x - Self.size / 2, y: y - Self.size / 2, width: Self.size, height: Self.size)
    }

    /// `area` moved (no handle) or resized by its handle by `delta`, kept inside `bounds` and at least `minimum` wide
    /// and high. A resize keeps the opposite edges where they are.
    static func adjust(_ area: CGRect, handle: AreaHandle?, by delta: CGSize, within bounds: CGRect, minimum: CGFloat) -> CGRect {
        guard let handle else {
            let x = min(max(area.minX + delta.width, bounds.minX), bounds.maxX - area.width)
            let y = min(max(area.minY + delta.height, bounds.minY), bounds.maxY - area.height)
            return CGRect(x: x, y: y, width: area.width, height: area.height)
        }
        var minX = area.minX, maxX = area.maxX, minY = area.minY, maxY = area.maxY
        switch handle {
        case .bottomLeft, .left, .topLeft: minX = min(max(minX + delta.width, bounds.minX), maxX - minimum)
        case .bottomRight, .right, .topRight: maxX = max(min(maxX + delta.width, bounds.maxX), minX + minimum)
        case .bottom, .top: break
        }
        switch handle {
        case .bottomLeft, .bottom, .bottomRight: minY = min(max(minY + delta.height, bounds.minY), maxY - minimum)
        case .topLeft, .top, .topRight: maxY = max(min(maxY + delta.height, bounds.maxY), minY + minimum)
        case .left, .right: break
        }
        return CGRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
    }
}

/// When the area picker gives up as cancelled because macOS's own Screenshot UI is running (sd-7l2f). One ⇧⌘5 opens both
/// Capture Text's picker and macOS's Screenshot toolbar; the toolbar takes Escape without Sukusho losing the keyboard or
/// another app activating (seen in the VM), and a stray click deliberately leaves the picker open, so it dimmed the
/// screen until a second Escape. macOS starts that UI afresh, as com.apple.screencaptureui, for each ⇧⌘5, and it quits
/// when done.
nonisolated enum AreaPickerSystemScreenshot {
    static let bundleID = "com.apple.screencaptureui"

    /// `running`: the apps the running-applications list reports as newly started.
    static func endsPicker(running bundleIDs: [String?]) -> Bool {
        bundleIDs.contains(bundleID)
    }
}

/// Which selection a queued "Screenshot UI started" belongs to (Sol, SP-1): each selection gets its own generation, and
/// closing one moves on, so a callback queued for a picker that has since closed can't cancel one opened after it.
nonisolated struct AreaPickerSession {
    private(set) var generation = 0
    private(set) var isOpen = false

    /// A new selection; the callbacks scheduled for it carry the returned generation.
    mutating func open() -> Int {
        generation += 1
        isOpen = true
        return generation
    }

    /// The selection ended, however it ended: everything already queued for it is now stale.
    mutating func close() {
        generation += 1
        isOpen = false
    }

    /// Whether a callback scheduled for `generation`, reporting `running`, cancels the open selection.
    func cancels(_ generation: Int, running bundleIDs: [String?]) -> Bool {
        isOpen && generation == self.generation && AreaPickerSystemScreenshot.endsPicker(running: bundleIDs)
    }
}

/// The horizontal and vertical hairline guides through the pointer.
nonisolated struct AreaPickerGuides: Equatable, Sendable {
    static let outlineWidth: CGFloat = 2
    static let hairlineWidth: CGFloat = 1
    private static let stripHalfWidth: CGFloat = outlineWidth / 2 + 1

    let x: CGFloat
    let y: CGFloat

    /// Pixel-aligned coordinates for the guide lines on one display, or nil when the pointer isn't on this display.
    static func position(
        pointer: CGPoint?,
        in bounds: CGRect,
        backingScale: CGFloat
    ) -> AreaPickerGuides? {
        guard let pointer,
              pointer.x >= bounds.minX, pointer.x <= bounds.maxX,
              pointer.y >= bounds.minY, pointer.y <= bounds.maxY else { return nil }
        return AreaPickerGuides(
            x: align(pointer.x, in: bounds.minX...bounds.maxX, scale: backingScale),
            y: align(pointer.y, in: bounds.minY...bounds.maxY, scale: backingScale)
        )
    }

    /// Which display owns `point` in global AppKit coordinates, using `ActiveDisplayResolver`'s nonflipped
    /// `NSMouseInRect` rule (`minX <= x < maxX`, `minY < y <= maxY`), so a shared seam belongs to at most one display.
    /// Falls back to an inclusive outer-edge check only when no display matches `NSMouseInRect`.
    static func owningDisplayIndex(for point: CGPoint, in displayFrames: [CGRect]) -> Int? {
        if let index = displayFrames.firstIndex(where: { NSMouseInRect(point, $0, false) }) {
            return index
        }
        return displayFrames.firstIndex(where: {
            point.x >= $0.minX && point.x <= $0.maxX && point.y >= $0.minY && point.y <= $0.maxY
        })
    }

    /// Separate vertical and horizontal dirty strips to invalidate when guides move from `previous` to `current`.
    /// Empty when the aligned coordinates did not change; never merges perpendicular strips into one bounding box.
    static func dirtyRects(from previous: AreaPickerGuides?, to current: AreaPickerGuides?, in bounds: CGRect) -> [CGRect] {
        guard previous != current else { return [] }
        var rects: [CGRect] = []
        if previous?.x != current?.x {
            if let previous { rects.append(previous.verticalStrip(in: bounds)) }
            if let current { rects.append(current.verticalStrip(in: bounds)) }
        }
        if previous?.y != current?.y {
            if let previous { rects.append(previous.horizontalStrip(in: bounds)) }
            if let current { rects.append(current.horizontalStrip(in: bounds)) }
        }
        return rects.filter { !$0.isEmpty }
    }

    func verticalStrip(in bounds: CGRect) -> CGRect {
        CGRect(x: x - Self.stripHalfWidth, y: bounds.minY, width: Self.stripHalfWidth * 2, height: bounds.height)
            .intersection(bounds)
    }

    func horizontalStrip(in bounds: CGRect) -> CGRect {
        CGRect(x: bounds.minX, y: y - Self.stripHalfWidth, width: bounds.width, height: Self.stripHalfWidth * 2)
            .intersection(bounds)
    }

    /// Snaps a 1-point stroke center to whole pixels: half-pixel offset on odd scales (1x), whole-pixel on even (2x).
    private static func align(_ value: CGFloat, in range: ClosedRange<CGFloat>, scale: CGFloat) -> CGFloat {
        let s = max(1, scale)
        if Int(s.rounded()).isMultiple(of: 2) {
            return min(max((value * s).rounded() / s, range.lowerBound), range.upperBound)
        }
        let half = 0.5 / s
        guard range.upperBound - range.lowerBound >= 1 / s else { return (range.lowerBound + range.upperBound) / 2 }
        let snapped = ((value * s).rounded(.down) + 0.5) / s
        return min(max(snapped, range.lowerBound + half), range.upperBound - half)
    }
}

/// Pure geometry for zero-backing-store `CALayer` area overlays (dim strips, borders, and hairline guides).
nonisolated enum RecordingAreaOverlayLayout {
    static let dimAlpha: CGFloat = 0.28
    static let borderAlpha: CGFloat = 0.96
    static let borderWidth: CGFloat = 2
    /// Gap between `highlightRect` and the inner edge of the 2 pt highlight border, matching the old
    /// centered 2 pt stroke on `highlightRect.insetBy(dx: -2, dy: -2)` (outer edge -3, inner edge -1).
    static let highlightBorderGap: CGFloat = 1

    /// Four non-overlapping rectangles covering `bounds` outside `holeRect` (bottom, top, left, right).
    /// Non-overlapping strips are required because `dimAlpha` (0.28) would double-blend on any overlap.
    /// When `holeRect` is nil or does not intersect `bounds`, returns `[bounds, .zero, .zero, .zero]`.
    static func dimRects(in bounds: CGRect, around holeRect: CGRect?) -> [CGRect] {
        guard let holeRect else {
            return [bounds, .zero, .zero, .zero]
        }
        let hole = holeRect.intersection(bounds)
        guard !hole.isNull, !hole.isEmpty else {
            return [bounds, .zero, .zero, .zero]
        }
        let bottom = CGRect(
            x: bounds.minX,
            y: bounds.minY,
            width: bounds.width,
            height: max(0, hole.minY - bounds.minY)
        )
        let top = CGRect(
            x: bounds.minX,
            y: hole.maxY,
            width: bounds.width,
            height: max(0, bounds.maxY - hole.maxY)
        )
        let left = CGRect(
            x: bounds.minX,
            y: hole.minY,
            width: max(0, hole.minX - bounds.minX),
            height: hole.height
        )
        let right = CGRect(
            x: hole.maxX,
            y: hole.minY,
            width: max(0, bounds.maxX - hole.maxX),
            height: hole.height
        )
        return [bottom, top, left, right]
    }

    /// Frame for a `CALayer` with `borderWidth == 2` (drawn inward) so the highlight border sits 1 pt
    /// outside `highlightRect` (spanning -3 pt to -1 pt around `highlightRect`).
    static func highlightBorderFrame(for highlightRect: CGRect) -> CGRect {
        let inset = -(highlightBorderGap + borderWidth)
        return highlightRect.insetBy(dx: inset, dy: inset)
    }

    /// Frame for a `CALayer` with `borderWidth == 2` (drawn inward) matching a centered 2 pt stroke on `rect`.
    static func selectionBorderFrame(for rect: CGRect) -> CGRect {
        let half = borderWidth / 2
        return rect.insetBy(dx: -half, dy: -half)
    }

    /// Corner radius for a `CALayer` border matching a centered 2 pt stroke on a rounded rect.
    static func selectionBorderCornerRadius(isScreenshot: Bool) -> CGFloat {
        isScreenshot ? 0 : 4 + borderWidth / 2
    }

    /// Frames for the four crosshair guide layers in z-order: vertical outline, horizontal outline,
    /// vertical hairline, horizontal hairline.
    static func guideFrames(for guides: AreaPickerGuides, in bounds: CGRect) -> [CGRect] {
        let halfOutline = AreaPickerGuides.outlineWidth / 2
        let halfHairline = AreaPickerGuides.hairlineWidth / 2
        return [
            CGRect(x: guides.x - halfOutline, y: bounds.minY, width: AreaPickerGuides.outlineWidth, height: bounds.height),
            CGRect(x: bounds.minX, y: guides.y - halfOutline, width: bounds.width, height: AreaPickerGuides.outlineWidth),
            CGRect(x: guides.x - halfHairline, y: bounds.minY, width: AreaPickerGuides.hairlineWidth, height: bounds.height),
            CGRect(x: bounds.minX, y: guides.y - halfHairline, width: bounds.width, height: AreaPickerGuides.hairlineWidth),
        ]
    }
}

/// Manages 4 solid dim `CALayer`s and 1 hollow border `CALayer` with zero `CABackingStore` allocation.
@MainActor
final class RecordingAreaOverlayLayers {
    static let disabledActions: [String: any CAAction] = [
        "bounds": NSNull(),
        "position": NSNull(),
        "frame": NSNull(),
        "hidden": NSNull(),
        "backgroundColor": NSNull(),
        "borderColor": NSNull(),
        "borderWidth": NSNull(),
        "cornerRadius": NSNull(),
    ]

    let dimLayers: [CALayer]
    let borderLayer: CALayer

    init() {
        let dimColor = NSColor.black.withAlphaComponent(RecordingAreaOverlayLayout.dimAlpha).cgColor
        dimLayers = (0..<4).map { _ in
            let layer = CALayer()
            layer.backgroundColor = dimColor
            layer.actions = Self.disabledActions
            return layer
        }

        let border = CALayer()
        border.backgroundColor = nil
        border.borderWidth = RecordingAreaOverlayLayout.borderWidth
        border.borderColor = NSColor.white.withAlphaComponent(RecordingAreaOverlayLayout.borderAlpha).cgColor
        border.actions = Self.disabledActions
        borderLayer = border
    }

    func attach(to hostLayer: CALayer) {
        for layer in dimLayers where layer.superlayer !== hostLayer {
            hostLayer.addSublayer(layer)
        }
        if borderLayer.superlayer !== hostLayer {
            hostLayer.addSublayer(borderLayer)
        }
    }

    func update(
        bounds: CGRect,
        holeRect: CGRect?,
        borderFrame: CGRect?,
        borderColor: CGColor? = nil,
        cornerRadius: CGFloat = 0
    ) {
        let rects = RecordingAreaOverlayLayout.dimRects(in: bounds, around: holeRect)
        for (layer, rect) in zip(dimLayers, rects) {
            let empty = rect.isEmpty
            layer.isHidden = empty
            if !empty {
                layer.frame = rect
            }
        }
        if let borderFrame, !borderFrame.isEmpty {
            borderLayer.isHidden = false
            borderLayer.frame = borderFrame
            borderLayer.cornerRadius = cornerRadius
            if let borderColor {
                borderLayer.borderColor = borderColor
            }
        } else {
            borderLayer.isHidden = true
        }
    }

    func detach() {
        for layer in dimLayers {
            layer.removeFromSuperlayer()
        }
        borderLayer.removeFromSuperlayer()
    }
}

/// Zero-backing-store highlight overlay view used while an area recording or Scrolling Capture runs.
/// Uses `wantsUpdateLayer = true` with 4 solid dim `CALayer`s and 1 hollow border `CALayer` so AppKit
/// never allocates a display-sized `CABackingStore` / `CA Whippet Drawable` `IOSurface`.
@MainActor
final class RecordingAreaHighlightView: NSView {
    let highlightRect: CGRect
    let overlayLayers = RecordingAreaOverlayLayers()

    override var wantsUpdateLayer: Bool { true }

    init(frame frameRect: NSRect, highlightRect: CGRect) {
        self.highlightRect = highlightRect
        super.init(frame: frameRect)
        wantsLayer = true
        if let rootLayer = layer {
            configure(rootLayer)
        }
    }

    required init?(coder: NSCoder) {
        nil
    }

    override func makeBackingLayer() -> CALayer {
        let rootLayer = CALayer()
        rootLayer.actions = RecordingAreaOverlayLayers.disabledActions
        return rootLayer
    }

    override func updateLayer() {
        guard let rootLayer = layer else { return }
        configure(rootLayer)
    }

    override func layout() {
        super.layout()
        guard let rootLayer = layer else { return }
        configure(rootLayer)
    }

    private func configure(_ rootLayer: CALayer) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        rootLayer.backgroundColor = nil
        rootLayer.contents = nil
        overlayLayers.attach(to: rootLayer)
        overlayLayers.update(
            bounds: bounds,
            holeRect: highlightRect,
            borderFrame: RecordingAreaOverlayLayout.highlightBorderFrame(for: highlightRect),
            borderColor: NSColor.white.withAlphaComponent(RecordingAreaOverlayLayout.borderAlpha).cgColor,
            cornerRadius: 0
        )
        CATransaction.commit()
    }

    func teardown() {
        overlayLayers.detach()
        layer?.contents = nil
    }
}

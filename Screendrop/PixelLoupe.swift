import CoreGraphics
import Foundation

/// The colour picker's circular loupe: 11 × 11 pixels at 11 pt in a ring of the colour under the pointer, with the
/// hex pill between the loupe and the pointer. The editor's Shift loupe and the screen's Color Picker share it.
nonisolated enum PixelLoupeLayout {
    static let cells = 11
    static let cell: CGFloat = 11
    static let ring: CGFloat = 7
    /// The outer circle, ring included.
    static var diameter: CGFloat { CGFloat(cells) * cell + 2 * ring }
    static let pillHeight: CGFloat = 24
    /// How far the pill reaches over the ring.
    static let pillOverlap: CGFloat = 8
    /// Between the pill and the pointer.
    static let gap: CGFloat = 14

    struct Placement: Equatable {
        /// The loupe's outer circle.
        var loupe: CGRect
        var pillCenter: CGPoint
        var isBelow: Bool
    }

    /// Centred above `pointer`, the pill between them; below it where the top of `bounds` has no room. Near the sides
    /// it slides to stay inside `bounds`, and the pill stays centred under it.
    static func placement(pointer: CGPoint, in bounds: CGRect) -> Placement {
        let reach = gap + pillHeight - pillOverlap + diameter
        let isBelow = pointer.y - reach < bounds.minY
        let pillY = isBelow ? pointer.y + gap + pillHeight / 2 : pointer.y - gap - pillHeight / 2
        let loupeY = isBelow ? pillY + pillHeight / 2 - pillOverlap : pillY - pillHeight / 2 + pillOverlap - diameter
        let half = diameter / 2
        let x = min(max(pointer.x, bounds.minX + half), max(bounds.minX + half, bounds.maxX - half))
        return Placement(loupe: CGRect(x: x - half, y: loupeY, width: diameter, height: diameter),
                         pillCenter: CGPoint(x: x, y: pillY), isBelow: isBelow)
    }

    /// The centre of the pixel `dx`, `dy` physical pixels from the one under `point`, clamped to `pixelSize`.
    /// Callers must pass the previous sub-point centre (not a truncated integer OS cursor position) so 1-pixel
    /// nudging on 2x/3x displays steps through every odd and even physical pixel without stalling or skipping.
    static func nudgedPoint(from point: CGPoint, dx: Int, dy: Int, pixelSize: (width: Int, height: Int),
                            in boundsSize: CGSize) -> CGPoint? {
        guard boundsSize.width > 0, boundsSize.height > 0, pixelSize.width > 0, pixelSize.height > 0 else { return nil }
        let scaleX = CGFloat(pixelSize.width) / boundsSize.width
        let scaleY = CGFloat(pixelSize.height) / boundsSize.height
        let x = min(max(Int((point.x * scaleX).rounded(.down)) + dx, 0), pixelSize.width - 1)
        let y = min(max(Int((point.y * scaleY).rounded(.down)) + dy, 0), pixelSize.height - 1)
        return CGPoint(x: (CGFloat(x) + 0.5) / scaleX, y: (CGFloat(y) + 0.5) / scaleY)
    }
}

/// Shift's loupe while the eyedropper is armed: shown while Shift is held, and a tap under `tapLimit` keeps it until
/// the next tap.
nonisolated struct PixelLoupeShift {
    static let tapLimit: Duration = .milliseconds(250)
    private(set) var isShown = false
    private var pressedAt: ContinuousClock.Instant?
    private var wasKept = false

    mutating func shift(isDown: Bool, at now: ContinuousClock.Instant) {
        if isDown {
            guard pressedAt == nil else { return }
            pressedAt = now
            wasKept = isShown
            isShown = true
        } else if let pressedAt {
            self.pressedAt = nil
            // A hold ends with its release; a tap keeps the loupe, or puts away one that was kept.
            if now - pressedAt >= Self.tapLimit || wasKept { isShown = false }
        }
    }
}

/// Draws the loupe into a y-down context (a SwiftUI `Canvas`, or a flipped `NSView`): the pixels in the image's own
/// profile, nearest neighbour, dark past the image's edges; a faint grid; the centre pixel boxed white over black; and
/// a ring of `ringColor` between a dark outer hairline and a fainter inner one, over a soft shadow.
nonisolated enum PixelLoupeRenderer {
    static func draw(in context: CGContext, loupe: CGRect, image: CGImage, pixel: PixelPoint, ringColor: CGColor) {
        let cells = PixelLoupeLayout.cells, cell = PixelLoupeLayout.cell, half = cells / 2
        let inner = loupe.insetBy(dx: PixelLoupeLayout.ring, dy: PixelLoupeLayout.ring)
        context.saveGState()
        context.setShadow(offset: .zero, blur: 10, color: CGColor(gray: 0, alpha: 0.4))
        context.setFillColor(ringColor)
        context.fillEllipse(in: loupe)
        context.restoreGState()

        context.saveGState()
        context.addEllipse(in: inner)
        context.clip()
        context.setFillColor(CGColor(gray: 0.08, alpha: 1))
        context.fill(inner)
        let wanted = CGRect(x: pixel.x - half, y: pixel.y - half, width: cells, height: cells)
        let source = wanted.intersection(CGRect(x: 0, y: 0, width: image.width, height: image.height))
        if !source.isNull, let pixels = image.cropping(to: source) {
            let target = CGRect(x: inner.minX + (source.minX - wanted.minX) * cell, y: inner.minY + (source.minY - wanted.minY) * cell,
                                width: source.width * cell, height: source.height * cell)
            context.saveGState()
            // Core Graphics draws images y-up.
            context.translateBy(x: target.minX, y: target.maxY)
            context.scaleBy(x: 1, y: -1)
            context.interpolationQuality = .none
            context.draw(pixels, in: CGRect(origin: .zero, size: target.size))
            context.restoreGState()
        }
        context.beginPath()
        for step in 1..<cells {
            let offset = CGFloat(step) * cell
            context.move(to: CGPoint(x: inner.minX + offset, y: inner.minY))
            context.addLine(to: CGPoint(x: inner.minX + offset, y: inner.maxY))
            context.move(to: CGPoint(x: inner.minX, y: inner.minY + offset))
            context.addLine(to: CGPoint(x: inner.maxX, y: inner.minY + offset))
        }
        context.setStrokeColor(CGColor(gray: 0, alpha: 0.18))
        context.setLineWidth(0.5)
        context.strokePath()
        let box = CGRect(x: inner.minX + CGFloat(half) * cell, y: inner.minY + CGFloat(half) * cell, width: cell, height: cell)
        context.setStrokeColor(CGColor(gray: 0, alpha: 0.7))
        context.setLineWidth(2.5)
        context.stroke(box)
        context.setStrokeColor(CGColor(gray: 1, alpha: 1))
        context.setLineWidth(1)
        context.stroke(box)
        context.restoreGState()

        context.setStrokeColor(CGColor(gray: 0, alpha: 0.45))
        context.setLineWidth(1)
        context.strokeEllipse(in: inner.insetBy(dx: -0.5, dy: -0.5))
        context.setStrokeColor(CGColor(gray: 0, alpha: 0.6))
        context.strokeEllipse(in: loupe.insetBy(dx: 0.5, dy: 0.5))
    }
}

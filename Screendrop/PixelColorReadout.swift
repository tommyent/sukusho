import AppKit
import SwiftUI

/// The eyedropper's readout, flat over the scene like the ruler's labels: inside the camera's projection it tilted
/// with the scene and its clip and Bleed cut it off. The glass badge beside the pointer, or with Shift the circular
/// loupe above it, both kept inside the viewport below the tool dock.
struct PixelColorReadout: View {
    let probe: PixelProbe
    let color: PixelColor
    /// The pointer in canvas points, after the camera's unproject.
    let pointer: CGPoint
    let imageFrame: CGRect
    let projection: AnnotationCameraProjection

    /// Room around the loupe for its shadow.
    private static let shadowRoom: CGFloat = 12

    var body: some View {
        GeometryReader { proxy in
            let reserve = AnnotationToolDock.canvasReserve
            let bounds = CGRect(x: 0, y: reserve, width: proxy.size.width, height: max(0, proxy.size.height - reserve))
            let screen = projection.project(pointer)
            if probe.showsColorLoupe, let buffer = probe.readableBuffer, let pixel = buffer.pixel(at: pointer, imageFrame: imageFrame) {
                let placement = PixelLoupeLayout.placement(pointer: screen, in: bounds)
                let room = Self.shadowRoom
                let ring = CGColor(srgbRed: CGFloat(color.red) / 255, green: CGFloat(color.green) / 255,
                                   blue: CGFloat(color.blue) / 255, alpha: 1)
                Canvas { context, _ in
                    context.withCGContext { cg in
                        PixelLoupeRenderer.draw(in: cg, loupe: CGRect(origin: CGPoint(x: room, y: room), size: placement.loupe.size),
                                                image: buffer.image, pixel: pixel, ringColor: ring)
                    }
                }
                .frame(width: placement.loupe.width + 2 * room, height: placement.loupe.height + 2 * room)
                .position(x: placement.loupe.midX, y: placement.loupe.midY)
                PixelLoupePill(hex: probe.copiedHex ?? color.hex, copied: probe.copiedHex != nil)
                    .position(placement.pillCenter)
            } else {
                let badge = PixelColorBadge(color: color, copiedHex: probe.copiedHex)
                let frame = Self.badgeFrame(beside: screen, size: badge.size, in: bounds)
                badge.position(x: frame.midX, y: frame.midY)
            }
        }
        .allowsHitTesting(false)
    }

    /// Above and to the right of the pointer, as it always was; past an edge it moves to the other side.
    private static func badgeFrame(beside pointer: CGPoint, size: CGSize, in bounds: CGRect) -> CGRect {
        var frame = CGRect(x: pointer.x + 14, y: pointer.y - 10 - size.height, width: size.width, height: size.height)
        if frame.maxX > bounds.maxX { frame.origin.x = pointer.x - 14 - size.width }
        if frame.minY < bounds.minY { frame.origin.y = pointer.y + 10 }
        frame.origin.x = min(max(frame.minX, bounds.minX), bounds.maxX - size.width)
        frame.origin.y = min(max(frame.minY, bounds.minY), bounds.maxY - size.height)
        return frame
    }
}

/// The loupe's hex in a dark capsule with a dot of the colour, as in the reference.
struct PixelLoupePill: View {
    let hex: String
    var copied = false

    var body: some View {
        HStack(spacing: 6) {
            Circle()
                .fill(Color(clipboardHex: hex) ?? .clear)
                .frame(width: 10, height: 10)
                .overlay(Circle().strokeBorder(.white.opacity(0.5), lineWidth: 0.5))
            Text(copied ? "Copied \(hex)" : hex)
                .font(.system(size: 12, weight: .semibold, design: .monospaced))
                .foregroundStyle(.white)
        }
        .padding(.horizontal, DS.Space.l)
        .frame(height: PixelLoupeLayout.pillHeight)
        .background(Color.black.opacity(0.85), in: Capsule())
        .overlay(Capsule().strokeBorder(.white.opacity(0.15), lineWidth: 0.5))
        .fixedSize()
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(copied ? "Copied \(hex)" : "Color under the pointer, \(hex)")
    }
}

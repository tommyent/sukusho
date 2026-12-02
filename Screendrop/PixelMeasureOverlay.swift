import SwiftUI

/// The arrow-key ruler over the canvas (sd-p31, sd-855v), Shottr's way: while
/// 1/2 or ↑/↓/←/→ is held, or the dock's Measure tool is armed, a line (or
/// crosshair) runs through the pointer from edge to edge with end bars and one
/// horizontal label. Option switches to sensitive faint-edge mode; Shift
/// includes the border pixels. With the dock's ruler, the canvas's clicks
/// place a two-point measurement, drawn here with a loupe that shows the
/// pixel a click takes. The overlay itself takes no clicks.
struct PixelMeasureOverlay: View {
    let probe: PixelProbe
    let axis: PixelMeasureAxis
    /// The rect the image occupies, in canvas points.
    let imageFrame: CGRect
    /// The pointer in canvas points, after the camera's unproject.
    let pointer: CGPoint?
    /// The dock's crosshair draws both rulers with one shared label.
    var crossAxis: PixelMeasureAxis?
    /// The dock's ruler: clicks measure between two points, with the loupe.
    var placesPoints = false

    static let tint = Color(red: 0.93, green: 0.29, blue: 0.07)

    private var sensitivity: PixelMeasureSensitivity { probe.measureSensitivity }

    var body: some View {
        GeometryReader { proxy in
            ZStack(alignment: .topLeading) {
                if placesPoints, let buffer = probe.buffer {
                    twoPointLayer(buffer, size: proxy.size)
                } else {
                    hoverRuler(size: proxy.size)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    var ruler: PixelRuler? { ruler(axis) }

    private func ruler(_ axis: PixelMeasureAxis) -> PixelRuler? {
        guard let pointer, let buffer = probe.buffer else { return nil }
        return PixelRuler(buffer: buffer, imageFrame: imageFrame, pointer: pointer, axis: axis,
                          includingBorder: probe.includesMeasureBorder, sensitivity: sensitivity,
                          pixelsPerPoint: probe.pixelsPerPoint)
    }

    /// The edge ruler through the pointer: one axis, or the dock's crosshair.
    @ViewBuilder
    private func hoverRuler(size: CGSize) -> some View {
        if let ruler {
            line(ruler)
            if let crossAxis, let other = self.ruler(crossAxis), let pointer {
                line(other)
                crosshairLabel(ruler, other, pointer: pointer, size: size)
            } else {
                label(ruler)
            }
        }
    }

    /// The dock's ruler (sd-855v): the hover crosshair until a click starts a
    /// two-point line, which then follows the pointer, locked across or down,
    /// until a second click ends it. The loupe shows the pixel a click takes.
    /// Right after the second click the result shows alone, until the pointer moves.
    @ViewBuilder
    private func twoPointLayer(_ buffer: PixelBuffer, size: CGSize) -> some View {
        let twoPoint = probe.twoPoint
        let resting = probe.measureRestPoint != nil
        // The pixel a click takes: on the image to start, the click's own end to end.
        let target = twoPoint.isPlacing
            ? twoPoint.start.flatMap { start in
                pointer.flatMap {
                    PixelTwoPoint.end(from: start, toward: $0, imageFrame: imageFrame, width: buffer.width, height: buffer.height)
                }
            }
            : pointer.flatMap { buffer.pixel(at: $0, imageFrame: imageFrame) }
        let pointerLabelRoom = CGSize(width: twoPoint.isPlacing ? 130 : sensitivity == .sensitive ? 290 : 220, height: 20)

        if !twoPoint.isPlacing, !resting {
            hoverRuler(size: size)
        }
        if let start = twoPoint.start, let end = twoPoint.end ?? target {
            let measured = PixelRuler(from: start, to: end, width: buffer.width, height: buffer.height,
                                      imageFrame: imageFrame, pixelsPerPoint: probe.pixelsPerPoint)
            line(measured)
            if twoPoint.isPlacing, let pointer {
                // Beside the pointer, where the crosshair's label was, so the loupe stays clear of it.
                pill(measured.label).frame(width: pointerLabelRoom.width, alignment: labelAlignment(pointer, pointerLabelRoom, size))
                    .position(labelRect(at: pointer, room: pointerLabelRoom, in: size).center)
            } else if twoPoint.end != nil {
                // Beside the end it was finished at, as it was while placing.
                let anchor = canvasPoint(ofCenter: end, buffer)
                let room = CGSize(width: 130, height: 20)
                pill(measured.label).frame(width: room.width, alignment: labelAlignment(anchor, room, size))
                    .position(labelRect(at: anchor, room: room, in: size).center)
            }
        } else if let start = twoPoint.start {
            // The pointer left the canvas while placing: the start alone.
            line(PixelRuler(from: start, to: start, width: buffer.width, height: buffer.height,
                            imageFrame: imageFrame, pixelsPerPoint: probe.pixelsPerPoint))
        }
        // At a zoom that shows pixels as large as the loupe does, it adds nothing.
        if !resting, let target, let pointer, imageFrame.width / CGFloat(buffer.width) < SmartAreaLoupe.cell {
            let label = labelRect(at: pointer, room: pointerLabelRoom, in: size)
            loupe(around: target, buffer: buffer, in: loupeRect(at: pointer, clearOf: label, in: size))
        }
    }

    /// The centre of a pixel in canvas points.
    private func canvasPoint(ofCenter pixel: PixelPoint, _ buffer: PixelBuffer) -> CGPoint {
        CGPoint(x: imageFrame.minX + (CGFloat(pixel.x) + 0.5) / CGFloat(buffer.width) * imageFrame.width,
                y: imageFrame.minY + (CGFloat(pixel.y) + 0.5) / CGFloat(buffer.height) * imageFrame.height)
    }

    /// Below and right of `anchor`, where no ruler line runs; on the other
    /// side near the canvas's right or bottom edge.
    private func labelRect(at anchor: CGPoint, room: CGSize, in size: CGSize) -> CGRect {
        let gap: CGFloat = 10
        let right = anchor.x + gap + room.width <= size.width
        let below = anchor.y + gap + room.height <= size.height
        return CGRect(x: right ? anchor.x + gap : anchor.x - gap - room.width,
                      y: below ? anchor.y + gap : anchor.y - gap - room.height,
                      width: room.width, height: room.height)
    }

    /// The pill hugs the side of its room nearest the anchor.
    private func labelAlignment(_ anchor: CGPoint, _ room: CGSize, _ size: CGSize) -> Alignment {
        labelRect(at: anchor, room: room, in: size).minX > anchor.x ? .leading : .trailing
    }

    /// Above and right of the pointer, and above the label too when that had
    /// to go above; below the label where the tool dock is in the way.
    private func loupeRect(at pointer: CGPoint, clearOf label: CGRect, in size: CGSize) -> CGRect {
        let side = CGFloat(SmartAreaLoupe.pixels) * SmartAreaLoupe.cell, gap: CGFloat = 10
        let x = pointer.x + gap + side <= size.width ? pointer.x + gap : pointer.x - gap - side
        let above = min(pointer.y, label.minY) - gap - side
        let y = above >= AnnotationToolDock.canvasReserve ? above : max(pointer.y, label.maxY) + gap
        return CGRect(x: x, y: y, width: side, height: side)
    }

    /// The image's pixels around `pixel`, each a square as in the area
    /// picker's Option loupe, with the one a click takes outlined and a
    /// crosshair to it. Drawn from the full-resolution buffer in its own
    /// colour profile.
    private func loupe(around pixel: PixelPoint, buffer: PixelBuffer, in frame: CGRect) -> some View {
        let count = SmartAreaLoupe.pixels, cell = SmartAreaLoupe.cell, half = count / 2
        let wanted = CGRect(x: pixel.x - half, y: pixel.y - half, width: count, height: count)
        let source = wanted.intersection(CGRect(x: 0, y: 0, width: buffer.width, height: buffer.height))
        return ZStack(alignment: .topLeading) {
            Color.black
            if !source.isNull, let pixels = buffer.image.cropping(to: source) {
                Image(decorative: pixels, scale: 1)
                    .resizable()
                    .interpolation(.none)
                    .frame(width: source.width * cell, height: source.height * cell)
                    .offset(x: (source.minX - wanted.minX) * cell, y: (source.minY - wanted.minY) * cell)
            }
            Canvas { context, size in
                var grid = Path()
                for step in 1..<count {
                    let offset = CGFloat(step) * cell
                    grid.move(to: CGPoint(x: offset, y: 0)); grid.addLine(to: CGPoint(x: offset, y: size.height))
                    grid.move(to: CGPoint(x: 0, y: offset)); grid.addLine(to: CGPoint(x: size.width, y: offset))
                }
                context.stroke(grid, with: .color(.black.opacity(0.18)), lineWidth: 0.5)
                let box = CGRect(x: CGFloat(half) * cell, y: CGFloat(half) * cell, width: cell, height: cell)
                var cross = Path(box)
                cross.move(to: CGPoint(x: box.midX, y: 0)); cross.addLine(to: CGPoint(x: box.midX, y: box.minY))
                cross.move(to: CGPoint(x: box.midX, y: box.maxY)); cross.addLine(to: CGPoint(x: box.midX, y: size.height))
                cross.move(to: CGPoint(x: 0, y: box.midY)); cross.addLine(to: CGPoint(x: box.minX, y: box.midY))
                cross.move(to: CGPoint(x: box.maxX, y: box.midY)); cross.addLine(to: CGPoint(x: size.width, y: box.midY))
                // White over black, so the crosshair shows on any pixels.
                context.stroke(cross, with: .color(.black.opacity(0.55)), lineWidth: 2)
                context.stroke(cross, with: .color(.white), lineWidth: 1)
            }
        }
        .frame(width: frame.width, height: frame.height)
        .clipShape(RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).stroke(.white.opacity(0.9), lineWidth: 1.5))
        .position(x: frame.midX, y: frame.midY)
    }

    /// One bubble for both rulers, in the quadrant below and right of the crossing, where
    /// neither line runs; it flips to the other side near the canvas's right or bottom edge.
    private func crosshairLabel(_ first: PixelRuler, _ second: PixelRuler, pointer: CGPoint, size: CGSize) -> some View {
        let horizontal = first.axis == .horizontal ? first : second
        let vertical = first.axis == .horizontal ? second : first
        let text = PixelMeasurement.label(width: horizontal.pixels, height: vertical.pixels,
                                          pixelsPerPoint: probe.pixelsPerPoint, sensitivity: sensitivity)
        let room = CGSize(width: sensitivity == .sensitive ? 290 : 220, height: 20)
        return pill(text)
            .frame(width: room.width, height: room.height, alignment: labelAlignment(pointer, room, size))
            .position(labelRect(at: pointer, room: room, in: size).center)
    }

    private func pill(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 11, weight: .semibold).monospacedDigit())
            .foregroundStyle(.white)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(Self.tint, in: RoundedRectangle(cornerRadius: 4))
            .fixedSize()
    }

    private func line(_ ruler: PixelRuler) -> some View {
        Canvas { context, _ in
            var path = Path()
            path.move(to: ruler.start)
            path.addLine(to: ruler.end)
            let half: CGFloat = 5
            for point in [ruler.start, ruler.end] {
                // A bar across each end.
                if ruler.axis == .vertical {
                    path.move(to: CGPoint(x: point.x - half, y: point.y))
                    path.addLine(to: CGPoint(x: point.x + half, y: point.y))
                } else {
                    path.move(to: CGPoint(x: point.x, y: point.y - half))
                    path.addLine(to: CGPoint(x: point.x, y: point.y + half))
                }
            }
            // A white halo under the line, so it reads on any colour.
            context.stroke(path, with: .color(.white.opacity(0.9)), style: StrokeStyle(lineWidth: 3.5, lineCap: .round))
            context.stroke(path, with: .color(Self.tint), style: StrokeStyle(lineWidth: 1.5, lineCap: .round))
        }
    }

    /// Beside the middle of a vertical line, left unless that runs off the
    /// canvas; above a horizontal one, below near the top.
    private func label(_ ruler: PixelRuler) -> some View {
        let mid = CGPoint(x: (ruler.start.x + ruler.end.x) / 2, y: (ruler.start.y + ruler.end.y) / 2)
        let room: CGFloat = ruler.sensitivity == .sensitive ? 200 : 130, gap: CGFloat = 8
        let pill = self.pill(ruler.label)
        return Group {
            if ruler.axis == .vertical {
                if mid.x - gap - room >= 0 {
                    pill.frame(width: room, alignment: .trailing).position(x: mid.x - gap - room / 2, y: mid.y)
                } else {
                    pill.frame(width: room, alignment: .leading).position(x: mid.x + gap + room / 2, y: mid.y)
                }
            } else {
                pill.position(x: mid.x, y: mid.y < 24 ? mid.y + 16 : mid.y - 16)
            }
        }
    }
}

private extension CGRect {
    var center: CGPoint { CGPoint(x: midX, y: midY) }
}

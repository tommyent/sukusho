import AppKit
import SwiftUI

/// The arrow-key ruler over the canvas (sd-p31, sd-855v), Shottr's way: while
/// 1/2 or ↑/↓/←/→ is held, or the dock's Measure tool is armed, a line (or
/// crosshair) runs through the pointer from edge to edge with end bars and one
/// horizontal label. Option switches to sensitive faint-edge mode; Shift
/// includes the border pixels. With the dock's ruler, the canvas's clicks
/// place a two-point measurement, drawn here with a loupe that shows the
/// pixel a click takes.
///
/// It lies over the whole viewport, above the scene. The lines are drawn in
/// the image's space under the camera's projection, so they tilt and clip with
/// the image; the labels and the loupe sit flat beside projected points, so
/// neither the camera's clip nor Bleed's blur and settled frame can hide them
/// (Sol's review). The overlay itself takes no clicks.
struct PixelMeasureOverlay: View {
    let probe: PixelProbe
    let axis: PixelMeasureAxis
    /// The rect the image occupies, in canvas points.
    let imageFrame: CGRect
    /// The pointer in canvas points, after the camera's unproject.
    let pointer: CGPoint?
    /// The camera's projection of canvas points into the viewport.
    let projection: AnnotationCameraProjection
    /// The frame the image is clipped to under the camera or Bleed; nil when it isn't.
    let clip: CGRect?
    /// The dock's crosshair draws both rulers with one shared label.
    var crossAxis: PixelMeasureAxis?
    /// The dock's ruler: clicks measure between two points, with the loupe.
    var placesPoints = false

    @Environment(\.displayScale) private var displayScale

    static let tint = Color(red: 0.93, green: 0.29, blue: 0.07)
    private static let pillFont = NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .semibold)

    private var sensitivity: PixelMeasureSensitivity { probe.measureSensitivity }

    private struct PlacedLabel {
        let text: String
        let rect: CGRect
    }

    /// Everything drawn, worked out once per update.
    private struct Scene {
        var rulers: [PixelRuler] = []
        var labels: [PlacedLabel] = []
        var loupe: (pixel: PixelPoint, rect: CGRect)?
    }

    var body: some View {
        GeometryReader { proxy in
            let scene = scene(in: CGRect(origin: .zero, size: proxy.size))
            ZStack(alignment: .topLeading) {
                lines(scene.rulers)
                    .frame(width: proxy.size.width, height: proxy.size.height)
                    .projectionEffect(projection.swiftUITransform)
                    .mask {
                        if let clip {
                            Rectangle().frame(width: clip.width, height: clip.height).position(x: clip.midX, y: clip.midY)
                        } else {
                            Rectangle()
                        }
                    }
                ForEach(scene.labels.indices, id: \.self) { index in
                    pill(scene.labels[index].text)
                        .position(x: scene.labels[index].rect.midX, y: scene.labels[index].rect.midY)
                }
                if let loupe = scene.loupe, let buffer = probe.readableBuffer {
                    self.loupe(around: loupe.pixel, buffer: buffer, in: loupe.rect)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    private func ruler(_ axis: PixelMeasureAxis) -> PixelRuler? {
        guard let pointer, let buffer = probe.readableBuffer else { return nil }
        return PixelRuler(buffer: buffer, imageFrame: imageFrame, pointer: pointer, axis: axis,
                          includingBorder: probe.includesMeasureBorder, sensitivity: sensitivity,
                          pixelsPerPoint: probe.pixelsPerPoint)
    }

    private func scene(in viewport: CGRect) -> Scene {
        var scene = Scene()
        guard let buffer = probe.readableBuffer else { return scene }
        let screenPointer = pointer.map(projection.project)
        guard placesPoints else {
            addHoverRuler(at: screenPointer, in: viewport, avoiding: [], to: &scene)
            return scene
        }

        // The dock's ruler (sd-855v): the hover crosshair until a click starts a
        // two-point line, which then follows the pointer, locked across or down,
        // until a second click ends it. Right after that the result shows alone,
        // until the pointer moves.
        let twoPoint = probe.twoPoint
        let resting = probe.measureRestPoint != nil
        // The pixel a click takes: on the image to start; to end, the one the line locks to.
        let target = pointer.flatMap { point -> PixelPoint? in
            guard twoPoint.isPlacing, let start = twoPoint.start else { return buffer.pixel(at: point, imageFrame: imageFrame) }
            return PixelTwoPoint.end(from: start, toward: point, imageFrame: imageFrame,
                                     width: buffer.width, height: buffer.height)
        }
        var measured: PixelRuler?
        var measuredLabel: PlacedLabel?
        if let start = twoPoint.start, let end = twoPoint.end ?? target {
            let ruler = PixelRuler(from: start, to: end, width: buffer.width, height: buffer.height,
                                   imageFrame: imageFrame, pixelsPerPoint: probe.pixelsPerPoint)
            measured = ruler
            // Beside the pointer while placing, where the crosshair's label was;
            // then beside the end it was finished at.
            let anchor = twoPoint.isPlacing ? screenPointer : projection.project(canvasPoint(ofCenter: end, buffer))
            measuredLabel = anchor.map {
                PlacedLabel(text: ruler.label,
                      rect: PixelMeasureLayout.label(beside: $0, size: pillSize(ruler.label), in: viewport))
            }
        } else if let start = twoPoint.start {
            // The pointer left the canvas while placing: the start alone.
            measured = PixelRuler(from: start, to: start, width: buffer.width, height: buffer.height,
                                  imageFrame: imageFrame, pixelsPerPoint: probe.pixelsPerPoint)
        }

        if !twoPoint.isPlacing, !resting {
            // The finished reading stays readable: the pointer's label keeps clear of it.
            addHoverRuler(at: screenPointer, in: viewport, avoiding: measuredLabel.map { [$0.rect] } ?? [], to: &scene)
        }
        if let measured { scene.rulers.append(measured) }
        if let measuredLabel { scene.labels.append(measuredLabel) }

        if !resting, let target, let pointer, let screenPointer,
           PixelMeasureLayout.showsLoupe(pointsPerPixel: screenPointsPerPixel(at: pointer, buffer), displayScale: displayScale) {
            let below = AnnotationToolDock.canvasReserve
            let bounds = CGRect(x: viewport.minX, y: viewport.minY + below,
                                width: viewport.width, height: max(0, viewport.height - below))
            if let rect = PixelMeasureLayout.loupe(beside: screenPointer, in: bounds, avoiding: scene.labels.map(\.rect)) {
                scene.loupe = (target, rect)
            }
        }
        return scene
    }

    /// The edge ruler through the pointer: one axis with its label at the
    /// line's middle, or the dock's crosshair with one label beside the pointer.
    private func addHoverRuler(at screenPointer: CGPoint?, in viewport: CGRect, avoiding: [CGRect], to scene: inout Scene) {
        guard let first = ruler(axis) else { return }
        scene.rulers.append(first)
        if let crossAxis, let other = ruler(crossAxis), let screenPointer {
            scene.rulers.append(other)
            let horizontal = first.axis == .horizontal ? first : other
            let vertical = first.axis == .horizontal ? other : first
            let text = PixelMeasurement.label(width: horizontal.pixels, height: vertical.pixels,
                                              pixelsPerPoint: probe.pixelsPerPoint, sensitivity: sensitivity)
            scene.labels.append(PlacedLabel(text: text, rect: PixelMeasureLayout.label(
                beside: screenPointer, size: pillSize(text), in: viewport, avoiding: avoiding)))
        } else {
            scene.labels.append(PlacedLabel(text: first.label, rect: axisLabelRect(first, in: viewport)))
        }
    }

    /// Beside the middle of a vertical line, left unless that runs off the
    /// viewport; above a horizontal one, below near the top.
    private func axisLabelRect(_ ruler: PixelRuler, in viewport: CGRect) -> CGRect {
        let mid = projection.project(CGPoint(x: (ruler.start.x + ruler.end.x) / 2, y: (ruler.start.y + ruler.end.y) / 2))
        let size = pillSize(ruler.label), gap: CGFloat = 8
        if ruler.axis == .vertical {
            let left = mid.x - gap - size.width
            return CGRect(x: left >= viewport.minX ? left : mid.x + gap, y: mid.y - size.height / 2,
                          width: size.width, height: size.height)
        }
        let centerY = mid.y < viewport.minY + 24 ? mid.y + 16 : mid.y - 16
        return CGRect(x: mid.x - size.width / 2, y: centerY - size.height / 2, width: size.width, height: size.height)
    }

    /// How many viewport points an image pixel spans at the pointer, under the camera too.
    private func screenPointsPerPixel(at point: CGPoint, _ buffer: PixelBuffer) -> CGFloat {
        let step = imageFrame.width / CGFloat(max(1, buffer.width))
        let origin = projection.project(point)
        let across = projection.project(CGPoint(x: point.x + step, y: point.y))
        let down = projection.project(CGPoint(x: point.x, y: point.y + step))
        return max(hypot(across.x - origin.x, across.y - origin.y), hypot(down.x - origin.x, down.y - origin.y))
    }

    /// The centre of a pixel in canvas points.
    private func canvasPoint(ofCenter pixel: PixelPoint, _ buffer: PixelBuffer) -> CGPoint {
        CGPoint(x: imageFrame.minX + (CGFloat(pixel.x) + 0.5) / CGFloat(buffer.width) * imageFrame.width,
                y: imageFrame.minY + (CGFloat(pixel.y) + 0.5) / CGFloat(buffer.height) * imageFrame.height)
    }

    /// A pill's size, so the layout knows the room it takes.
    private func pillSize(_ text: String) -> CGSize {
        let size = (text as NSString).size(withAttributes: [.font: Self.pillFont])
        return CGSize(width: ceil(size.width) + 14, height: ceil(size.height) + 4)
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

    /// Every ruler line in one canvas, in canvas points.
    private func lines(_ rulers: [PixelRuler]) -> some View {
        Canvas { context, _ in
            var path = Path()
            for ruler in rulers {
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
            }
            // A white halo under the lines, so they read on any colour.
            context.stroke(path, with: .color(.white.opacity(0.9)), style: StrokeStyle(lineWidth: 3.5, lineCap: .round))
            context.stroke(path, with: .color(Self.tint), style: StrokeStyle(lineWidth: 1.5, lineCap: .round))
        }
    }
}

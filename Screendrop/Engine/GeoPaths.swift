import CoreGraphics
import Foundation

/// The path for each geo shape, ported from the drawing-app's `Paths/GeoPaths.swift`.
///
/// Screendrop draws rectangles, ellipses, triangles and stars; what matters is that the path is built once here and used for stroking, filling and flattening
/// to hit-test vertices, so those three can never disagree about where an edge is.
enum GeoPaths {
    /// The corners of a triangle or a five-point star in a unit box, clockwise from the top. The
    /// pause snap matches strokes against the same ones.
    nonisolated static func corners(of kind: GeoKind) -> [CGPoint] {
        switch kind {
        case .triangle:
            return [CGPoint(x: 0.5, y: 0), CGPoint(x: 1, y: 1), CGPoint(x: 0, y: 1)]
        case .star:
            // A pentagram's proportions; the box holds the outer tips, not the circle around them.
            let halfWidth = sin(2 * Double.pi / 5), below = cos(Double.pi / 5)
            return (0..<10).map { i in
                let angle = (Double(i) / 5 - 0.5) * .pi, radius = i.isMultiple(of: 2) ? 1.0 : 0.382
                return CGPoint(x: (radius * cos(angle) + halfWidth) / (2 * halfWidth),
                               y: (radius * sin(angle) + 1) / (1 + below))
            }
        case .rectangle, .ellipse:
            return [CGPoint(x: 0, y: 0), CGPoint(x: 1, y: 0), CGPoint(x: 1, y: 1), CGPoint(x: 0, y: 1)]
        }
    }

    static func path(for props: GeoProps) -> PathBuilder {
        let w = Swift.max(1, props.w)
        let h = Swift.max(1, props.h)

        switch props.geo {
        case .rectangle:
            let radius = Swift.min(props.cornerRadius, Swift.min(w, h) / 2)
            guard radius > 0.5 else {
                return PathBuilder()
                    .move(to: Vec(0, 0))
                    .line(to: Vec(w, 0))
                    .line(to: Vec(w, h))
                    .line(to: Vec(0, h))
                    .close()
            }
            let path = PathBuilder().move(to: Vec(radius, 0))
            path.line(to: Vec(w - radius, 0))
            path.circularArc(radius: radius, largeArc: false, sweep: true, to: Vec(w, radius))
            path.line(to: Vec(w, h - radius))
            path.circularArc(radius: radius, largeArc: false, sweep: true, to: Vec(w - radius, h))
            path.line(to: Vec(radius, h))
            path.circularArc(radius: radius, largeArc: false, sweep: true, to: Vec(0, h - radius))
            path.line(to: Vec(0, radius))
            path.circularArc(radius: radius, largeArc: false, sweep: true, to: Vec(radius, 0))
            return path.close()

        case .ellipse:
            // Two half-turns, which PathBuilder turns into cubics so the flattened vertices and the
            // drawn curve describe the same ellipse.
            let cx = w / 2, cy = h / 2
            let path = PathBuilder().move(to: Vec(0, cy))
            path.arc(rx: cx, ry: cy, largeArc: false, sweep: true, xAxisRotation: 0, to: Vec(w, cy))
            path.arc(rx: cx, ry: cy, largeArc: false, sweep: true, xAxisRotation: 0, to: Vec(0, cy))
            return path.close()

        case .triangle, .star:
            let points = corners(of: props.geo).map { Vec($0.x * w, $0.y * h) }
            let path = PathBuilder().move(to: points[0])
            for point in points.dropFirst() { path.line(to: point) }
            return path.close()
        }
    }

    /// A plain box path, for the shapes whose outline is always a rectangle (redactions, the
    /// spotlight highlight, a text box's frame).
    static func box(width: Double, height: Double) -> PathBuilder {
        PathBuilder()
            .move(to: Vec(0, 0))
            .line(to: Vec(width, 0))
            .line(to: Vec(width, height))
            .line(to: Vec(0, height))
            .close()
    }
}

/// Hand-drawn shapes drawn the way a marker draws them (sd-drv): one thick stroke that bows a
/// little, rounded where it turns, and overlapping where a loop closes. Every wobble is seeded
/// by the shape's ID, so a shape looks the same on every redraw and in the export, and nothing
/// is seeded by size, so dragging scales the wobble smoothly instead of reshuffling it.
enum MarkerPaths {
    /// A straight run bowed to one side by a few per cent of its length, capped by the stroke so
    /// a long thin line doesn't sag. `startBack` and `endBack` point from each end back along the
    /// curve, for arrowheads that follow it.
    static func bowedLine(from start: Vec, to end: Vec, strokeWidth: Double, seed: String)
        -> (path: CGPath, startBack: Vec, endBack: Vec) {
        let random = makeRng(seed + "bow")
        let r = random()
        let bow = (r < 0 ? -1.0 : 1.0) * (0.6 + 0.4 * abs(r))
            * Swift.min(Vec.dist(start, end) * 0.025, strokeWidth * 3)
        let control = bowControl(from: start, to: end, bow: bow)
        let path = CGMutablePath()
        path.move(to: start.cgPoint)
        addQuadratic(to: path, from: start, control: control, to: end)
        return (path, Vec.sub(control, start).uni, Vec.sub(control, end).uni)
    }

    /// An open arrowhead of two strokes meeting at the tip, `length` long along `back`.
    static func openHead(tip: Vec, back: Vec, length: Double) -> CGPath {
        let base = Vec.add(tip, Vec.mul(back, length))
        let path = CGMutablePath()
        path.move(to: Vec.rotWith(base, tip, PI / 6).cgPoint)
        path.addLine(to: tip.cgPoint)
        path.addLine(to: Vec.rotWith(base, tip, -PI / 6).cgPoint)
        return path
    }

    /// A rectangle in one stroke: corners placed a touch off, sides bowing, corners rounded (at
    /// least by the shape's own radius), and the end running a little past the start.
    static func rectangle(_ props: GeoProps, seed: String) -> CGPath {
        let short = Swift.max(1, Swift.min(props.w, props.h))
        let round = Swift.max(Swift.min(props.cornerRadius, short / 2), Swift.min(props.strokeWidth * 0.8, short / 6))
        return loop(props, round: round, seed: seed + "rect")
    }

    /// A triangle or a star in the same stroke, its points kept sharper.
    static func polygon(_ props: GeoProps, seed: String) -> CGPath {
        let short = Swift.max(1, Swift.min(props.w, props.h))
        return loop(props, round: Swift.min(props.strokeWidth * 0.5, short / 14), seed: seed + props.geo.rawValue)
    }

    private static func loop(_ props: GeoProps, round: Double, seed: String) -> CGPath {
        let w = Swift.max(1, props.w), h = Swift.max(1, props.h), sw = props.strokeWidth
        let short = Swift.min(w, h)
        let random = makeRng(seed)
        let jitter = Swift.min(sw * 0.6, short * 0.03)
        let corners = GeoPaths.corners(of: props.geo)
            .map { Vec($0.x * w + random() * jitter, $0.y * h + random() * jitter) }
        let n = corners.count

        func direction(_ i: Int) -> Vec { Vec.sub(corners[(i + 1) % n], corners[i]).uni }
        let first = Vec.add(corners[0], Vec.mul(direction(0), round))
        let path = CGMutablePath()
        path.move(to: first.cgPoint)
        for i in 0..<n {
            let a = corners[i], b = corners[(i + 1) % n], dir = direction(i)
            let sideStart = Vec.add(a, Vec.mul(dir, round)), sideEnd = Vec.sub(b, Vec.mul(dir, round))
            let bow = random() * Swift.min(Vec.dist(a, b) * 0.03, sw * 1.5)
            addQuadratic(to: path, from: sideStart, control: bowControl(from: sideStart, to: sideEnd, bow: bow), to: sideEnd)
            // Round through the true corner into the next side.
            path.addQuadCurve(to: Vec.add(b, Vec.mul(direction((i + 1) % n), round)).cgPoint, control: b.cgPoint)
        }
        // A marker closing a shape runs on past where it started, drifting a little outside the
        // line (`per` of the first side points out of it), never into it.
        let overlap = Swift.min(sw * 3, (props.geo == .rectangle ? w : Vec.dist(corners[0], corners[1])) * 0.12)
        let drift = (0.5 + 0.5 * abs(random())) * Swift.min(sw * 0.7, short * 0.03)
        path.addLine(to: Vec.add(Vec.add(first, Vec.mul(direction(0), overlap)), Vec.mul(direction(0).per, drift)).cgPoint)
        return path
    }

    /// An ellipse in one stroke: its radius wavers slowly, and the loop runs past its start on a
    /// slightly wider or narrower line, so the ends overlap without meeting.
    static func ellipse(_ props: GeoProps, seed: String) -> CGPath {
        let w = Swift.max(1, props.w), h = Swift.max(1, props.h), sw = props.strokeWidth
        let rx = w / 2, ry = h / 2, minRadius = Swift.min(rx, ry)
        let random = makeRng(seed + "ellipse")
        let amplitude = Swift.min(sw * 0.9, minRadius * 0.06)
        let phase1 = random() * PI, phase2 = random() * PI
        let start = -PI / 4 + random() * 0.3
        let sweep = PI2 + 0.35
        let spiral = (random() < 0 ? -1.0 : 1.0) * Swift.min(sw * 1.2, minRadius * 0.08)
        let path = CGMutablePath()
        let samples = 96
        for step in 0...samples {
            let t = Double(step) / Double(samples)
            let angle = start + sweep * t
            let wave = 0.6 * sin(2 * angle + phase1) + 0.4 * sin(3 * angle + phase2)
            let k = amplitude * wave + spiral * (t - 0.5)
            let point = CGPoint(x: rx + (rx + k) * cos(angle), y: ry + (ry + k) * sin(angle))
            if step == 0 { path.move(to: point) } else { path.addLine(to: point) }
        }
        return path
    }

    /// The control point of a quadratic that bows `bow` off the line from `start` to `end` at its
    /// middle: a quadratic peaks at half its control's offset.
    private static func bowControl(from start: Vec, to end: Vec, bow: Double) -> Vec {
        let normal = Vec.sub(end, start).uni.per
        return Vec.add(Vec.med(start, end), Vec.mul(normal, bow * 2))
    }

    private static func addQuadratic(to path: CGMutablePath, from start: Vec, control: Vec, to end: Vec) {
        path.addCurve(to: end.cgPoint,
                      control1: Vec.lrp(start, control, 2 / 3).cgPoint,
                      control2: Vec.lrp(end, control, 2 / 3).cgPoint)
    }
}

/// Geometry for a straight felt-tip highlighter band: a constant-width middle segment between
/// `start` and `end`, with deterministic slightly slanted, ragged and soft-fading chisel ends
/// seeded by the shape's ID so screen and export match and redraws never jitter.
struct HighlighterBand {
    let bodyPath: CGPath
    let fringePath: CGPath
    let startFadeFrom: CGPoint
    let startFadeTo: CGPoint
    let endFadeFrom: CGPoint
    let endFadeTo: CGPoint
    let bounds: CGRect

    static func make(from start: Vec, to end: Vec, strokeWidth: Double, seed: String) -> HighlighterBand {
        let dx = end.x - start.x
        let dy = end.y - start.y
        let length = Swift.max(1, hypot(dx, dy))
        let angle = atan2(dy, dx)
        let sw = Swift.max(1, strokeWidth)
        let half = sw / 2
        let slant = sw * 0.20
        let steps = 24

        func raggedProfile(tag: String) -> (core: [Double], fringe: [Double]) {
            let rng = makeRng(seed + tag)
            let rawA = (0...steps).map { _ in clamp((rng() + 1) * 0.5, 0, 1) }
            let rawB = (0...steps).map { _ in clamp((rng() + 1) * 0.5, 0, 1) }
            var core: [Double] = []
            var fringe: [Double] = []
            core.reserveCapacity(steps + 1)
            fringe.reserveCapacity(steps + 1)
            for i in 0...steps {
                let t = Double(i) / Double(steps)
                let edge = sin(t * Double.pi)
                let corner = pow(edge, 0.45)
                let prev = rawA[Swift.max(0, i - 1)]
                let cur = rawA[i]
                let next = rawA[Swift.min(steps, i + 1)]
                let smooth = prev * 0.25 + cur * 0.5 + next * 0.25
                let tooth = smooth * 0.45 + cur * 0.55
                core.append((0.03 + 0.16 * tooth) * corner)
                let tuft = rawB[i] > 0.35 ? rawB[i] : rawB[i] * 0.3
                fringe.append((0.05 + 0.16 * tooth + 0.11 * tuft) * corner)
            }
            return (core, fringe)
        }

        let endProfile = raggedProfile(tag: ":hl-end")
        let startProfile = raggedProfile(tag: ":hl-start")

        func outline(startOffsets: [Double], endOffsets: [Double]) -> CGMutablePath {
            let path = CGMutablePath()
            // Top side of the middle band (x: 0 -> length + slant, y = -half)
            path.move(to: CGPoint(x: 0, y: -half))
            path.addLine(to: CGPoint(x: length + slant, y: -half))

            // End ragged chisel edge (top -> bottom, strictly at x >= length)
            for i in 1...steps {
                let t = Double(i) / Double(steps)
                let y = -half + t * sw
                let baseX = length + (1 - t) * slant
                path.addLine(to: CGPoint(x: baseX + endOffsets[i] * sw, y: y))
            }

            // Bottom side of the middle band (x: length -> -slant, y = +half)
            path.addLine(to: CGPoint(x: -slant, y: half))

            // Start ragged chisel edge (bottom -> top, strictly at x <= 0)
            for i in stride(from: steps - 1, through: 0, by: -1) {
                let t = Double(i) / Double(steps)
                let y = -half + t * sw
                let baseX = -t * slant
                path.addLine(to: CGPoint(x: baseX - startOffsets[i] * sw, y: y))
            }
            path.closeSubpath()
            return path
        }

        let localBody = outline(startOffsets: startProfile.core, endOffsets: endProfile.core)
        let localFringe = outline(startOffsets: startProfile.fringe, endOffsets: endProfile.fringe)

        // Outward normal to the chisel slant, so each soft fade stays strictly outside [0, length]
        // and leaves the middle of the band untouched.
        let nLen = hypot(sw, slant)
        let nx = sw / nLen
        let ny = slant / nLen
        let fadeLength = sw * 0.30

        let endFrom = CGPoint(x: length + slant * 0.5, y: 0)
        let endTo = CGPoint(x: endFrom.x + nx * fadeLength, y: endFrom.y + ny * fadeLength)
        let startFrom = CGPoint(x: -slant * 0.5, y: 0)
        let startTo = CGPoint(x: startFrom.x - nx * fadeLength, y: startFrom.y - ny * fadeLength)

        var transform = CGAffineTransform(translationX: start.x, y: start.y).rotated(by: angle)
        let bodyPath = localBody.copy(using: &transform) ?? localBody
        let fringePath = localFringe.copy(using: &transform) ?? localFringe
        let bounds = bodyPath.boundingBoxOfPath.union(fringePath.boundingBoxOfPath).insetBy(dx: -4, dy: -4)

        return HighlighterBand(
            bodyPath: bodyPath,
            fringePath: fringePath,
            startFadeFrom: startFrom.applying(transform),
            startFadeTo: startTo.applying(transform),
            endFadeFrom: endFrom.applying(transform),
            endFadeTo: endTo.applying(transform),
            bounds: bounds
        )
    }
}

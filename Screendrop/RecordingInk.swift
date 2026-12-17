//
//  RecordingInk.swift
//  Screendrop
//
//  Pen strokes drawn on screen during a take. The live pen panel is left out
//  of the capture, so the strokes live only here, in input.json, and Studio
//  and export draw them through the same zoom and crop as the cursor.
//

import CoreGraphics
import Foundation
import CoreText

/// One stroke on the screen movie's source clock, with top-left normalized
/// points like the pointer sidecar.
nonisolated struct RecordingMarkerTarget: Codable, Equatable, Sendable {
    var role: String?
    var label: String?
    var window: String?
}

nonisolated struct RecordingInkStroke: Codable, Equatable, Identifiable, Sendable {
    var id = UUID()
    var color = RecordingInkColor.marker
    /// Line width as a fraction of the source's shorter side.
    var width: Double
    var points: [RecordingInkPoint]
    /// When the stroke starts to disappear; nil keeps it to the end.
    var hideTime: TimeInterval?
    /// False once undone: the stroke goes at once instead of fading.
    var fadesOut = true

    var fittedOval: Bool?
    var visibilityChanges: [TimeInterval]?
    /// Undoing placement is terminal. All earlier hide/show pairs are Clear marks and its undo.
    /// Older sidecars recorded only the toggle times.
    var endedByUndo: Bool?
    var markerNumber: Int?
    var target: RecordingMarkerTarget?

    var startTime: TimeInterval { points.first?.t ?? 0 }
}

nonisolated struct RecordingInkPoint: Codable, Equatable, Sendable {
    var t: TimeInterval
    var x: Double
    var y: Double
}

nonisolated struct RecordingInkColor: Codable, Equatable, Sendable {
    var red: Double
    var green: Double
    var blue: Double

    /// The one marker colour: system red.
    static let marker = RecordingInkColor(red: 1, green: 0.231, blue: 0.188)

    func cgColor(opacity: Double) -> CGColor {
        CGColor(srgbRed: red, green: green, blue: blue, alpha: opacity)
    }
}

/// A live stroke before Stop: host uptime and Quartz global points, mapped
/// onto the movie with the cursor's own time and geometry mapping.
nonisolated struct RecordingInkCapture: Sendable {
    struct Sample: Sendable {
        var uptime: TimeInterval
        var point: CGPoint
    }

    var id = UUID()
    var samples: [Sample]
    var widthInPoints: Double
    var fittedOval: Bool?
    var visibilityChanges: [TimeInterval]?
    var endedByUndo = false
    var markerNumber: Int?
    var target: RecordingMarkerTarget?
    var hideUptime: TimeInterval?
    var fadesOut = true
}

nonisolated extension RecordingInkStroke {
    /// Samples the movie can't place (before its first frame) are dropped,
    /// and so is a stroke drawn wholly outside the recorded window, which
    /// would replay as nothing. A hide after Stop keeps the stroke.
    /// `widthScale` turns screen points at an uptime into a fraction of the
    /// movie's shorter side; it is taken at the stroke's first sample.
    static func mapped(
        _ captures: [RecordingInkCapture],
        widthScale: (TimeInterval) -> Double?,
        time: (TimeInterval) -> TimeInterval?,
        point: (CGPoint, TimeInterval) -> (x: Double, y: Double)?
    ) -> [RecordingInkStroke] {
        captures.compactMap { capture in
            guard let firstUptime = capture.samples.first?.uptime,
                  let scale = widthScale(firstUptime), scale > 0 else { return nil }
            let points = capture.samples.compactMap { sample -> RecordingInkPoint? in
                guard let t = time(sample.uptime), let p = point(sample.point, sample.uptime) else { return nil }
                return RecordingInkPoint(t: t, x: p.x, y: p.y)
            }
            guard points.contains(where: { (0...1).contains($0.x) && (0...1).contains($0.y) }) else { return nil }
            let changes = capture.visibilityChanges?.compactMap(time)
            let endedByUndo = capture.endedByUndo && capture.visibilityChanges?.last.flatMap(time) != nil
            return RecordingInkStroke(
                id: capture.id,
                width: capture.widthInPoints * scale,
                points: points,
                hideTime: capture.hideUptime.flatMap(time),
                fadesOut: capture.fadesOut,
                fittedOval: capture.fittedOval,
                visibilityChanges: changes,
                endedByUndo: changes?.isEmpty == false ? endedByUndo : nil,
                markerNumber: capture.markerNumber, target: capture.target
            )
        }
    }

    /// Drops what can't be drawn and orders points and strokes by time.
    static func sanitized(_ strokes: [RecordingInkStroke]) -> [RecordingInkStroke] {
        strokes.compactMap { stroke in
            var stroke = stroke
            stroke.points = stroke.points
                .filter { $0.t.isFinite && $0.x.isFinite && $0.y.isFinite }
                .sorted { $0.t < $1.t }
            guard !stroke.points.isEmpty, stroke.width.isFinite, stroke.width > 0,
                  stroke.hideTime?.isFinite ?? true else { return nil }
            stroke.points = stroke.points.map { var point = $0; point.t = max(0, point.t); return point }
            return stroke
        }
        .sorted { $0.startTime < $1.startTime }
    }
}

nonisolated struct RecordingInkHistory {
    enum Edit { case added(Int), cleared([Int]) }
    private var edits: [Edit] = []
    private var nextNumber = 1

    mutating func added(at index: Int, marker: Bool) -> Int? {
        edits.append(.added(index))
        guard marker else { return nil }
        defer { nextNumber += 1 }
        return nextNumber
    }

    static func persists(marker: Bool, bugReport: Bool) -> Bool { marker || bugReport }

    mutating func clear(_ strokes: inout [RecordingInkCapture], at time: TimeInterval) {
        let visible = strokes.indices.filter { strokes[$0].visible(at: time) }
        guard !visible.isEmpty else { return }
        for i in visible { strokes[i].toggleVisibility(at: time) }
        edits.append(.cleared(visible))
    }

    mutating func undo(_ strokes: inout [RecordingInkCapture], at time: TimeInterval) {
        while let edit = edits.popLast() {
            switch edit {
            case .added(let i):
                guard strokes[i].visible(at: time) else { continue }
                strokes[i].toggleVisibility(at: time)
                strokes[i].endedByUndo = true
            case .cleared(let indices):
                for i in indices { strokes[i].toggleVisibility(at: time) }
            }
            return
        }
    }
}

nonisolated extension RecordingInkCapture {
    func visible(at time: TimeInterval) -> Bool {
        RecordingInkTimeline.isVisible(visibilityChanges, at: time) &&
        RecordingInkTimeline.opacity(hideTime: hideUptime, fadesOut: fadesOut, at: time) > 0
    }

    mutating func toggleVisibility(at time: TimeInterval) {
        if visibilityChanges == nil { visibilityChanges = [] }
        visibilityChanges?.append(time)
    }
}

nonisolated enum RecordingPenButtonClick {
    /// The listen-only tap records the bar click that turns the pen on
    /// before the button acts. That click, however long it was held, is the
    /// newest press-down on the bar, its duplicate from the AppKit monitors,
    /// and what followed it on the bar. Presses anywhere else are real.
    static func remove<Press>(
        from presses: inout [Press],
        bar: CGRect,
        duplicateWindow: TimeInterval,
        uptime: (Press) -> TimeInterval,
        point: (Press) -> CGPoint,
        isDown: (Press) -> Bool
    ) {
        guard let down = presses.last(where: { isDown($0) && bar.contains(point($0)) }) else { return }
        let start = uptime(down) - duplicateWindow
        presses.removeAll { uptime($0) >= start && bar.contains(point($0)) }
    }
}

nonisolated enum RecordingPressCopies {
    /// One physical click reaches the capture from both the event tap and the AppKit monitors, and
    /// a monitor's copy can arrive after the tap has already delivered the release (sd-k0g0). So a
    /// press is a copy when any press within `window` of it, not only the last, matches it. A
    /// person's double-click repeats far slower than the window.
    static func isCopy<Press>(_ press: Press, of presses: [Press], window: TimeInterval,
                              uptime: (Press) -> TimeInterval, matches: (Press, Press) -> Bool) -> Bool {
        copyIndex(press, of: presses, window: window, uptime: uptime, matches: matches) != nil
    }

    /// The index of the press `press` copies, if any.
    static func copyIndex<Press>(_ press: Press, of presses: [Press], window: TimeInterval,
                                 uptime: (Press) -> TimeInterval, matches: (Press, Press) -> Bool) -> Int? {
        for index in presses.indices.reversed() {
            let earlier = presses[index]
            // Presses arrive in time order, give or take a copy's delay.
            if uptime(press) - uptime(earlier) >= window { return nil }
            if abs(uptime(press) - uptime(earlier)) < window, matches(earlier, press) { return index }
        }
        return nil
    }
}

/// What is on screen at a source time: each stroke drawn so far, as far as
/// it had been drawn, and how faded it is.
nonisolated struct RecordingInkTimeline: Sendable {
    /// The live pen's rule too: a group of strokes stays for 2.5 s after
    /// its last pen-up, then fades out over 0.5 s.
    static let holdDuration: TimeInterval = 2.5
    static let fadeDuration: TimeInterval = 0.5

    struct Frame: Sendable {
        let stroke: RecordingInkStroke
        let pointCount: Int
        let opacity: Double

        var points: ArraySlice<RecordingInkPoint> { stroke.points.prefix(pointCount) }
    }

    let strokes: [RecordingInkStroke]

    init(strokes: [RecordingInkStroke], hiding hidden: Set<UUID> = []) {
        self.strokes = strokes.filter { !hidden.contains($0.id) }
    }

    var isEmpty: Bool { strokes.isEmpty }

    func frames(at time: TimeInterval) -> [Frame] {
        strokes.compactMap { stroke in
            guard let first = stroke.points.first, time >= first.t else { return nil }
            let opacity = Self.opacity(hideTime: stroke.hideTime, fadesOut: stroke.fadesOut, at: time)
            guard Self.isVisible(stroke.visibilityChanges, at: time), opacity > 0, let last = stroke.points.lastIndex(atOrBefore: time, by: \.t) else { return nil }
            return Frame(stroke: stroke, pointCount: last + 1, opacity: opacity)
        }
    }

    static func isVisible(_ changes: [TimeInterval]?, at time: TimeInterval) -> Bool {
        (changes?.prefix(while: { $0 <= time }).count ?? 0).isMultiple(of: 2)
    }

    static func opacity(hideTime: TimeInterval?, fadesOut: Bool, at time: TimeInterval) -> Double {
        guard let hideTime, time >= hideTime else { return 1 }
        guard fadesOut else { return 0 }
        return max(0, 1 - (time - hideTime) / fadeDuration)
    }
}

/// What a held Freehand stroke turns into.
nonisolated enum FreehandSnap: Equatable {
    /// A shape of `rect`'s size and center, turned `rotation` radians about that center.
    case shape(GeoKind, rect: CGRect, rotation: Double = 0)
    /// A straight line, or an arrow whose head is at `to`.
    case line(from: CGPoint, to: CGPoint, arrow: Bool)
}

nonisolated enum RecordingInkPath {
    static func smoothed(_ samples: [CGPoint]) -> [CGPoint] {
        guard samples.count >= 3 else { return samples }
        var result = samples
        for i in 1..<(samples.count - 1) {
            let radius = min(2, i, samples.count - 1 - i)
            var x = 0.0, y = 0.0, sum = 0.0
            for offset in -radius...radius {
                let weight = Double(3 - abs(offset))
                x += samples[i + offset].x * weight
                y += samples[i + offset].y * weight
                sum += weight
            }
            result[i] = CGPoint(x: x / sum, y: y / sum)
        }
        return result
    }

    /// Quadratic curves through the midpoints of successive samples, so the
    /// live pen, Studio and export draw the same line. One point is a dot.
    static func path(_ samples: [CGPoint]) -> CGPath {
        let points = smoothed(samples)
        let path = CGMutablePath()
        guard let first = points.first, let last = points.last else { return path }
        path.move(to: first)
        for index in points.indices.dropFirst().dropLast() {
            let next = points[index + 1]
            path.addQuadCurve(
                to: CGPoint(x: (points[index].x + next.x) / 2, y: (points[index].y + next.y) / 2),
                control: points[index]
            )
        }
        path.addLine(to: last)
        return path
    }

    /// Receives top-left drawing coordinates from every output, including the live panel.
    static func fitsOval(_ points: [CGPoint]) -> Bool {
        guard closes(points), let first = points.first else { return false }
        let box = bounds(of: points)
        let twiceArea = zip(points, points.dropFirst() + [first]).reduce(0.0) { sum, pair in
            sum + (pair.0.x - first.x) * (pair.1.y - first.y) - (pair.1.x - first.x) * (pair.0.y - first.y)
        }
        return abs(twiceArea) >= box.width * box.height * 0.65
    }

    /// A loop big enough to be a shape that ends near where it started.
    private static func closes(_ points: [CGPoint]) -> Bool {
        guard points.count >= 5, let first = points.first, let last = points.last else { return false }
        let box = bounds(of: points)
        return min(box.width, box.height) >= 8
            && hypot(first.x - last.x, first.y - last.y) <= min(box.width, box.height) * 0.35
    }

    /// The annotator's pause snap: the line, arrow or shape a stroke draws, and where it goes.
    /// `minimum` is the shortest line worth snapping. Its limits are set on synthetic strokes.
    static func snappedShape(_ points: [CGPoint], minimum: Double = 24) -> FreehandSnap? {
        if let line = snappedLine(points, minimum: minimum) { return line }
        // Even spacing, so a slow corner counts for no more than a fast side.
        let samples = evenlySpaced(points, count: 200)
        if let box = snappedBox(samples) { return .shape(.rectangle, rect: box) }
        if fitsOval(samples) {
            let box = bounds(of: points)
            let error = samples.reduce(0.0) { sum, point in
                sum + abs(hypot(2 * (point.x - box.midX) / box.width, 2 * (point.y - box.midY) / box.height) - 1)
            }
            // A rough oval scores 0.071.
            if error <= 0.075 * Double(samples.count) { return .shape(.ellipse, rect: box) }
        }
        // A triangle may point any of four ways; a star stands upright. Both forgive some tilt.
        let tilts = Array(stride(from: -15, through: 15, by: 3))
        return snappedPolygon(samples, .triangle, turns: [0, 90, 180, 270].flatMap { quarter in tilts.map { quarter + $0 } })
            ?? snappedPolygon(samples, .star, turns: Array(stride(from: -18, through: 18, by: 3)))
    }

    /// A straight stroke, or a straight stroke ending in a short hook back from its tip.
    private static func snappedLine(_ points: [CGPoint], minimum: Double) -> FreehandSnap? {
        guard let first = points.first, let last = points.last else { return nil }
        // Thinned, so the jitter of a resting hand doesn't add to the length.
        var path = [first]
        for point in points where hypot(point.x - path[path.count - 1].x, point.y - path[path.count - 1].y) >= minimum * 0.2 {
            path.append(point)
        }
        if path[path.count - 1] != last { path.append(last) }

        // What the stroke is if it has no head.
        let line: FreehandSnap? = isStraight(path) && hypot(last.x - first.x, last.y - first.y) >= minimum
            ? .line(from: first, to: last, arrow: false) : nil
        func reach(_ a: CGPoint, _ b: CGPoint) -> Double { hypot(a.x - b.x, a.y - b.y) }
        // The tip is the peak of the first visit that far out: a head drawn in both directions
        // comes back to it, and may land a little past.
        let farthest = path.map { reach($0, first) }.max() ?? 0
        let near = farthest - min(max(minimum * 0.25, farthest * 0.04), minimum * 0.4)
        guard let arrival = path.indices.first(where: { reach(path[$0], first) >= near }),
              let tipIndex = path[arrival...].prefix(while: { reach($0, first) >= near }).indices
                  .max(by: { reach(path[$0], first) < reach(path[$1], first) }) else { return line }
        let tip = path[tipIndex], length = reach(tip, first), tail = path[(tipIndex + 1)...]
        guard length >= minimum * 1.5, isStraight(Array(path[...tipIndex])),
              let barb = tail.max(by: { reach($0, tip) < reach($1, tip) }) else { return line }
        let size = reach(barb, tip)
        guard size >= min(length * 0.1, minimum * 0.35), size <= length * 0.5 else { return line }
        /// How far a point lies from the tip back toward the start.
        func back(_ p: CGPoint) -> Double { ((p.x - tip.x) * (first.x - tip.x) + (p.y - tip.y) * (first.y - tip.y)) / length }
        // Between 12 and 80 degrees off the shaft, and nothing running on past the tip.
        guard (0.17...0.978).contains(back(barb) / size), tail.allSatisfy({ back($0) >= -length * 0.05 }) else { return line }
        return .line(from: first, to: tip, arrow: true)
    }

    private static func isStraight(_ path: [CGPoint]) -> Bool {
        guard let a = path.first, let b = path.last else { return false }
        let chord = hypot(b.x - a.x, b.y - a.y)
        let length = zip(path, path.dropFirst()).reduce(0.0) { $0 + hypot($1.1.x - $1.0.x, $1.1.y - $1.0.y) }
        return chord > 0 && length <= chord * 1.1 && path.allSatisfy { p in
            abs((p.x - a.x) * (b.y - a.y) - (p.y - a.y) * (b.x - a.x)) <= chord * chord * 0.06
        }
    }

    /// A triangle or a star: at the best turn, the loop runs along the shape's edges filling its
    /// bounds and into all its corners. The star's edges are the pentagram's five lines, which an
    /// outlined star runs along too. The turn is straightened to the nearest quarter.
    private static func snappedPolygon(_ points: [CGPoint], _ kind: GeoKind, turns: [Int]) -> FreehandSnap? {
        let corners = GeoPaths.corners(of: kind)
        let edges = corners.indices.compactMap { i -> (CGPoint, CGPoint)? in
            if kind != .star { return (corners[i], corners[(i + 1) % corners.count]) }
            return i.isMultiple(of: 2) ? (corners[i], corners[(i + 4) % 10]) : nil
        }
        var best: (error: Double, snap: FreehandSnap)?
        for degrees in turns {
            let turn = CGAffineTransform(rotationAngle: Double(degrees) * .pi / 180)
            let turned = points.map { $0.applying(turn.inverted()) }
            guard closes(turned) else { continue }
            let outer = bounds(of: turned)
            let unit = turned.map { CGPoint(x: ($0.x - outer.minX) / outer.width, y: ($0.y - outer.minY) / outer.height) }
            let error = 2 * unit.reduce(0.0) { sum, p in
                sum + edges.reduce(Double.infinity) { nearest, edge in
                    let dx = edge.1.x - edge.0.x, dy = edge.1.y - edge.0.y
                    let t = max(0, min(1, ((p.x - edge.0.x) * dx + (p.y - edge.0.y) * dy) / (dx * dx + dy * dy)))
                    return min(nearest, hypot(p.x - edge.0.x - dx * t, p.y - edge.0.y - dy * t))
                }
            } / Double(unit.count)
            // Rough ones score up to 0.05 with corners within 0.07; a house or a pentagon 0.18 and up.
            guard error <= 0.08, error < best?.error ?? .infinity,
                  corners.allSatisfy({ corner in unit.contains { hypot($0.x - corner.x, $0.y - corner.y) <= 0.1 } })
            else { continue }
            let center = CGPoint(x: outer.midX, y: outer.midY).applying(turn)
            let rect = CGRect(x: center.x - outer.width / 2, y: center.y - outer.height / 2,
                              width: outer.width, height: outer.height)
            let quarter = (Double(degrees) / 90).rounded() * .pi / 2
            best = (error, .shape(kind, rect: rect, rotation: quarter))
        }
        return best?.snap
    }

    /// A box, tilted up to 15 degrees and with rounded or wobbly sides: turned straight, each side's
    /// median gives a rectangle the loop runs along and into all four corners of, which a house or a
    /// trapezoid does not. Returned upright, about the same center.
    private static func snappedBox(_ points: [CGPoint]) -> CGRect? {
        var best: (error: Double, rect: CGRect)?
        for degrees in -15...15 {
            let turn = CGAffineTransform(rotationAngle: Double(degrees) * .pi / 180)
            let turned = points.map { $0.applying(turn) }
            guard fitsOval(turned) else { continue }
            let outer = bounds(of: turned)
            var sides = [[Double]](repeating: [], count: 4) // left, right, top, bottom
            for point in turned {
                let gaps = [(point.x - outer.minX) / outer.width, (outer.maxX - point.x) / outer.width,
                            (point.y - outer.minY) / outer.height, (outer.maxY - point.y) / outer.height]
                let side = gaps.indices.min { gaps[$0] < gaps[$1] }!
                sides[side].append(side < 2 ? point.x : point.y)
            }
            guard sides.allSatisfy({ !$0.isEmpty }) else { continue }
            let edges = sides.map { $0.sorted()[$0.count / 2] }
            guard edges[1] > edges[0], edges[3] > edges[2] else { continue }
            let rect = CGRect(x: edges[0], y: edges[2], width: edges[1] - edges[0], height: edges[3] - edges[2])
            // Both measures with the rectangle scaled to -1...1.
            let scaled = turned.map { CGPoint(x: 2 * ($0.x - rect.midX) / rect.width, y: 2 * ($0.y - rect.midY) / rect.height) }
            let error = scaled.reduce(0.0) { $0 + abs(max(abs($1.x), abs($1.y)) - 1) } / Double(scaled.count)
            // Rough boxes score up to 0.05 and 0.27; a flat-roofed house 0.056 and 0.33.
            let corners = [CGPoint(x: -1, y: -1), CGPoint(x: 1, y: -1), CGPoint(x: -1, y: 1), CGPoint(x: 1, y: 1)]
            guard error <= 0.053, error < best?.error ?? .infinity,
                  corners.allSatisfy({ corner in scaled.contains { hypot($0.x - corner.x, $0.y - corner.y) <= 0.31 } })
            else { continue }
            let center = CGPoint(x: rect.midX, y: rect.midY).applying(turn.inverted())
            best = (error, CGRect(x: center.x - rect.width / 2, y: center.y - rect.height / 2,
                                  width: rect.width, height: rect.height))
        }
        return best?.rect
    }

    /// `count` steps of equal length along the path.
    private static func evenlySpaced(_ points: [CGPoint], count: Int) -> [CGPoint] {
        let segments = zip(points, points.dropFirst())
        let step = segments.reduce(0.0) { $0 + hypot($1.1.x - $1.0.x, $1.1.y - $1.0.y) } / Double(count)
        guard step > 0, let last = points.last else { return points }
        var result = [points[0]], next = step, walked = 0.0
        for (a, b) in segments {
            let length = hypot(b.x - a.x, b.y - a.y)
            while next < walked + length {
                let t = (next - walked) / length
                result.append(CGPoint(x: a.x + (b.x - a.x) * t, y: a.y + (b.y - a.y) * t))
                next += step
            }
            walked += length
        }
        return result + [last]
    }

    private static func bounds(of points: [CGPoint]) -> CGRect {
        points.reduce(CGRect.null) { $0.union(CGRect(origin: $1, size: .zero)) }
    }

    static func draw(_ points: [CGPoint], oval: Bool = false, marker: Int?, color: RecordingInkColor, opacity: Double,
                     width: CGFloat, bounds: CGRect, in context: CGContext) {
        guard let number = marker, let tip = points.first else {
            let geometry = oval ? CGPath(ellipseIn: Self.bounds(of: points), transform: nil) : path(points)
            stroke(geometry, color: color, opacity: opacity, width: width, in: context)
            return
        }
        context.saveGState()
        defer { context.restoreGState() }
        context.setAlpha(opacity)
        context.translateBy(x: tip.x, y: tip.y)
        let scale = width / 6
        context.scaleBy(x: scale, y: scale)
        let center = CGPoint(x: tip.x + 36 * scale <= bounds.maxX ? 22 : -22,
                             y: tip.y - 40 * scale >= bounds.minY ? -26 : 26)
        let navy = CGColor(srgbRed: 0.09, green: 0.13, blue: 0.19, alpha: 1)
        let white = CGColor(gray: 1, alpha: 1)
        context.setLineCap(.round)
        for (ink, thickness) in [(white, 4.0), (navy, 1.5)] {
            context.setStrokeColor(ink)
            context.setLineWidth(thickness)
            context.move(to: .zero)
            context.addLine(to: center)
            context.strokePath()
        }
        let line = CTLineCreateWithAttributedString(NSAttributedString(string: String(number), attributes: [
            NSAttributedString.Key(kCTFontAttributeName as String): CTFontCreateWithName("HelveticaNeue-Bold" as CFString, 13, nil),
            NSAttributedString.Key(kCTForegroundColorAttributeName as String): white
        ]))
        let glyph = CTLineGetBoundsWithOptions(line, .useGlyphPathBounds)
        let radius = max(10, glyph.width / 2 + 3)
        for (position, r) in [(CGPoint.zero, 2.6), (center, radius)] {
            context.setFillColor(navy)
            context.setStrokeColor(white)
            context.setLineWidth(1.5)
            context.addEllipse(in: CGRect(x: position.x - r, y: position.y - r, width: 2*r, height: 2*r))
            context.drawPath(using: .fillStroke)
        }
        context.translateBy(x: center.x, y: center.y)
        context.scaleBy(x: 1, y: -1)
        context.textMatrix = .identity
        context.textPosition = CGPoint(x: -glyph.midX, y: -glyph.midY)
        CTLineDraw(line, context)
    }

    static func stroke(_ path: CGPath, color: RecordingInkColor, opacity: Double, width: CGFloat, in context: CGContext) {
        context.saveGState()
        context.setLineCap(.round)
        context.setLineJoin(.round)
        context.setLineWidth(width)
        context.setStrokeColor(color.cgColor(opacity: opacity))
        context.addPath(path)
        context.strokePath()
        context.restoreGState()
    }
}

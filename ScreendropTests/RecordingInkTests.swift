import CoreGraphics
import Foundation
import Testing

struct RecordingInkTests {
    private func stroke(start: TimeInterval = 1, hideTime: TimeInterval? = 5, fadesOut: Bool = true) -> RecordingInkStroke {
        RecordingInkStroke(
            width: 0.01,
            points: (0..<5).map { RecordingInkPoint(t: start + Double($0) * 0.25, x: 0.1 + Double($0) * 0.1, y: 0.5) },
            hideTime: hideTime,
            fadesOut: fadesOut
        )
    }

    @Test func legacySidecarsOpenWithoutInkAndNewOnesRoundTrip() throws {
        var capture = PointerCaptureFile()
        capture.travel = [PointerTravelSample(time: 0, x: 0.5, y: 0.5)]
        var legacy = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(capture)) as? [String: Any])
        legacy.removeValue(forKey: "ink")
        let decoded = try JSONDecoder().decode(PointerCaptureFile.self, from: JSONSerialization.data(withJSONObject: legacy))
        #expect(decoded.ink.isEmpty && decoded.travel == capture.travel)

        capture.ink = [stroke()]
        #expect(try JSONDecoder().decode(PointerCaptureFile.self, from: JSONEncoder().encode(capture)) == capture)
    }

    @Test func sanitizerKeepsInkInTimeOrderAndDropsWhatCannotBeDrawn() {
        let late = stroke(start: 3)
        var early = stroke(start: 1)
        early.points.swapAt(0, 4)
        early.points.append(RecordingInkPoint(t: .nan, x: 0, y: 0))
        var empty = stroke(); empty.points = []
        var zeroWidth = stroke(); zeroWidth.width = 0
        var capture = PointerCaptureFile()
        capture.ink = [late, early, empty, zeroWidth]

        let ink = PointerStreamSanitizer.sanitize(
            capture, options: PointerSanitizeOptions(recordingSizeInPoints: CGSize(width: 800, height: 600))
        ).sanitizedCapture.ink

        #expect(ink.map(\.id) == [early.id, late.id])
        #expect(ink[0].points == stroke(start: 1).points)
        #expect(ink[1] == late)
    }

    @Test func strokesDrawAsRecordedThenFadeOrVanish() throws {
        let fading = stroke(hideTime: 5)
        let undone = stroke(start: 2, hideTime: 4, fadesOut: false)
        let timeline = RecordingInkTimeline(strokes: [fading, undone])

        #expect(timeline.frames(at: 0.9).isEmpty)
        let drawing = try #require(timeline.frames(at: 1.3).first)
        #expect(drawing.pointCount == 2 && drawing.opacity == 1)
        #expect(timeline.frames(at: 3).map(\.pointCount) == [5, 5])
        #expect(timeline.frames(at: 4).map(\.stroke.id) == [fading.id])
        #expect(abs(try #require(timeline.frames(at: 5.25).first).opacity - 0.5) < 0.0001)
        #expect(timeline.frames(at: 5.5).isEmpty)

        let hidden = RecordingInkTimeline(strokes: [fading, undone], hiding: [fading.id])
        #expect(hidden.frames(at: 3).map(\.stroke.id) == [undone.id])
    }

    @Test func replayFollowsCutsAndSpeedThroughTheClipTimeline() {
        // Keep 0-1.5 s, cut 1.5-3 s, then play 3-7 s at 2x.
        let clips = RecordingClipTimeline(segments: [
            RecordingClipSegment(sourceStart: 0, sourceEnd: 1.5),
            RecordingClipSegment(sourceStart: 3, sourceEnd: 7, speed: 2)
        ])
        let timeline = RecordingInkTimeline(strokes: [stroke(start: 1, hideTime: 4)])

        #expect(timeline.frames(at: clips.sourceTime(at: 1.25)).first?.pointCount == 2)
        // Past the cut the stroke is complete; 0.5 s of editor time is 1 s of source at 2x.
        #expect(timeline.frames(at: clips.sourceTime(at: 1.6)).first?.pointCount == 5)
        #expect(abs((timeline.frames(at: clips.sourceTime(at: 2.125)).first?.opacity ?? 0) - 0.5) < 0.0001)
        #expect(timeline.frames(at: clips.sourceTime(at: 2.25)).isEmpty)
    }

    @Test func liveStrokesMapOntoTheMovieAndDropWhatItCannotPlace() throws {
        let captures = [
            RecordingInkCapture(samples: [
                .init(uptime: 9, point: CGPoint(x: 100, y: 100)),   // before the first frame
                .init(uptime: 11, point: CGPoint(x: 200, y: 150)),
                .init(uptime: 12, point: CGPoint(x: 400, y: 300))
            ], widthInPoints: 6, hideUptime: 14),
            RecordingInkCapture(samples: [.init(uptime: 9.5, point: .zero)], widthInPoints: 6),
            RecordingInkCapture(samples: [.init(uptime: 13, point: CGPoint(x: 80, y: 60))], widthInPoints: 6, hideUptime: 99),
            // Below the recorded window: nothing of it is on the movie.
            RecordingInkCapture(samples: [.init(uptime: 14, point: CGPoint(x: 100, y: 700)),
                                          .init(uptime: 15, point: CGPoint(x: 300, y: 900))], widthInPoints: 6)
        ]
        // The window shrinks to half its size at 12.5 s: ink drawn after
        // that is thicker relative to the movie, as its content is.
        let strokes = RecordingInkStroke.mapped(
            captures, widthScale: { $0 < 12.5 ? 1.0 / 600 : 1.0 / 300 },
            time: { $0 >= 10 && $0 <= 20 ? $0 - 10 : nil },
            point: { point, _ in (x: point.x / 800, y: point.y / 600) }
        )

        #expect(strokes.count == 2)
        let first = try #require(strokes.first)
        #expect(first.id == captures[0].id && abs(first.width - 0.01) < 1e-12 && first.hideTime == 4)
        #expect(first.points == [RecordingInkPoint(t: 1, x: 0.25, y: 0.25), RecordingInkPoint(t: 2, x: 0.5, y: 0.5)])
        // Still on screen at Stop: it stays to the end.
        #expect(strokes[1].hideTime == nil && strokes[1].startTime == 3 && abs(strokes[1].width - 0.02) < 1e-12)
    }

    @Test func turningThePenOnDropsOnlyItsOwnBarClick() {
        struct Press: Equatable { var uptime: TimeInterval; var point: CGPoint; var isDown: Bool }
        let bar = CGRect(x: 500, y: 800, width: 300, height: 52)
        let onBar = CGPoint(x: 610, y: 820), onContent = CGPoint(x: 200, y: 300)
        let resumeClick = [Press(uptime: 2, point: onBar, isDown: true), Press(uptime: 2.1, point: onBar, isDown: false)]
        let contentClick = [Press(uptime: 9.8, point: onContent, isDown: true),
                            Press(uptime: 9.85, point: onContent, isDown: false)]
        // The pen button, held 0.6 s, seen by both the event tap and the AppKit monitors.
        let penClick = [Press(uptime: 9.9, point: onBar, isDown: true), Press(uptime: 9.91, point: onBar, isDown: true),
                        Press(uptime: 10.5, point: onBar, isDown: false), Press(uptime: 10.51, point: onBar, isDown: false)]
        var presses = resumeClick + contentClick + penClick

        RecordingPenButtonClick.remove(from: &presses, bar: bar, duplicateWindow: 0.05,
                                       uptime: \.uptime, point: \.point, isDown: \.isDown)

        // A real click 0.1 s before the pen button stays, and so does an older bar click.
        #expect(presses == resumeClick + contentClick)
        RecordingPenButtonClick.remove(from: &presses, bar: .zero, duplicateWindow: 0.05,
                                       uptime: \.uptime, point: \.point, isDown: \.isDown)
        #expect(presses == resumeClick + contentClick)
    }

    @Test func onlyClosedLoopsWithAreaSnap() {
        let loop = (0...48).map { i in
            let angle = Double(i) * .pi / 24
            return CGPoint(x: cos(angle) * 60 + Double(i % 3), y: sin(angle) * 35)
        }
        #expect(RecordingInkPath.fitsOval(loop))
        #expect(!RecordingInkPath.fitsOval(Array(loop.prefix(28))))
        #expect(!RecordingInkPath.fitsOval([.zero, .init(x: 55, y: 48), .zero]))
    }

    /// A hand-drawn closed path through `corners`, or round an oval: wobbly, ending a little past its start.
    static func handDrawn(_ corners: [CGPoint]) -> [CGPoint] {
        let closed = corners + [corners[0]]
        return zip(closed, closed.dropFirst()).flatMap { a, b in
            (0..<20).map { i in
                let t = Double(i) / 20, wobble = 3 * sin(t * 9)
                return CGPoint(x: a.x + (b.x - a.x) * t + wobble, y: a.y + (b.y - a.y) * t - wobble)
            }
        } + [CGPoint(x: corners[0].x + 6, y: corners[0].y + 2)]
    }

    static func handDrawnOval(width: Double, height: Double, wobble: Double = 0.04) -> [CGPoint] {
        (0...80).map { i in
            let a = Double(i) / 80 * 2 * .pi * 1.05, r = 1 + wobble * sin(a * 5)
            return CGPoint(x: 300 + width / 2 * r * cos(a), y: 200 + height / 2 * r * sin(a))
        }
    }

    /// A box as a mouse draws one: rounded corners, wobbly and maybe bowed sides, tilted, clockwise
    /// from the top edge, and ending past its start (`overshoot` > 0) or short of it (< 0).
    static func roughBox(width: Double, height: Double, radius r: Double, wobble: Double, degrees: Double,
                         overshoot: Double = 0, bow: Double = 0) -> [CGPoint] {
        var points: [CGPoint] = []
        func side(_ a: CGPoint, _ b: CGPoint) {
            let length = hypot(b.x - a.x, b.y - a.y)
            for i in 0..<30 {
                let t = Double(i) / 30, off = wobble * sin(t * 7 + a.x + a.y) + bow * sin(.pi * t)
                points.append(CGPoint(x: a.x + (b.x - a.x) * t - (b.y - a.y) / length * off,
                                      y: a.y + (b.y - a.y) * t + (b.x - a.x) / length * off))
            }
        }
        func corner(_ x: Double, _ y: Double, from start: Double) {
            for i in 0..<8 {
                let a = (start + Double(i) / 8 / 2) * .pi
                points.append(CGPoint(x: x + r * cos(a), y: y + r * sin(a)))
            }
        }
        side(.init(x: r, y: 0), .init(x: width - r, y: 0)); corner(width - r, r, from: -0.5)
        side(.init(x: width, y: r), .init(x: width, y: height - r)); corner(width - r, height - r, from: 0)
        side(.init(x: width - r, y: height), .init(x: r, y: height)); corner(r, height - r, from: 0.5)
        side(.init(x: 0, y: height - r), .init(x: 0, y: r)); corner(r, r, from: 1)
        if overshoot >= 0 {
            points += (0...10).map { CGPoint(x: r + Double($0) * overshoot / 10, y: 2) }
        } else {
            var cut = 0.0
            while cut < -overshoot {
                let last = points.removeLast()
                cut += hypot(last.x - points[points.count - 1].x, last.y - points[points.count - 1].y)
            }
        }
        let turn = CGAffineTransform(translationX: 100, y: 100).rotated(by: degrees * .pi / 180)
        return points.map { $0.applying(turn) }
    }

    @Test func annotatorSnapsRoughTiltedBoxes() {
        // width, height, corner radius, wobble, tilt in degrees, overshoot, bow
        let boxes: [[Double]] = [
            [240, 140, 30, 4, 0, 0, 0], [240, 140, 20, 6, 4, 0, 0], [240, 140, 30, 5, 7, 0, 0],
            [240, 140, 20, 5, 10, 0, 0], [200, 200, 40, 5, -8, 0, 0], [300, 80, 20, 4, 6, 0, 0],
            [240, 140, 20, 5, 3, 40, 0], [240, 140, 20, 5, -3, -40, 0], [240, 140, 55, 4, 5, 0, 0],
            [160, 220, 25, 8, -9, 20, 0], [240, 140, 25, 6, 13, 0, 0], [100, 60, 15, 3, 5, 0, 0],
            [240, 140, 30, 3, 5, 0, 8]
        ]
        for b in boxes {
            let snap = RecordingInkPath.snappedShape(Self.roughBox(width: b[0], height: b[1], radius: b[2], wobble: b[3],
                                                                   degrees: b[4], overshoot: b[5], bow: b[6]))
            #expect(snap?.kind == .rectangle, "\(b)")
            // Straightened at the drawn size, not the larger upright bounds of the tilted loop.
            if let size = snap?.rect?.size {
                #expect(abs(size.width - b[0]) < 16 && abs(size.height - b[1]) < 16, "\(b) gave \(size)")
            }
        }
    }

    @Test func annotatorLeavesOtherOutlinesFreehand() {
        let outlines: [String: [CGPoint]] = [
            "flat house": [.init(x: 200, y: 120), .init(x: 300, y: 170), .init(x: 300, y: 300), .init(x: 100, y: 300), .init(x: 100, y: 170)],
            "trapezoid": [.init(x: 140, y: 100), .init(x: 260, y: 100), .init(x: 320, y: 300), .init(x: 80, y: 300)],
            "right triangle": [.init(x: 100, y: 100), .init(x: 300, y: 300), .init(x: 100, y: 300)],
            "diamond": [.init(x: 200, y: 100), .init(x: 300, y: 200), .init(x: 200, y: 300), .init(x: 100, y: 200)],
            "pentagon": [.init(x: 200, y: 100), .init(x: 295, y: 169), .init(x: 259, y: 281), .init(x: 141, y: 281), .init(x: 105, y: 169)]
        ]
        for (name, corners) in outlines {
            #expect(RecordingInkPath.snappedShape(Self.handDrawn(corners)) == nil, "\(name)")
        }
        // Three sides of a box, the fourth left open.
        let open = Array(Self.roughBox(width: 240, height: 140, radius: 20, wobble: 4, degrees: 4).prefix(114))
        #expect(RecordingInkPath.snappedShape(open) == nil)
    }

    static let handDrawnBox = handDrawn([.init(x: 100, y: 100), .init(x: 340, y: 104), .init(x: 336, y: 240), .init(x: 102, y: 236)])

    @Test func annotatorSnapsOnlyOvalsAndBoxes() {
        #expect(RecordingInkPath.snappedShape(Self.handDrawnBox)?.kind == .rectangle)
        #expect(RecordingInkPath.snappedShape(Self.handDrawnOval(width: 200, height: 200))?.kind == .ellipse)
        #expect(RecordingInkPath.snappedShape(Self.handDrawnOval(width: 320, height: 90))?.kind == .ellipse)
        #expect(RecordingInkPath.snappedShape(Self.handDrawnOval(width: 200, height: 180, wobble: 0.1))?.kind == .ellipse)
        let triangle = Self.handDrawn([.init(x: 200, y: 100), .init(x: 320, y: 300), .init(x: 80, y: 300)])
        #expect(RecordingInkPath.snappedShape(triangle)?.kind == .triangle)
        // Passes `fitsOval` (closed, area over 0.65 of its box) without being either shape.
        let house = Self.handDrawn([.init(x: 200, y: 100), .init(x: 300, y: 170), .init(x: 300, y: 300),
                                    .init(x: 100, y: 300), .init(x: 100, y: 170)])
        #expect(RecordingInkPath.fitsOval(house))
        #expect(RecordingInkPath.snappedShape(house) == nil)
        let eight = (0...80).map { i in
            let a = Double(i) / 80 * 2 * .pi
            return CGPoint(x: 200 + 60 * sin(2 * a), y: 200 + 120 * cos(a))
        }
        #expect(RecordingInkPath.snappedShape(eight) == nil)
        #expect(RecordingInkPath.snappedShape(Array(Self.handDrawnBox.prefix(50))) == nil)
        let scribble = (0...40).map { CGPoint(x: 100 + Double($0) * 6, y: $0.isMultiple(of: 2) ? 100.0 : 180.0) }
        #expect(RecordingInkPath.snappedShape(scribble) == nil)
    }

    @Test func clearAndUndoKeepOriginalTimelineAndNumbers() {
        var history = RecordingInkHistory()
        var captures: [RecordingInkCapture] = []
        for i in 0..<2 {
            let number = history.added(at: i, marker: true)
            captures.append(.init(samples: [.init(uptime: Double(i), point: .zero)], widthInPoints: 6, markerNumber: number))
        }
        history.clear(&captures, at: 3)
        history.undo(&captures, at: 5)
        #expect(history.added(at: 2, marker: true) == 3)
        let mapped = RecordingInkStroke.mapped(captures, widthScale: { _ in 0.01 }, time: { $0 }, point: { _,_ in (0.5, 0.5) })
        let timeline = RecordingInkTimeline(strokes: mapped)
        #expect(timeline.frames(at: 2).compactMap(\.stroke.markerNumber) == [1, 2])
        #expect(timeline.frames(at: 4).isEmpty)
        #expect(timeline.frames(at: 6).compactMap(\.stroke.markerNumber) == [1, 2])
        #expect(RecordingInkHistory.persists(marker: true, bugReport: false))
        #expect(RecordingInkHistory.persists(marker: false, bugReport: true))
        #expect(!RecordingInkHistory.persists(marker: false, bugReport: false))
    }

    @Test func fivePointSmoothingPreservesEndpoints() {
        let input = (0..<7).map { CGPoint(x: $0, y: $0 == 3 ? 9 : 0) }
        let output = RecordingInkPath.smoothed(input)
        #expect(output.first == input.first && output.last == input.last)
        #expect(output[2].y == 2 && output[3].y == 3 && output[4].y == 2)
        #expect(RecordingInkPath.smoothed([]).isEmpty)
    }

    @Test func pathRunsFromFirstToLastSampleAndOnePointIsADot() {
        let points = [CGPoint(x: 0, y: 0), CGPoint(x: 10, y: 0), CGPoint(x: 10, y: 10), CGPoint(x: 20, y: 10)]
        let path = RecordingInkPath.path(points)
        #expect(path.currentPoint == points[3])
        #expect(path.boundingBoxOfPath.contains(CGPoint(x: 10, y: 5)))
        let dot = RecordingInkPath.path([CGPoint(x: 4, y: 4)])
        #expect(!dot.isEmpty && dot.currentPoint == CGPoint(x: 4, y: 4))
        #expect(RecordingInkPath.path([]).isEmpty)
    }
}

extension FreehandSnap {
    var kind: GeoKind? { if case let .shape(kind, _, _) = self { kind } else { nil } }
    var rect: CGRect? { if case let .shape(_, rect, _) = self { rect } else { nil } }
}

@MainActor
@Suite
struct FreehandShapeSnapTests {
    /// A pen path through `points`: each leg wobbling, the whole tilted about the first point.
    static func stroke(_ points: [CGPoint], wobble: Double = 2.5, degrees: Double = 0) -> [CGPoint] {
        let path = zip(points, points.dropFirst()).flatMap { a, b in
            (0..<24).map { i in
                let t = Double(i) / 24, length = hypot(b.x - a.x, b.y - a.y), off = wobble * sin(t * 7)
                return CGPoint(x: a.x + (b.x - a.x) * t - (b.y - a.y) / length * off,
                               y: a.y + (b.y - a.y) * t + (b.x - a.x) / length * off)
            }
        } + [points[points.count - 1]]
        let o = points[0]
        let turn = CGAffineTransform(translationX: o.x, y: o.y).rotated(by: degrees * .pi / 180)
            .translatedBy(x: -o.x, y: -o.y)
        return path.map { $0.applying(turn) }
    }

    /// A closed loop round `corners`, ending a little past its start.
    static func loop(_ corners: [CGPoint], wobble: Double = 3, degrees: Double = 0) -> [CGPoint] {
        let a = corners[0], b = corners[1]
        return stroke(corners + [a, CGPoint(x: a.x + (b.x - a.x) * 0.04, y: a.y + (b.y - a.y) * 0.04)],
                      wobble: wobble, degrees: degrees)
    }

    /// A five-point star with tips `radius` from the center: outlined with notches at `inner`,
    /// or in one crossing stroke (`inner` nil).
    static func star(radius: Double, inner: Double?, degrees: Double) -> [CGPoint] {
        func point(_ i: Int, _ r: Double) -> CGPoint {
            let a = (Double(i) / 5 - 0.5) * .pi
            return CGPoint(x: 300 + r * cos(a), y: 300 + r * sin(a))
        }
        let corners = inner.map { inner in (0..<10).map { point($0, $0.isMultiple(of: 2) ? radius : radius * inner) } }
            ?? [0, 4, 8, 2, 6].map { point($0, radius) }
        return loop(corners, degrees: degrees)
    }

    @Test(arguments: [0.0, 6, -9, 38, 90, 155])
    func straightStrokesBecomeLines(degrees: Double) throws {
        let path = Self.stroke([.init(x: 100, y: 100), .init(x: 340, y: 100)], wobble: 4, degrees: degrees)
        guard case let .line(from, to, arrow) = try #require(RecordingInkPath.snappedShape(path)) else {
            Issue.record("Not a line"); return
        }
        #expect(!arrow && from == path.first && to == path.last)
    }

    @Test func hookedStrokesBecomeArrowsPointingTheWayTheyWereDrawn() throws {
        let start = CGPoint(x: 100, y: 200), tip = CGPoint(x: 360, y: 200)
        let hooks: [[CGPoint]] = [
            [.init(x: 312, y: 172)], [.init(x: 312, y: 228)], [.init(x: 330, y: 160)], [.init(x: 290, y: 180)],
            // Both sides of the head in the one stroke.
            [.init(x: 315, y: 172), tip, .init(x: 315, y: 228)]
        ]
        for hook in hooks {
            for degrees in [0.0, 7, -35, 180, 260] {
                let path = Self.stroke([start, tip] + hook, degrees: degrees)
                guard case let .line(from, to, arrow) = RecordingInkPath.snappedShape(path) else {
                    Issue.record("\(hook) at \(degrees) is not an arrow"); continue
                }
                let turned = CGAffineTransform(translationX: start.x, y: start.y).rotated(by: degrees * .pi / 180)
                    .translatedBy(x: -start.x, y: -start.y)
                let expected = tip.applying(turned)
                #expect(arrow && from == path.first && hypot(to.x - expected.x, to.y - expected.y) < 8, "\(hook) at \(degrees)")
            }
        }
    }

    @Test(arguments: [-6.0, 2, 4, 8])
    func bothBarbsSurviveAReturnThatMissesTheTip(past: Double) {
        let tip = CGPoint(x: 360, y: 200)
        let path = Self.stroke([.init(x: 100, y: 200), tip, .init(x: 315, y: 172), .init(x: 360 + past, y: 200),
                                .init(x: 315, y: 228)], wobble: 0)
        guard case let .line(_, to, arrow) = RecordingInkPath.snappedShape(path) else { Issue.record("Not snapped"); return }
        #expect(arrow && abs(to.x - tip.x) <= 8 && abs(to.y - tip.y) < 2)
    }

    @Test(arguments: [(130.0, 10.5), (250, 15), (350, 15), (500, 25), (500, 11)])
    func longShaftsWithOrdinaryHeadsBecomeArrows(shaft: Double, barb: Double) {
        let start = CGPoint(x: 100, y: 200), tip = CGPoint(x: 100 + shaft, y: 200)
        let one = CGPoint(x: tip.x - barb * 0.87, y: 200 - barb * 0.5)
        let other = CGPoint(x: one.x, y: 200 + barb * 0.5)
        for head in [[one], [one, tip, other]] {
            for degrees in [0.0, 9, 140] {
                let path = Self.stroke([start, tip] + head, wobble: 1, degrees: degrees)
                guard case let .line(_, to, arrow) = RecordingInkPath.snappedShape(path) else {
                    Issue.record("\(head.count) at \(degrees): not snapped"); continue
                }
                let end = tip.applying(CGAffineTransform(translationX: start.x, y: start.y).rotated(by: degrees * .pi / 180)
                    .translatedBy(x: -start.x, y: -start.y))
                #expect(arrow && hypot(to.x - end.x, to.y - end.y) < 6, "\(head.count) at \(degrees)")
            }
        }
    }

    @Test func aPlainLongLineStaysALine() {
        for degrees in [0.0, 9, 140] {
            let path = Self.stroke([.init(x: 100, y: 200), .init(x: 600, y: 200)], wobble: 5, degrees: degrees)
            guard case let .line(_, _, arrow) = RecordingInkPath.snappedShape(path) else { Issue.record("Not snapped"); continue }
            #expect(!arrow, "\(degrees)")
        }
    }

    @Test func roughTrianglesBecomeTriangles() {
        let corners: [CGPoint] = [.init(x: 220, y: 100), .init(x: 330, y: 290), .init(x: 110, y: 290)]
        for degrees in [0.0, 6, -8, 11] {
            let snap = RecordingInkPath.snappedShape(Self.loop(corners, wobble: 5, degrees: degrees))
            #expect(snap?.kind == .triangle, "\(degrees)")
            if let size = snap?.rect?.size { #expect(abs(size.width - 220) < 20 && abs(size.height - 190) < 20, "\(size)") }
        }
        // Point down, drawn starting from the top left.
        let down: [CGPoint] = [.init(x: 100, y: 100), .init(x: 320, y: 104), .init(x: 208, y: 290)]
        guard case let .shape(kind, _, rotation) = RecordingInkPath.snappedShape(Self.loop(down)) else {
            Issue.record("Not a shape"); return
        }
        #expect(kind == .triangle && abs(abs(rotation) - .pi) < 0.01)
    }

    @Test func outlinedAndCrossedStarsBecomeStars() {
        for inner in [0.36, 0.42, 0.5, nil] as [Double?] {
            for degrees in [0.0, 7, -9] {
                let snap = RecordingInkPath.snappedShape(Self.star(radius: 130, inner: inner, degrees: degrees))
                #expect(snap?.kind == .star, "\(String(describing: inner)) at \(degrees)")
                if let size = snap?.rect?.size { #expect(abs(size.width - 247) < 30 && abs(size.height - 235) < 30, "\(size)") }
            }
        }
    }

    @Test func otherStrokesStayFreehand() {
        let strokes: [String: [CGPoint]] = [
            "L": Self.stroke([.init(x: 100, y: 100), .init(x: 100, y: 260), .init(x: 300, y: 260)]),
            "check mark": Self.stroke([.init(x: 100, y: 200), .init(x: 150, y: 260), .init(x: 300, y: 100)]),
            "underline and back": Self.stroke([.init(x: 100, y: 200), .init(x: 340, y: 200), .init(x: 120, y: 214)]),
            "hook the wrong way": Self.stroke([.init(x: 100, y: 200), .init(x: 340, y: 200), .init(x: 400, y: 170)]),
            "arc": (0...40).map { CGPoint(x: 100 + Double($0) * 6, y: 200 - 50 * sin(Double($0) / 40 * .pi)) },
            "zigzag": Self.stroke([.init(x: 100, y: 100), .init(x: 160, y: 200), .init(x: 220, y: 100), .init(x: 280, y: 200)]),
            "short dash": Self.stroke([.init(x: 100, y: 100), .init(x: 115, y: 100)], wobble: 0),
            "bow tie": Self.loop([.init(x: 100, y: 100), .init(x: 320, y: 300), .init(x: 320, y: 100), .init(x: 100, y: 300)]),
            "hexagon on end": Self.loop([.init(x: 200, y: 100), .init(x: 290, y: 150), .init(x: 290, y: 250),
                                         .init(x: 200, y: 300), .init(x: 110, y: 250), .init(x: 110, y: 150)]),
            "right triangle": Self.loop([.init(x: 100, y: 100), .init(x: 300, y: 300), .init(x: 100, y: 300)])
        ]
        for (name, path) in strokes {
            // A hexagon is round enough to stay the oval it was before.
            let snap = RecordingInkPath.snappedShape(path)
            if name == "hexagon on end" { #expect(snap?.kind == .ellipse) } else { #expect(snap == nil, "\(name)") }
        }
    }
}

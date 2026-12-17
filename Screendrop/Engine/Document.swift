import CoreGraphics
import Foundation

/// The shape store: shapes in z-order (back to front), arrow bindings, and the derived geometry
/// every other system reads. This plays the role of old-apps's `Editor` for the parts the ported
/// engines need - `getShape`, `getShapeGeometry`, `getShapePageTransform`, `getShapePageBounds`.
final class AnnoDocument {
    private(set) var shapes: [AnnoShape] = []
    private(set) var bindings: [ArrowBinding] = []

    private var indexById: [AnnoShapeID: Int] = [:]
    private var geometryCache: [AnnoShapeID: Geometry2d] = [:]
    private var arrowInfoCache: [AnnoShapeID: ArrowInfo] = [:]
    private var renderCache: [AnnoShapeID: [RenderElement]] = [:]

    // MARK: - Reading

    func shape(_ id: AnnoShapeID) -> AnnoShape? {
        guard let i = indexById[id] else { return nil }
        return shapes[i]
    }

    func index(of id: AnnoShapeID) -> Int? { indexById[id] }

    func pageTransform(_ shape: AnnoShape) -> Mat { shape.pageTransform }

    func pageTransform(_ id: AnnoShapeID) -> Mat? { shape(id)?.pageTransform }

    /// A point in page space expressed in the shape's local space.
    func pointInShapeSpace(_ shape: AnnoShape, _ pagePoint: Vec) -> Vec {
        shape.pageTransform.inverse.applyToPoint(pagePoint)
    }

    /// The shape's geometry in its own local space.
    func geometry(_ id: AnnoShapeID) -> Geometry2d? {
        if let cached = geometryCache[id] { return cached }
        guard let shape = shape(id) else { return nil }
        let geometry = AnnoShapeGeometry.build(shape, in: self)
        geometryCache[id] = geometry
        return geometry
    }

    func geometry(_ shape: AnnoShape) -> Geometry2d {
        geometry(shape.id) ?? AnnoShapeGeometry.build(shape, in: self)
    }

    /// The shape's bounds in page space, as the bounds of its transformed geometry.
    func pageBounds(_ id: AnnoShapeID) -> Box? {
        guard let shape = shape(id), let geometry = geometry(id) else { return nil }
        return Box.fromPoints(shape.pageTransform.applyToPoints(geometry.vertices))
    }

    /// The page-space box covering everything drawn: each shape's rendered
    /// paths and glyphs, outset by half their stroke, arrowheads included,
    /// and its numbered callouts. Unlike `pageBounds`, which follows the
    /// geometry's centerline, this is what actually lands on the image.
    /// Redactions and spotlights act on the screenshot itself, so they don't
    /// count. Nil when nothing is drawn.
    func renderedPageBounds() -> CGRect? {
        var union: CGRect?
        for shape in shapes {
            // The outlines themselves are moved into page space and measured
            // there: rotating a local bounding box would overshoot for any
            // rotated shape. The page transform only moves and rotates, so the
            // stroke keeps its width.
            var toPage = shape.pageTransform.cgAffineTransform
            for element in renderElements(shape.id) {
                var page: CGRect
                switch element.content {
                case let .path(path), let .glyphs(path):
                    guard let pagePath = path.copy(using: &toPage) else { continue }
                    page = pagePath.boundingBoxOfPath
                    if element.stroke != nil {
                        page = page.insetBy(dx: -element.strokeWidth / 2, dy: -element.strokeWidth / 2)
                    }
                case let .numbered(props):
                    let disc = CGRect(x: 0, y: 0, width: props.diameter, height: props.diameter)
                    page = CGPath(ellipseIn: disc, transform: &toPage).boundingBoxOfPath
                    if let tail = props.tailPath?.copy(using: &toPage) {
                        let outline = Swift.max(1, props.diameter * 0.055) / 2
                        page = page.union(tail.boundingBoxOfPath.insetBy(dx: -outline, dy: -outline))
                    }
                case let .magnifier(props):
                    page = props.ringRect.union(props.loupeRect)
                        .insetBy(dx: -props.strokeWidth / 2, dy: -props.strokeWidth / 2)
                        .applying(toPage)
                case let .image(props):
                    page = CGRect(x: 0, y: 0, width: props.w, height: props.h).applying(toPage)
                case let .highlighterBand(band):
                    guard let pagePath = band.fringePath.copy(using: &toPage) else { continue }
                    page = pagePath.boundingBoxOfPath
                case .redaction, .spotlight:
                    continue
                }
                guard !page.isNull else { continue }
                union = union.map { $0.union(page) } ?? page
            }
        }
        return union
    }

    /// The shape's local bounds transformed into page space, kept as a rotated quad.
    func pageCorners(_ id: AnnoShapeID) -> [Vec]? {
        guard let shape = shape(id), let geometry = geometry(id) else { return nil }
        return shape.pageTransform.applyToPoints(geometry.bounds.corners)
    }

    // MARK: - Arrow info

    /// The resolved geometry of an arrow: where its body actually starts and ends once bindings,
    /// intersections and arrowhead offsets are taken into account.
    func arrowInfo(_ id: AnnoShapeID) -> ArrowInfo? {
        if let cached = arrowInfoCache[id] { return cached }
        guard let shape = shape(id), case .arrow = shape.kind else { return nil }
        let info = ArrowEngine.getArrowInfo(self, shape)
        arrowInfoCache[id] = info
        return info
    }

    /// What to draw for a shape, cached until the shape itself changes.
    ///
    /// Rebuilding this per frame meant panning re-ran the whole freehand pipeline for strokes whose
    /// pixels hadn't moved. old-apps sidesteps it by giving each shape its own DOM node and only
    /// touching its transform; the cache is the same idea.
    func renderElements(_ id: AnnoShapeID) -> [RenderElement] {
        if let cached = renderCache[id] { return cached }
        guard let shape = shape(id) else { return [] }
        let elements = AnnoShapeRenderer.elements(for: shape, in: self)
        renderCache[id] = elements
        return elements
    }

    func arrowBindings(_ arrowId: AnnoShapeID) -> ArrowBindings {
        ArrowBindings(
            start: bindings.first { $0.arrowId == arrowId && $0.terminal == .start },
            end: bindings.first { $0.arrowId == arrowId && $0.terminal == .end }
        )
    }

    func bindings(from arrowId: AnnoShapeID) -> [ArrowBinding] {
        bindings.filter { $0.arrowId == arrowId }
    }

    func bindings(to shapeId: AnnoShapeID) -> [ArrowBinding] {
        bindings.filter { $0.toId == shapeId }
    }

    // MARK: - Writing

    /// Drop the derived state for specific shapes.
    ///
    /// An arrow's shape depends on whatever it's bound to, so moving a shape also invalidates the
    /// arrows attached to it - but nothing else. Clearing every cache on every edit meant dragging
    /// one shape recomputed the geometry of all the others.
    private func invalidate(_ ids: Set<AnnoShapeID>) {
        var stale = ids
        for binding in bindings where ids.contains(binding.toId) {
            stale.insert(binding.arrowId)
        }
        for id in stale {
            geometryCache.removeValue(forKey: id)
            arrowInfoCache.removeValue(forKey: id)
            renderCache.removeValue(forKey: id)
        }
    }

    /// For edits that can touch anything: undo, restoring a snapshot, loading a scratchpad.
    private func invalidateAll() {
        geometryCache.removeAll(keepingCapacity: true)
        arrowInfoCache.removeAll(keepingCapacity: true)
        renderCache.removeAll(keepingCapacity: true)
    }

    private func reindex() {
        indexById.removeAll(keepingCapacity: true)
        for (i, shape) in shapes.enumerated() { indexById[shape.id] = i }
    }

    func add(_ shape: AnnoShape) {
        shapes.append(shape)
        reindex()
        invalidate([shape.id])
    }

    func update(_ shape: AnnoShape) {
        guard let i = indexById[shape.id] else { return }
        shapes[i] = shape
        invalidate([shape.id])
    }

    func update(_ id: AnnoShapeID, _ transform: (inout AnnoShape) -> Void) {
        guard let i = indexById[id] else { return }
        transform(&shapes[i])
        invalidate([id])
    }

    func delete(_ ids: Set<AnnoShapeID>) {
        shapes.removeAll { ids.contains($0.id) }
        // Bindings that point at a deleted shape, or belong to a deleted arrow, go with it.
        // Read the arrows off the doomed shapes before the bindings go.
        let stale = ids.union(bindings.filter { ids.contains($0.toId) }.map(\.arrowId))
        bindings.removeAll { ids.contains($0.arrowId) || ids.contains($0.toId) }
        reindex()
        invalidate(stale)
    }

    func setBinding(_ binding: ArrowBinding) {
        bindings.removeAll { $0.arrowId == binding.arrowId && $0.terminal == binding.terminal }
        bindings.append(binding)
        invalidate([binding.arrowId])
    }

    func removeBinding(arrowId: AnnoShapeID, terminal: ArrowTerminal) {
        bindings.removeAll { $0.arrowId == arrowId && $0.terminal == terminal }
        invalidate([arrowId])
    }

    // MARK: - Snapshots (undo/redo)

    struct Snapshot: Codable {
        var shapes: [AnnoShape]
        var bindings: [ArrowBinding]
    }

    func snapshot() -> Snapshot {
        Snapshot(shapes: shapes, bindings: bindings)
    }

    func restore(_ snapshot: Snapshot) {
        shapes = snapshot.shapes
        bindings = snapshot.bindings
        reindex()
        invalidateAll()
    }
}

extension AnnoDocument.Snapshot {
    /// Moves shapes placed on an image's raw pixel grid onto the upright image its EXIF
    /// `orientation` (2-8) describes, so every shape covers exactly the pixels it covered before.
    /// `uprightSize` is the image's size with the orientation applied. In a mirrored orientation
    /// a text or callout box moves exactly, but its glyphs keep their up direction unmirrored.
    func uprighted(exifOrientation orientation: Int, uprightSize: CGSize) -> Self {
        let quarterTurned = (5...8).contains(orientation)
        let w = Double(quarterTurned ? uprightSize.height : uprightSize.width)
        let h = Double(quarterTurned ? uprightSize.width : uprightSize.height)
        // Raw -> upright is translate(offset) * rotate(angle) * (mirrored ? flip x : identity).
        let angle: Double, mirrored: Bool, offset: Vec
        switch orientation {
        case 2: (angle, mirrored, offset) = (0, true, Vec(w, 0))
        case 3: (angle, mirrored, offset) = (.pi, false, Vec(w, h))
        case 4: (angle, mirrored, offset) = (.pi, true, Vec(0, h))
        case 5: (angle, mirrored, offset) = (-.pi / 2, true, Vec(0, 0))
        case 6: (angle, mirrored, offset) = (.pi / 2, false, Vec(h, 0))
        case 7: (angle, mirrored, offset) = (.pi / 2, true, Vec(h, w))
        case 8: (angle, mirrored, offset) = (-.pi / 2, false, Vec(0, w))
        default: return self
        }
        let map = Mat.multiply(
            Mat.multiply(Mat.translate(offset.x, offset.y), Mat.rotate(angle)),
            Mat.scale(mirrored ? -1 : 1, 1)
        )

        var result = self
        result.shapes = shapes.map { shape in
            var shape = shape
            let origin = map.applyToPoint(Vec(shape.x, shape.y))
            shape.x = origin.x
            shape.y = origin.y
            guard mirrored else {
                shape.rotation += angle
                return shape
            }
            // rotate(angle) * flip * rotate(r) == rotate(angle - r) * flip: the shape turns by
            // angle - r and its own geometry flips across its local y axis.
            shape.rotation = angle - shape.rotation
            let boxWidth: Double
            switch shape.kind {
            case var .draw(props):
                props.points = props.points.map { Vec(-$0.x, $0.y, $0.z) }
                shape.kind = .draw(props)
                return shape
            case var .arrow(props):
                props.start = Vec(-props.start.x, props.start.y, props.start.z)
                props.end = Vec(-props.end.x, props.end.y, props.end.z)
                props.bend = -props.bend
                shape.kind = .arrow(props)
                return shape
            case var .magnifier(props):
                props.ring.x = -props.ring.x
                props.loupe.x = -props.loupe.x
                shape.kind = .magnifier(props)
                return shape
            case let .geo(props): boxWidth = props.w
            case let .redaction(props): boxWidth = props.w
            case let .highlight(props): boxWidth = props.w
            case let .image(props): boxWidth = props.w
            case let .numbered(props): boxWidth = props.diameter
            case let .text(props): boxWidth = Double(TextMeasure.measure(props).width)
            }
            // The flipped box spans -w...0; it is the same box with its origin moved by -w.
            let shift = Mat.rotate(shape.rotation).applyToPoint(Vec(-boxWidth, 0))
            shape.x += shift.x
            shape.y += shift.y
            return shape
        }
        if mirrored {
            result.bindings = bindings.map { binding in
                var binding = binding
                binding.normalizedAnchor.x = 1 - binding.normalizedAnchor.x
                return binding
            }
        }
        return result
    }
}

/// Builds the local-space geometry for a shape, mirroring each shape util's `getGeometry`.
enum AnnoShapeGeometry {
    static func build(_ shape: AnnoShape, in document: AnnoDocument) -> Geometry2d {
        switch shape.kind {
        case let .draw(props):
            return drawGeometry(props)
        case let .geo(props):
            // The geometry flattens the same path that gets drawn, so hit-testing, selection
            // bounds and arrow intersections all follow exactly what's on screen.
            let isFilled = props.fill != .none
            switch props.geo {
            case .rectangle:
                guard props.cornerRadius > 0.5 else {
                    return Rectangle2d(width: props.w, height: props.h, isFilled: isFilled)
                }
                let vertices = GeoPaths.path(for: props).vertices()
                guard vertices.count >= 3 else {
                    return Rectangle2d(width: props.w, height: props.h, isFilled: isFilled)
                }
                return Polygon2d(points: vertices, isFilled: isFilled)
            case .ellipse:
                return Ellipse2d(width: props.w, height: props.h, isFilled: isFilled)
            case .triangle, .star:
                return Polygon2d(points: GeoPaths.path(for: props).vertices(), isFilled: isFilled)
            }
        case let .arrow(props):
            let body = arrowGeometry(shape, in: document)
            guard let info = document.arrowInfo(shape.id),
                  let label = ArrowLabel.layout(props, midpoint: info.middle, rotation: shape.rotation) else { return body }
            let rect = TextMeasure.outerRect(label.text)
            let box = Rectangle2d(x: rect.minX, y: rect.minY, width: rect.width, height: rect.height, isFilled: true)
            return Group2d(children: [body, box.transformed(label.transform)])
        case let .text(props):
            // Includes a box's padding, so the box selects, hit-tests and binds arrows as a whole.
            let rect = TextMeasure.outerRect(props)
            return Rectangle2d(
                x: Double(rect.minX),
                y: Double(rect.minY),
                width: Double(rect.width),
                height: Double(rect.height),
                isFilled: true
            )
        case let .redaction(props):
            return Rectangle2d(width: props.w, height: props.h, isFilled: true)
        case let .highlight(props):
            return Rectangle2d(width: props.w, height: props.h, isFilled: true)
        case let .image(props):
            return Rectangle2d(width: props.w, height: props.h, isFilled: true)
        case let .numbered(props):
            return Ellipse2d(width: props.diameter, height: props.diameter, isFilled: true)
        case let .magnifier(props):
            return props.geometry
        }
    }

    /// The drawing app's `DrawShapeUtil.getGeometry`: the streamlined centerline, or a circle for
    /// a dot.
    private static func drawGeometry(_ props: DrawProps) -> Geometry2d {
        let points = props.points
        let sw = props.strokeWidth + 1

        guard !points.isEmpty else {
            return Circle2d(x: -sw, y: -sw, radius: sw, isFilled: true)
        }

        // A dot: a stroke small enough that it's really just a blob.
        let box = Box.fromPoints(points)
        if box.width < sw * 2 && box.height < sw * 2 {
            return Circle2d(x: -sw, y: -sw, radius: sw, isFilled: true)
        }

        let options = FreehandSettings.forDrawShape(
            isPen: props.isPen,
            isComplete: props.isComplete,
            strokeWidth: sw,
            forceComplete: true,
            forceSolid: true
        )
        let strokePoints = StrokeOutline.getStrokePoints(points, options).map { $0.point }

        if props.isClosed && strokePoints.count > 2 {
            return Polygon2d(points: strokePoints, isFilled: false)
        }
        if strokePoints.count < 2 {
            return Circle2d(x: -sw, y: -sw, radius: sw, isFilled: true)
        }
        return Polyline2d(points: strokePoints)
    }

    /// An arrow's geometry is its resolved body: a segment or an arc.
    private static func arrowGeometry(_ shape: AnnoShape, in document: AnnoDocument) -> Geometry2d {
        guard let info = ArrowEngine.getArrowInfo(document, shape) else {
            return Polyline2d(points: [Vec(0, 0), Vec(1, 1)])
        }
        switch info.body {
        case let .straight(start, end):
            if Vec.equals(start, end) {
                return Polyline2d(points: [start, Vec.addXY(end, 1, 1)])
            }
            return Edge2d(start: start, end: end)
        case let .arc(arc):
            guard arc.radius.isFinite, arc.radius > 0, !Vec.equals(info.start.point, info.end.point) else {
                return Edge2d(start: info.start.point, end: info.end.point)
            }
            return Arc2d(
                center: arc.center,
                start: info.start.point,
                end: info.end.point,
                sweepFlag: arc.sweepFlag,
                largeArcFlag: arc.largeArcFlag
            )
        }
    }
}

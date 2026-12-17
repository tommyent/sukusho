import AppKit
import Foundation

/// The pointer state machine: which interaction a press starts, how a drag updates it, and what a
/// release commits. Ported from the drawing-app's `Editor/EditorInteraction.swift`.
extension AnnoEditor {
    // MARK: - Down

    func pointerDown(_ pointer: PointerInfo) {
        let selected = selectedIds
        defer { choseSelection = selectedIds != selected }
        setSnapGuides([])
        setHoveredShape(nil)
        // A press outside the active text box commits it. On empty canvas (or with Command held),
        // that click only finishes typing rather than immediately starting another shape; on
        // another shape, it commits first and then grabs that shape (ignoring handles that were
        // hidden while editing).
        if let editingId = editingTextId, hitShape(at: pointer.pagePoint)?.id != editingId {
            stopEditingText()
            if !pointer.command, hitShape(at: pointer.pagePoint) != nil {
                beginSelectInteraction(pointer, allowHandles: false)
            }
            notifyChanged()
            return
        }

        // Decide once at mouse-down. Changing modifiers later cannot turn a move into a draw.
        if !pointer.command,
           handle(at: pointer.screenPoint) != nil || hitShape(at: pointer.pagePoint) != nil {
            beginSelectInteraction(pointer)
            notifyChanged()
            return
        }

        if tool.createsAnnotation { selectedIds.removeAll() }
        switch tool {
        case .select:
            beginSelectInteraction(pointer)
        case .freehand:
            beginDrawing(pointer)
        case .text:
            createText(at: pointer.pagePoint)
        case .rectangle, .filledRectangle, .ellipse, .highlight, .blur, .pixelate:
            beginBoxShape(pointer)
        case .numberedCircle:
            createNumberedCircle(at: pointer.pagePoint)
        case .line, .arrow, .highlighter:
            beginArrow(pointer)
        case .magnifier:
            beginMagnifier(pointer)
        }
        notifyChanged()
    }

    private func beginSelectInteraction(_ pointer: PointerInfo, allowHandles: Bool = true) {
        // A selection handle takes priority over the shapes under it.
        if allowHandles, let handle = handle(at: pointer.screenPoint), let bounds = selectionBounds {
            switch handle {
            case .magnifierRing, .magnifierLoupe, .magnifierRingResize, .magnifierLoupeResize:
                guard let shape = selectedShapes.first else { return }
                beginMagnifierDrag(shape, handle: handle, pointer: pointer)
            case .arrowStart, .arrowMiddle, .arrowEnd:
                guard let shape = selectedShapes.first else { return }
                markUndo()
                setInteraction(.draggingArrowHandle(id: shape.id, handle: handle))
            case .textTail:
                guard let shape = selectedShapes.first else { return }
                markUndo()
                setInteraction(.draggingTextTail(id: shape.id))
            case .rotate:
                markUndo()
                let center = bounds.pageCenter
                setInteraction(.rotating(
                    center: center,
                    startAngle: Vec.angle(center, pointer.pagePoint),
                    initial: document.snapshot()
                ))
            default:
                markUndo()
                setInteraction(.resizing(handle: handle, bounds: bounds, initial: document.snapshot()))
            }
            return
        }

        // The second click of a double-click edits the text under it. Returning here skips
        // markUndo and the translate the single click starts just below.
        if pointer.clickCount >= 2,
           let shape = hitShape(at: pointer.pagePoint), shape.isText {
            startEditingText(shape.id, caretAt: pointer.pagePoint)
            return
        }

        if let shape = hitShape(at: pointer.pagePoint) {
            if !pointer.shift, case let .magnifier(props) = shape.kind {
                let local = document.pointInShapeSpace(shape, pointer.pagePoint)
                let handle: AnnoSelectionHandle? = props.path(props.loupeRect).contains(local.cgPoint) ? .magnifierLoupe
                    : props.path(props.ringRect).contains(local.cgPoint) ? .magnifierRing : nil
                if let handle {
                    selectedIds = [shape.id]
                    beginMagnifierDrag(shape, handle: handle, pointer: pointer)
                    return
                }
            }
            if pointer.shift {
                if selectedIds.contains(shape.id) {
                    selectedIds.remove(shape.id)
                } else {
                    selectedIds.insert(shape.id)
                }
            } else if !selectedIds.contains(shape.id) {
                selectedIds = [shape.id]
            }
            guard !selectedIds.isEmpty else { return }
            markUndo()
            setInteraction(.translating(origin: pointer.pagePoint, initial: initialPositions(), anchors: snapAnchors(for: selectedShapes)))
            return
        }

        if !pointer.shift { selectedIds.removeAll() }
        setInteraction(.brushing(origin: pointer.pagePoint))
        setBrush(Box(pointer.pagePoint.x, pointer.pagePoint.y, 0, 0))
    }

    private func initialPositions() -> [AnnoShapeID: Vec] {
        var initial: [AnnoShapeID: Vec] = [:]
        for id in selectedIds {
            if let shape = document.shape(id) { initial[id] = Vec(shape.x, shape.y) }
        }
        return initial
    }

    // MARK: - Creation

    private func beginDrawing(_ pointer: PointerInfo) {
        markUndo()
        var props = DrawProps()
        props.swatch = currentSwatch
        props.strokeWidth = pageStrokeWidth(currentStrokeWidth)
        props.isPen = pointer.isPen
        props.points = [Vec(0, 0, props.isPen ? pointer.pressure : 0.5)]
        let shape = AnnoShape(x: pointer.pagePoint.x, y: pointer.pagePoint.y, kind: .draw(props))
        document.add(shape)
        setInteraction(.drawing(id: shape.id, origin: pointer.pagePoint))
        armSnapPause(at: pointer.screenPoint)
    }

    private func armSnapPause(at screenPoint: Vec) {
        snapRestPoint = screenPoint
        snapTask?.cancel()
        snapTask = Task { [weak self, snapPause] in
            try? await Task.sleep(for: snapPause)
            if !Task.isCancelled { self?.pointerPaused() }
        }
    }

    /// The pointer has rested mid-stroke: a stroke that reads as a line, an arrow or a shape
    /// becomes one, under the stroke's own undo mark.
    private func pointerPaused() {
        let id: AnnoShapeID, origin: Vec, anchor: Vec, stroke: AnnoShape
        var headOnly = false
        switch interaction {
        case let .drawing(drawing, from):
            guard let shape = document.shape(drawing) else { return }
            (id, origin, anchor, stroke) = (drawing, from, snapRestPoint, shape)
        // A shape already showing changes only one way: a Line gains the head drawn since.
        // Its ring moves to where the pointer rests now, at the end of the head.
        case let .snapped(snapped, from, kept, _) where document.shape(snapped)?.arrowProps?.arrowheadEnd == Arrowhead.none:
            (id, origin, anchor, stroke, headOnly) = (snapped, from, snapRestPoint, kept, true)
        default:
            return
        }
        var shape = stroke
        guard let draw = shape.drawProps,
              let snap = RecordingInkPath.snappedShape(draw.points.map { CGPoint(x: $0.x, y: $0.y) },
                                                       minimum: pageDistance(forScreen: 24))
        else { return }
        if headOnly { guard case .line(_, _, arrow: true) = snap else { return } }
        // Hand-drawn follows the user's style, as for a dragged shape.
        switch snap {
        case let .shape(kind, rect, rotation):
            var props = GeoProps()
            props.geo = kind
            props.w = rect.width
            props.h = rect.height
            props.swatch = draw.swatch
            props.strokeWidth = draw.strokeWidth
            // Never filled, which would cover what was circled.
            props.dash = currentDash
            // The shape turns about its origin, so find the origin that keeps the center.
            let half = Vec.rot(Vec(rect.width / 2, rect.height / 2), rotation)
            shape.x += rect.midX - half.x
            shape.y += rect.midY - half.y
            shape.rotation = rotation
            shape.kind = .geo(props)
        case let .line(from, to, arrow):
            var props = ArrowProps()
            props.swatch = draw.swatch
            props.strokeWidth = draw.strokeWidth
            props.dash = currentDash
            props.arrowheadStart = .none
            props.arrowheadEnd = !arrow ? .none : currentArrowheadEnd == .none ? .arrow : currentArrowheadEnd
            props.start = Vec(0, 0)
            props.end = Vec(to.x - from.x, to.y - from.y)
            shape.x += from.x
            shape.y += from.y
            shape.kind = .arrow(props)
        }
        document.update(id) { $0 = shape }
        setSnapGuides([])
        setInteraction(.snapped(id: id, origin: origin, stroke: stroke, anchor: anchor))
        notifyChanged()
    }

    /// Rectangles, ellipses, redactions and the spotlight highlight all create by dragging a box.
    private func beginBoxShape(_ pointer: PointerInfo) {
        markUndo()
        let kind: AnnoShapeKind
        switch tool {
        case .rectangle, .filledRectangle, .ellipse:
            var props = GeoProps()
            props.geo = tool == .ellipse ? .ellipse : .rectangle
            props.fill = tool == .filledRectangle ? .solid : currentGeoFill
            props.swatch = currentSwatch
            props.strokeWidth = pageStrokeWidth(currentStrokeWidth)
            props.dash = currentDash
            props.w = 1
            props.h = 1
            kind = .geo(props)
        case .highlight:
            kind = .highlight(HighlightProps(w: 1, h: 1))
        default:
            var props = RedactionProps()
            props.kind = tool == .blur ? .blur : .pixelate
            props.density = currentRedactionDensity
            props.w = 1
            props.h = 1
            kind = .redaction(props)
        }

        let shape = AnnoShape(x: pointer.pagePoint.x, y: pointer.pagePoint.y, kind: kind)
        document.add(shape)
        setInteraction(.creatingGeo(id: shape.id, origin: pointer.pagePoint))
    }

    private func beginArrow(_ pointer: PointerInfo) {
        markUndo()
        var props = ArrowProps()
        props.swatch = currentSwatch
        props.strokeWidth = pageStrokeWidth(currentStrokeWidth)
        props.isHighlighter = tool == .highlighter ? true : nil
        props.arrowheadStart = tool == .arrow ? currentArrowheadStart : .none
        props.dash = tool == .highlighter ? .solid : currentDash
        props.arrowheadEnd = tool == .arrow ? currentArrowheadEnd : .none
        props.start = Vec(0, 0)
        props.end = Vec(0, 0)
        let shape = AnnoShape(x: pointer.pagePoint.x, y: pointer.pagePoint.y, kind: .arrow(props))
        document.add(shape)
        // If the arrow starts on a shape, bind its start to that shape right away.
        bindTerminal(arrowId: shape.id, terminal: .start, at: pointer.pagePoint, precise: pointer.alt)
        setInteraction(.creatingArrow(id: shape.id))
    }

    /// A numbered callout is placed with a click rather than dragged, and auto-numbers itself.
    func createNumberedCircle(at pagePoint: Vec) {
        markUndo()
        var props = NumberedProps()
        props.swatch = currentSwatch
        props.value = nextNumberedValue
        props.diameter = Swift.max(24, Double(Swift.max(viewport.imageSize.width, viewport.imageSize.height)) * 0.039)
        let shape = AnnoShape(
            x: pagePoint.x - props.diameter / 2,
            y: pagePoint.y - props.diameter / 2,
            kind: .numbered(props)
        )
        document.add(shape)
        selectedIds = [shape.id]
        setInteraction(.idle)
    }

    var nextNumberedValue: Int {
        (document.shapes.compactMap { $0.numberedProps?.value }.max() ?? 0) + 1
    }

    // MARK: - Move

    func pointerMove(_ pointer: PointerInfo) {
        setSnapGuides([])
        // A snap is provisional while the button is down: when the pointer moves clearly on, the
        // stroke comes back and drawing carries on, so a pause at a corner ends nothing. Further
        // than a rest allows, so the nudge of a lifting finger keeps the shape.
        if case .snapped(let id, let origin, var stroke, let anchor) = interaction {
            // Kept with the stroke: an arrow's head can be shorter than the move that brings
            // the stroke back.
            if case var .draw(props) = stroke.kind {
                let local = Vec(pointer.pagePoint.x - origin.x, pointer.pagePoint.y - origin.y,
                                pointer.isPen ? pointer.pressure : 0.5)
                if props.points.last.map({ !Vec.distMin($0, local, 0.5) }) ?? true { props.points.append(local) }
                stroke.kind = .draw(props)
            }
            if Vec.distMin(anchor, pointer.screenPoint, 12) {
                setInteraction(.snapped(id: id, origin: origin, stroke: stroke, anchor: anchor))
                if !Vec.distMin(snapRestPoint, pointer.screenPoint, 4) { armSnapPause(at: pointer.screenPoint) }
                return
            }
            document.update(id) { $0 = stroke }
            setInteraction(.drawing(id: id, origin: origin))
            // Always: the timer armed by a rest inside the ring may have run out already.
            armSnapPause(at: pointer.screenPoint)
        }
        switch interaction {
        case .idle, .snapped:
            return
        case let .drawing(id, origin):
            appendDrawPoint(id: id, origin: origin, pointer: pointer)
            // Held still means within 4 view points of where it last moved to, so a hand's jitter counts.
            if !Vec.distMin(snapRestPoint, pointer.screenPoint, 4) { armSnapPause(at: pointer.screenPoint) }
        case let .creatingGeo(id, origin):
            resizeBoxWhileCreating(id: id, origin: origin, pointer: pointer)
        case let .creatingArrow(id):
            updateArrowEnd(id: id, pointer: pointer)
        case let .creatingMagnifier(id, origin):
            updateMagnifierCreation(id: id, origin: origin, pointer: pointer)
        case let .brushing(origin):
            setBrush(Box.fromPoints([origin, pointer.pagePoint]))
        case let .translating(origin, initial, anchors):
            translate(origin: origin, initial: initial, anchors: anchors, pointer: pointer)
        case let .resizing(handle, bounds, initial):
            resize(handle: handle, bounds: bounds, initial: initial, pointer: pointer)
        case let .rotating(center, startAngle, initial):
            rotate(center: center, startAngle: startAngle, initial: initial, pointer: pointer)
        case let .draggingArrowHandle(id, handle):
            dragArrowHandle(id: id, handle: handle, pointer: pointer)
        case let .draggingTextTail(id):
            dragTextTail(id: id, pointer: pointer)
        case let .draggingMagnifier(id, handle, origin, initial):
            dragMagnifier(id: id, handle: handle, origin: origin, initial: initial, pointer: pointer)
        }
        notifyChanged()
    }

    // MARK: - Up

    func pointerUp(_ pointer: PointerInfo) {
        let selected = selectedIds
        let snapped = if case .snapped = interaction { true } else { false }
        defer { choseSelection = !snapped && selectedIds != selected }
        switch interaction {
        case let .creatingMagnifier(id, _), let .snapped(id, _, _, _):
            selectedIds = [id]
        case let .drawing(id, _):
            document.update(id) { shape in
                if case var .draw(props) = shape.kind {
                    props.isComplete = true
                    // A stroke that returns near its own start closes, so it can be filled.
                    if props.isHighlighter != true, props.points.count > 3,
                       Vec.distMin(props.points[0], props.points[props.points.count - 1], props.strokeWidth * 2) {
                        props.isClosed = true
                    }
                    props.points = FreehandSettings.smoothedPoints(props.points)
                    shape.kind = .draw(props)
                }
            }
            normalizeDrawOrigin(id)
            if let shape = document.shape(id), (shape.drawProps?.points.count ?? 0) < 2 {
                document.delete([id])
            } else {
                selectedIds = [id]
            }

        case let .creatingGeo(id, _):
            // A click without a drag gets a sensibly sized shape rather than a degenerate one.
            if let shape = document.shape(id), let size = boxSize(of: shape), size.width <= 2, size.height <= 2 {
                let fallback = Swift.max(48, Double(Swift.max(viewport.imageSize.width, viewport.imageSize.height)) * 0.08)
                setBoxSize(id, width: fallback, height: fallback)
            }
            selectedIds = [id]

        case let .creatingArrow(id):
            if let shape = document.shape(id), let props = shape.arrowProps,
               Vec.distMin(props.start, props.end, 4) {
                // Too short to be an arrow.
                document.delete([id])
            } else if document.shape(id)?.arrowProps?.isHighlighter == true {
                // Leave a newly drawn highlighter band unselected so its endpoint handles don't
                // intercept the next row; Select still picks and edits it.
                selectedIds.removeAll()
            } else {
                selectedIds = [id]
            }

        case let .draggingTextTail(id):
            // Dropped back on the box: no tail.
            document.update(id) { shape in
                if case var .numbered(props) = shape.kind, props.tail != nil, props.tailPath == nil {
                    props.tail = nil
                    shape.kind = .numbered(props)
                }
                guard case var .text(props) = shape.kind, props.tail != nil, TextMeasure.tailPath(props) == nil else { return }
                props.tail = nil
                shape.kind = .text(props)
            }

        case let .brushing(origin):
            let box = Box.fromPoints([origin, pointer.pagePoint])
            let hits = shapes(in: box).map { $0.id }
            if pointer.shift {
                selectedIds.formUnion(hits)
            } else {
                selectedIds = Set(hits)
            }

        default:
            break
        }

        setInteraction(.idle)
        setBrush(nil)
        setHintedBinding(nil)
        notifyChanged()
    }

    // MARK: - Drawing

    private func appendDrawPoint(id: AnnoShapeID, origin: Vec, pointer: PointerInfo) {
        let point = snapPoint(pointer.pagePoint, excluding: [id], pointer: pointer)
        document.update(id) { shape in
            guard case var .draw(props) = shape.kind else { return }
            let local = Vec(
                point.x - origin.x,
                point.y - origin.y,
                pointer.isPen ? pointer.pressure : 0.5
            )
            // Skip points that land on top of the previous one; they add nothing and cost a full
            // re-run of the stroke pipeline.
            if let last = props.points.last, Vec.distMin(last, local, 0.5) { return }
            props.points.append(local)
            shape.kind = .draw(props)
        }
        if let shape = document.shape(id), let end = shape.drawProps?.points.last {
            retainSnapGuides(alignedWith: AnnoSnapping.anchors(shape.pageTransform.applyToPoint(end)))
        }
    }

    /// Move a draw shape's origin to its first point's page position, so its local points start at
    /// (0, 0) and its bounds behave.
    private func normalizeDrawOrigin(_ id: AnnoShapeID) {
        document.update(id) { shape in
            guard case var .draw(props) = shape.kind, let first = props.points.first else { return }
            guard first.x != 0 || first.y != 0 else { return }
            let dx = first.x
            let dy = first.y
            props.points = props.points.map { Vec($0.x - dx, $0.y - dy, $0.z) }
            shape.x += dx
            shape.y += dy
            shape.kind = .draw(props)
        }
    }

    // MARK: - Box creation

    private func boxSize(of shape: AnnoShape) -> CGSize? {
        switch shape.kind {
        case let .geo(p): CGSize(width: p.w, height: p.h)
        case let .redaction(p): CGSize(width: p.w, height: p.h)
        case let .highlight(p): CGSize(width: p.w, height: p.h)
        default: nil
        }
    }

    private func setBoxSize(_ id: AnnoShapeID, width: Double, height: Double) {
        document.update(id) { shape in
            switch shape.kind {
            case var .geo(p):
                p.w = Swift.max(1, width)
                p.h = Swift.max(1, height)
                shape.kind = .geo(p)
            case var .redaction(p):
                p.w = Swift.max(1, width)
                p.h = Swift.max(1, height)
                shape.kind = .redaction(p)
            case var .highlight(p):
                p.w = Swift.max(1, width)
                p.h = Swift.max(1, height)
                shape.kind = .highlight(p)
            default:
                break
            }
        }
    }

    private func resizeBoxWhileCreating(id: AnnoShapeID, origin: Vec, pointer: PointerInfo) {
        var point = pointer.pagePoint
        if pointer.shift {
            // Constrain to a square, growing away from the origin corner.
            let side = Swift.max(abs(point.x - origin.x), abs(point.y - origin.y))
            point = Vec(origin.x + (point.x < origin.x ? -side : side),
                        origin.y + (point.y < origin.y ? -side : side))
        }
        point = snapPoint(point, excluding: [id], pointer: pointer,
                          direction: pointer.shift ? Vec.sub(point, origin) : nil)
        let box = Box.fromPoints([origin, point])
        document.update(id) { shape in
            shape.x = box.x
            shape.y = box.y
        }
        setBoxSize(id, width: box.w, height: box.h)
        if let shape = document.shape(id) { retainSnapGuides(alignedWith: snapAnchors(for: [shape])) }
    }

    // MARK: - Arrow creation

    private func updateArrowEnd(id: AnnoShapeID, pointer: PointerInfo) {
        guard let shape = document.shape(id), let props = shape.arrowProps else { return }
        var local = document.pointInShapeSpace(shape, pointer.pagePoint)
        if props.isHighlighter == true {
            local = highlighterPoint(from: props.start, to: local)
        } else if pointer.shift {
            local = axisSnapped(from: props.start, to: local)
        }
        let point = shape.pageTransform.applyToPoint(local)
        let start = shape.pageTransform.applyToPoint(props.start)
        let snapped = snapPoint(point, excluding: [id], pointer: pointer,
                                direction: pointer.shift || props.isHighlighter == true ? Vec.sub(point, start) : nil)
        local = document.pointInShapeSpace(shape, snapped)
        document.update(id) { shape in
            guard case var .arrow(props) = shape.kind else { return }
            props.end = local
            shape.kind = .arrow(props)
        }
        bindTerminal(arrowId: id, terminal: .end, at: snapped, precise: pointer.alt)
        if let info = document.arrowInfo(id) {
            retainSnapGuides(alignedWith: AnnoSnapping.anchors(shape.pageTransform.applyToPoint(info.end.point)))
        }
    }

    private func highlighterPoint(from anchor: Vec, to point: Vec) -> Vec {
        abs(point.x - anchor.x) >= abs(point.y - anchor.y)
            ? Vec(point.x, anchor.y) : Vec(anchor.x, point.y)
    }

    /// Snap to the nearest 15° from the anchor, the way holding shift on a line should behave.
    private func axisSnapped(from anchor: Vec, to point: Vec) -> Vec {
        let delta = Vec.sub(point, anchor)
        guard delta.len > 0 else { return point }
        let step = PI / 12
        let angle = (atan2(delta.y, delta.x) / step).rounded() * step
        return Vec.add(anchor, Vec.fromAngle(angle, delta.len))
    }

    /// Pasted pictures are drawn on, so an arrow ends where it's released on one (sd-zt9e).
    static func canBind(_ arrow: AnnoShape, to target: AnnoShape) -> Bool {
        arrow.isArrow && arrow.arrowProps?.isHighlighter != true
            && arrow.id != target.id && !target.isArrow && !target.isHighlight && !target.isRedaction
            && target.imageProps == nil
    }

    /// Bind an arrow terminal to whatever shape is under the pointer, or clear the binding.
    private func bindTerminal(arrowId: AnnoShapeID, terminal: ArrowTerminal, at pagePoint: Vec, precise: Bool) {
        guard let arrow = document.shape(arrowId), arrow.arrowProps?.isHighlighter != true else { return }
        // Arrows don't bind to arrows, to themselves, or to the tools that aren't really objects.
        let target = document.shapes.reversed().first { shape in
            guard Self.canBind(arrow, to: shape) else { return false }
            let local = document.pointInShapeSpace(shape, pagePoint)
            return document.geometry(shape).hitTestPoint(
                local,
                margin: Swift.max(4, pageDistance(forScreen: 8)),
                hitInside: true
            )
        }

        guard let target else {
            document.removeBinding(arrowId: arrowId, terminal: terminal)
            setHintedBinding(nil)
            return
        }

        let localPoint = document.pointInShapeSpace(target, pagePoint)
        let bounds = document.geometry(target).bounds
        let normalizedAnchor = Vec(
            bounds.w == 0 ? 0.5 : (localPoint.x - bounds.x) / bounds.w,
            bounds.h == 0 ? 0.5 : (localPoint.y - bounds.y) / bounds.h
        )

        document.setBinding(ArrowBinding(
            arrowId: arrowId,
            toId: target.id,
            terminal: terminal,
            normalizedAnchor: normalizedAnchor,
            // Holding alt pins the arrow to the exact point rather than the shape's center.
            isPrecise: precise,
            isExact: false
        ))
        setHintedBinding(target.id)
    }

    // MARK: - Translate

    private func translate(origin: Vec, initial: [AnnoShapeID: Vec], anchors: [AnnoSnapAnchor], pointer: PointerInfo) {
        var dx = pointer.pagePoint.x - origin.x
        var dy = pointer.pagePoint.y - origin.y
        if pointer.shift {
            // Lock to whichever axis has moved further.
            if abs(dx) > abs(dy) { dy = 0 } else { dx = 0 }
        }
        let result = snapMovement(moving: anchors, excluding: Set(initial.keys), delta: Vec(dx, dy),
                                  pointer: pointer, direction: pointer.shift ? Vec(dx, dy) : nil)
        setSnapGuides(result.guides)
        for (id, start) in initial {
            document.update(id) { shape in
                shape.x = start.x + result.delta.x
                shape.y = start.y + result.delta.y
            }
        }
        retainSnapGuides(alignedWith: snapAnchors(for: document.shapes.filter { initial[$0.id] != nil }))
    }

    // MARK: - Resize

    /// Scale the selection about the handle's opposite corner. Work happens in the selection's own
    /// space, so a rotated single shape resizes along its own axes.
    private func resize(
        handle: AnnoSelectionHandle,
        bounds: AnnoSelectionBounds,
        initial: AnnoDocument.Snapshot,
        pointer: PointerInfo
    ) {
        guard let anchorNormalized = handle.anchor else { return }
        document.restore(initial)

        let pointerInSelection = bounds.transform.inverse.applyToPoint(pointer.pagePoint)
        let anchor = Vec(
            bounds.box.x + bounds.box.w * anchorNormalized.x,
            bounds.box.y + bounds.box.h * anchorNormalized.y
        )

        var scaleX = 1.0
        var scaleY = 1.0
        if handle.scalesX, bounds.box.w != 0 {
            let origin = bounds.box.x + bounds.box.w * (anchorNormalized.x > 0.5 ? 0 : 1)
            if origin != anchor.x { scaleX = (pointerInSelection.x - anchor.x) / (origin - anchor.x) }
        }
        if handle.scalesY, bounds.box.h != 0 {
            let origin = bounds.box.y + bounds.box.h * (anchorNormalized.y > 0.5 ? 0 : 1)
            if origin != anchor.y { scaleY = (pointerInSelection.y - anchor.y) / (origin - anchor.y) }
        }

        // A lone pasted picture keeps its aspect ratio on a corner unless Shift is held; every
        // other shape keeps it only with Shift (sd-eec).
        let locksAspect = handle.isCorner
            && pointer.shift != (selectedShapes.count == 1 && selectedShapes[0].imageProps != nil)
        if locksAspect {
            // Preserve the aspect ratio from the larger of the two scales.
            let s = abs(scaleX) > abs(scaleY) ? abs(scaleX) : abs(scaleY)
            scaleX = s * (scaleX < 0 ? -1 : 1)
            scaleY = s * (scaleY < 0 ? -1 : 1)
        }

        let originalHandle = Vec(bounds.box.x + bounds.box.w * (1 - anchorNormalized.x),
                                 bounds.box.y + bounds.box.h * (1 - anchorNormalized.y))
        let uniformlySized = selectedShapes.count == 1
            && (selectedShapes[0].numberedProps != nil || (selectedShapes[0].isText && handle.scalesY))
        func applyResize() {
            // Don't let a shape collapse to nothing; flipping is fine, zero isn't.
            if abs(scaleX) < 0.01 { scaleX = scaleX < 0 ? -0.01 : 0.01 }
            if abs(scaleY) < 0.01 { scaleY = scaleY < 0 ? -0.01 : 0.01 }
            document.restore(initial)
            for id in selectedIds {
                applyScale(to: id, scaleX: scaleX, scaleY: scaleY,
                           anchor: anchor, selectionTransform: bounds.transform,
                           isWidthOnly: !handle.scalesY)
            }
        }
        // Text and callouts scale uniformly, so snap their painted handle rather than the pointer's box.
        applyResize()
        guard let resized = selectionBounds else { return }
        let currentHandle = resized.pagePoint(Vec(1 - anchorNormalized.x, 1 - anchorNormalized.y))
        var uniformDerivative: Vec?
        if uniformlySized {
            let sx = scaleX < 0 ? -1.0 : 1.0, sy = scaleY < 0 ? -1.0 : 1.0
            let dx = handle.scalesX ? Vec(-anchor.x * sx + originalHandle.x / 2, originalHandle.y / 2) : .zero
            let dy = handle.scalesY ? Vec(originalHandle.x / 2, -anchor.y * sy + originalHandle.y / 2) : .zero
            let local = Vec.add(dx, dy)
            uniformDerivative = Vec(bounds.transform.a * local.x + bounds.transform.c * local.y,
                                    bounds.transform.b * local.x + bounds.transform.d * local.y)
        }
        let direction: Vec?
        if let uniformDerivative {
            direction = uniformDerivative
        } else if locksAspect {
            direction = Vec.sub(currentHandle, bounds.transform.applyToPoint(anchor))
        } else if !handle.scalesY {
            direction = Vec(bounds.transform.a, bounds.transform.b)
        } else if !handle.scalesX {
            direction = Vec(bounds.transform.c, bounds.transform.d)
        } else {
            direction = nil
        }
        let snappedPoint = snapPoint(currentHandle, excluding: selectedIds, pointer: pointer, direction: direction)
        let offset = Vec.sub(snappedPoint, currentHandle)
        if let derivative = uniformDerivative, derivative.len2 > 0 {
            let change = (offset.x * derivative.x + offset.y * derivative.y) / derivative.len2
            if handle.scalesX { scaleX += change * (scaleX < 0 ? -1 : 1) }
            if handle.scalesY { scaleY += change * (scaleY < 0 ? -1 : 1) }
        } else {
            let inverse = bounds.transform.inverse
            let correction = Vec(inverse.a * offset.x + inverse.c * offset.y,
                                 inverse.b * offset.x + inverse.d * offset.y)
            if handle.scalesX, originalHandle.x != anchor.x {
                scaleX += correction.x / (originalHandle.x - anchor.x)
            }
            if handle.scalesY, originalHandle.y != anchor.y {
                scaleY += correction.y / (originalHandle.y - anchor.y)
            }
        }
        if offset != .zero { applyResize() }
        if uniformlySized, let id = selectedIds.first, let size = document.shape(id)?.textProps?.fontSize, size > 0 {
            // A label's size comes from its handles: settle on another label's size or a whole point.
            // ⌘ turns it off with the rest of snapping; an edge snap outranks the whole point.
            let others = pointer.command ? [] : document.shapes.compactMap { $0.id == id ? nil : $0.textProps?.fontSize }
            let settled = TextSizeSnapping.settle(size, others: others, toWholePoint: !pointer.command && offset == .zero)
            if settled.size != size {
                scaleX *= settled.size / size
                scaleY *= settled.size / size
                applyResize()
                // Exactly the settled size, not the product's rounding error.
                document.update(id) { shape in
                    guard case var .text(props) = shape.kind, abs(props.fontSize - settled.size) < 0.01 else { return }
                    props.fontSize = settled.size
                    shape.kind = .text(props)
                }
            }
            let landed = document.shape(id)?.textProps?.fontSize ?? settled.size
            setTextSizeReadout(TextSizeReadout(pointSize: landed, matchesAnotherLabel: settled.matched && landed == settled.size,
                                               screenPoint: pointer.screenPoint))
        }
        if let actual = selectionBounds {
            retainSnapGuides(alignedWith: AnnoSnapping.anchors(actual.pagePoint(Vec(1 - anchorNormalized.x, 1 - anchorNormalized.y))))
        }
    }

    /// Scale one shape about `anchor`, expressed in the selection's space.
    private func applyScale(
        to id: AnnoShapeID,
        scaleX: Double,
        scaleY: Double,
        anchor: Vec,
        selectionTransform: Mat,
        isWidthOnly: Bool
    ) {
        guard let shape = document.shape(id) else { return }
        let toSelection = Mat.multiply(selectionTransform.inverse, shape.pageTransform)
        let originInSelection = toSelection.applyToPoint(Vec(0, 0))
        let scaledOrigin = Vec(
            anchor.x + (originInSelection.x - anchor.x) * scaleX,
            anchor.y + (originInSelection.y - anchor.y) * scaleY
        )
        let newPageOrigin = selectionTransform.applyToPoint(scaledOrigin)

        // The shape's own axes, expressed in selection space, tell us how much of each scale
        // factor lands on its width and height.
        let relativeRotation = toSelection.rotation
        let cosr = abs(cos(relativeRotation))
        let sinr = abs(sin(relativeRotation))
        let sx = scaleX * cosr + scaleY * sinr
        let sy = scaleY * cosr + scaleX * sinr

        document.update(id) { shape in
            shape.x = newPageOrigin.x
            shape.y = newPageOrigin.y
            switch shape.kind {
            case var .geo(props):
                props.w = Swift.max(1, abs(props.w * sx))
                props.h = Swift.max(1, abs(props.h * sy))
                shape.kind = .geo(props)
            case var .redaction(props):
                props.w = Swift.max(1, abs(props.w * sx))
                props.h = Swift.max(1, abs(props.h * sy))
                shape.kind = .redaction(props)
            case var .highlight(props):
                props.w = Swift.max(1, abs(props.w * sx))
                props.h = Swift.max(1, abs(props.h * sy))
                shape.kind = .highlight(props)
            case var .image(props):
                props.w = Swift.max(1, abs(props.w * sx))
                props.h = Swift.max(1, abs(props.h * sy))
                shape.kind = .image(props)
            case var .numbered(props):
                // A callout stays a circle, so it takes the average of the two scales.
                props.diameter = Swift.max(8, abs(props.diameter * (abs(sx) + abs(sy)) / 2))
                shape.kind = .numbered(props)
            case var .magnifier(props):
                props.ring = Vec(props.ring.x * sx, props.ring.y * sy)
                props.loupe = Vec(props.loupe.x * sx, props.loupe.y * sy)
                let uniform = (abs(sx) + abs(sy)) / 2
                props.ringSize = Swift.max(8, props.ringSize * uniform)
                props.loupeSize = Swift.max(8, props.loupeSize * uniform)
                shape.kind = .magnifier(props)
            case var .draw(props):
                props.points = props.points.map { Vec($0.x * sx, $0.y * sy, $0.z) }
                shape.kind = .draw(props)
            case .arrow where shape.isMeasurement:
                // Resizing a group moves a measurement but keeps its length, so its label stays true.
                break
            case var .arrow(props):
                props.start = Vec(props.start.x * sx, props.start.y * sy)
                props.end = Vec(props.end.x * sx, props.end.y * sy)
                props.bend *= (abs(sx) + abs(sy)) / 2
                shape.kind = .arrow(props)
            case var .text(props):
                if isWidthOnly {
                    // A side handle sets the width text wraps into, rather than scaling the type.
                    let width = props.autoSize ? Double(TextMeasure.measure(props).width) : props.w
                    props.w = Swift.max(TextMeasure.minWidth, abs(width * sx))
                    props.autoSize = false
                    props.tail = props.tail.map { Vec($0.x * abs(sx), $0.y) }
                } else {
                    // Corners scale the type itself, uniformly - text can't stretch on one axis.
                    let uniform = (abs(sx) + abs(sy)) / 2
                    props.fontSize = Swift.max(4, props.fontSize * uniform)
                    if !props.autoSize {
                        props.w = Swift.max(TextMeasure.minWidth, props.w * uniform)
                    }
                    props.tail = props.tail.map { Vec($0.x * uniform, $0.y * uniform) }
                }
                shape.kind = .text(props)
            }
        }
    }

    // MARK: - Rotate

    private func rotate(center: Vec, startAngle: Double, initial: AnnoDocument.Snapshot, pointer: PointerInfo) {
        document.restore(initial)
        var delta = Vec.angle(center, pointer.pagePoint) - startAngle
        if pointer.shift {
            // Snap to 15° increments.
            delta = (delta / (PI / 12)).rounded() * (PI / 12)
        }
        for id in selectedIds {
            document.update(id) { shape in
                let rotated = Vec.rotWith(Vec(shape.x, shape.y), center, delta)
                shape.x = rotated.x
                shape.y = rotated.y
                shape.rotation += delta
            }
        }
    }

    // MARK: - Text tail

    /// The tip follows the pointer, unsnapped, so it points at whatever is under it (sd-cxui).
    private func dragTextTail(id: AnnoShapeID, pointer: PointerInfo) {
        guard let shape = document.shape(id) else { return }
        let tip = document.pointInShapeSpace(shape, pointer.pagePoint)
        document.update(id) { shape in
            switch shape.kind {
            case var .text(props):
                props.tail = tip
                shape.kind = .text(props)
            case var .numbered(props):
                props.tail = props.tailTip(toward: tip)
                shape.kind = .numbered(props)
            default: break
            }
        }
    }

    // MARK: - Arrow handles

    private func dragArrowHandle(id: AnnoShapeID, handle: AnnoSelectionHandle, pointer: PointerInfo) {
        guard let shape = document.shape(id) else { return }
        var point = pointer.pagePoint
        if let props = shape.arrowProps, props.isHighlighter == true {
            let anchor = handle == .arrowStart ? props.end : props.start
            let local = highlighterPoint(from: anchor, to: document.pointInShapeSpace(shape, point))
            point = shape.pageTransform.applyToPoint(local)
            point = snapPoint(point, excluding: [id], pointer: pointer,
                              direction: Vec.sub(point, shape.pageTransform.applyToPoint(anchor)))
        } else if handle != .arrowMiddle {
            point = snapPoint(point, excluding: [id], pointer: pointer)
        }
        let local = document.pointInShapeSpace(shape, point)

        switch handle {
        case .arrowStart:
            document.update(id) { shape in
                guard case var .arrow(p) = shape.kind else { return }
                p.start = local
                shape.kind = .arrow(p)
            }
            bindTerminal(arrowId: id, terminal: .start, at: point, precise: pointer.alt)
        case .arrowEnd:
            document.update(id) { shape in
                guard case var .arrow(p) = shape.kind else { return }
                p.end = local
                shape.kind = .arrow(p)
            }
            bindTerminal(arrowId: id, terminal: .end, at: point, precise: pointer.alt)
        case .arrowMiddle:
            // Bend is the signed distance from the straight line between the terminals to where the
            // middle handle has been dragged.
            let bindings = document.arrowBindings(id)
            let terminals = ArrowShared.terminalsInArrowSpace(document, shape, bindings)
            let mid = Vec.med(terminals.start, terminals.end)
            let delta = Vec.sub(terminals.end, terminals.start)
            guard delta.len > 0 else { return }
            let perpendicular = delta.uni.per
            var bend = -Vec.sub(local, mid).x * perpendicular.x - Vec.sub(local, mid).y * perpendicular.y
            // Snap back to straight near zero.
            if abs(bend) < ArrowConstants.minArrowBend / 2 { bend = 0 }
            document.update(id) { shape in
                guard case var .arrow(p) = shape.kind else { return }
                p.bend = bend
                shape.kind = .arrow(p)
            }
        default:
            break
        }
        if let info = document.arrowInfo(id) {
            let tip = handle == .arrowStart ? info.start.point : info.end.point
            retainSnapGuides(alignedWith: AnnoSnapping.anchors(shape.pageTransform.applyToPoint(tip)))
        }
    }
}

// MARK: - Text

extension AnnoEditor {
    /// Create an empty text shape at a page point and start typing into it.
    ///
    /// The shape is placed so the click lands on the vertical middle of the first line, and
    /// horizontally according to the alignment - which is the anchor `updateEditingText` then keeps
    /// fixed as the text grows.
    func createText(at pagePoint: Vec) {
        markUndo()
        var props = TextProps()
        props.swatch = currentSwatch
        props.fontSize = currentTextFontSize
        props.fontFamily = currentFontFamily
        props.fontFace = currentFontFace
        props.isBold = currentTextIsBold
        props.isItalic = currentTextIsItalic
        props.isUnderline = currentTextIsUnderline
        props.align = currentTextAlign
        props.boxStyle = currentTextBoxStyle
        props.halo = currentTextHalo ? true : nil

        let size = TextMeasure.measure(props)
        let x: Double
        switch props.align {
        case .start: x = pagePoint.x
        case .middle: x = pagePoint.x - Double(size.width) / 2
        case .end: x = pagePoint.x - Double(size.width)
        }
        let shape = AnnoShape(x: x, y: pagePoint.y - Double(size.height) / 2, kind: .text(props))
        document.add(shape)
        selectedIds = [shape.id]
        startEditingText(shape.id)
    }

    func startEditingText(_ id: AnnoShapeID, caretAt pagePoint: Vec? = nil) {
        guard let shape = document.shape(id), shape.isText else { return }
        textCaretPagePoint = pagePoint
        editingTextId = id
        selectedIds = [id]
        onEditingTextChanged?(id)
        notifyChanged()
    }

    /// Finish editing. An empty text shape is thrown away.
    func stopEditingText() {
        guard let id = editingTextId else { return }
        editingTextId = nil
        textCaretPagePoint = nil
        if let shape = document.shape(id), let props = shape.textProps,
           props.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            document.delete([id])
            selectedIds.remove(id)
        }
        onTextEditingCommitted?()
        onEditingTextChanged?(nil)
        notifyChanged()
    }

    /// Apply typed text and move the shape so its alignment anchor stays put.
    ///
    /// Centred text grows evenly to both sides, end-aligned text grows leftwards, and start-aligned
    /// text grows rightwards and downwards.
    func updateEditingText(_ id: AnnoShapeID, to text: String) {
        guard let shape = document.shape(id), let props = shape.textProps, props.text != text else { return }

        let before = TextMeasure.measure(props)
        var next = props
        next.text = text
        let after = TextMeasure.measure(next)

        let widthDelta = Double(after.width - before.width)
        let delta: Vec?
        switch props.align {
        case .middle: delta = Vec(widthDelta / 2, 0)
        case .end: delta = Vec(widthDelta, 0)
        case .start: delta = nil
        }
        // The shape moves left by the delta; the tip moves right by it, so it stays where it points.
        if let delta, let tip = next.tail { next.tail = Vec.add(tip, delta) }

        document.update(id) { shape in
            if let delta {
                // The shift happens in the shape's own frame, so rotated text still grows the
                // right way.
                let rotated = Vec.rot(delta, shape.rotation)
                shape.x -= rotated.x
                shape.y -= rotated.y
            }
            shape.kind = .text(next)
        }
        notifyChanged()
    }
}

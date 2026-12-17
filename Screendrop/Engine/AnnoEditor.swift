import AppKit
import Foundation

/// The annotation editor: the document, the selection, the current tool and the in-flight
/// interaction. Ported from the drawing-app's `Editor/Editor.swift`.
///
/// Page space is the screenshot's own pixel space. The canvas hands the editor a `viewport`
/// describing where the image sits on screen and at what scale, and every screen/page conversion
/// goes through that - so panning, zooming and the background layout stay owned by the existing
/// Screendrop chrome while the engine stays a pure model.

/// Which part of the selection the pointer grabbed.
enum AnnoSelectionHandle: Equatable {
    case topLeft, top, topRight, right, bottomRight, bottom, bottomLeft, left
    case rotate(corner: Int)
    /// An arrow's own handles.
    case arrowStart, arrowMiddle, arrowEnd
    /// A boxed label's speech-bubble tail: its tip, or the pull handle that draws one (sd-cxui).
    case textTail
    case magnifierRing, magnifierLoupe, magnifierRingResize, magnifierLoupeResize

    var isCorner: Bool {
        switch self {
        case .topLeft, .topRight, .bottomRight, .bottomLeft: true
        default: false
        }
    }

    /// The point of the selection box that stays put while this handle is dragged, in 0...1.
    var anchor: Vec? {
        switch self {
        case .topLeft: Vec(1, 1)
        case .top: Vec(0.5, 1)
        case .topRight: Vec(0, 1)
        case .right: Vec(0, 0.5)
        case .bottomRight: Vec(0, 0)
        case .bottom: Vec(0.5, 0)
        case .bottomLeft: Vec(1, 0)
        case .left: Vec(1, 0.5)
        default: nil
        }
    }

    /// Which axes this handle scales.
    var scalesX: Bool {
        switch self {
        case .top, .bottom: false
        case .topLeft, .topRight, .bottomRight, .bottomLeft, .left, .right: true
        default: false
        }
    }

    var scalesY: Bool {
        switch self {
        case .left, .right: false
        case .topLeft, .topRight, .bottomRight, .bottomLeft, .top, .bottom: true
        default: false
        }
    }
}

/// The selection's frame: a box in some space, plus the transform from that space to the page.
/// For a single shape that's the shape's own space, so a rotated shape gets a rotated frame.
struct AnnoSelectionBounds {
    var box: Box
    var transform: Mat

    var pageCorners: [Vec] { transform.applyToPoints(box.corners) }
    var pageCenter: Vec { transform.applyToPoint(box.center) }

    func pagePoint(_ normalized: Vec) -> Vec {
        transform.applyToPoint(Vec(box.x + box.w * normalized.x, box.y + box.h * normalized.y))
    }
}

/// The interaction state machine. Each case holds what the drag needs to keep going.
enum AnnoInteraction {
    case idle
    case drawing(id: AnnoShapeID, origin: Vec)
    /// A held stroke that has turned into its shape. Releasing keeps it; moving on brings the
    /// stroke back.
    case snapped(id: AnnoShapeID, origin: Vec, stroke: AnnoShape, anchor: Vec)
    case creatingGeo(id: AnnoShapeID, origin: Vec)
    case creatingArrow(id: AnnoShapeID)
    case creatingMagnifier(id: AnnoShapeID, origin: Vec)
    case brushing(origin: Vec)
    case translating(origin: Vec, initial: [AnnoShapeID: Vec], anchors: [AnnoSnapAnchor])
    case resizing(handle: AnnoSelectionHandle, bounds: AnnoSelectionBounds, initial: AnnoDocument.Snapshot)
    case rotating(center: Vec, startAngle: Double, initial: AnnoDocument.Snapshot)
    case draggingArrowHandle(id: AnnoShapeID, handle: AnnoSelectionHandle)
    case draggingTextTail(id: AnnoShapeID)
    case draggingMagnifier(id: AnnoShapeID, handle: AnnoSelectionHandle, origin: Vec, initial: MagnifierProps)
}

/// What the canvas view knows about a pointer event.
struct PointerInfo {
    var screenPoint: Vec
    var pagePoint: Vec
    var pressure: Double = 0.5
    var isPen = false
    var shift = false
    var alt = false
    var command = false
    /// 1 for an ordinary press. The canvas copies this from the mouse event; the
    /// Any tool treats 2 or more on a text shape as "edit", not "drag".
    var clickCount = 1
}

/// Where the page sits on screen.
struct AnnoViewport {
    /// The image's frame in view coordinates.
    var imageFrame: CGRect = .zero
    /// The image's size in pixels - the extent of page space.
    var imageSize: CGSize = .zero

    /// View points per page unit.
    var scale: Double {
        guard imageSize.width > 0, imageFrame.width > 0 else { return 1 }
        return Double(imageFrame.width / imageSize.width)
    }
}

@MainActor
final class AnnoEditor {
    private(set) var document = AnnoDocument()
    /// Pasted pictures' pixels by asset ID (sd-eec). Outside the document and its snapshots, so
    /// undo and history move only the shapes that point here; an undone paste's pixels stay
    /// for redo, and a save writes only the ones a shape still uses.
    var imageAssets: [String: AnnoImageAsset] = [:]
    var images: [String: CGImage] { imageAssets.mapValues(\.image) }
    var selectedIds: Set<AnnoShapeID> = []
    var viewport = AnnoViewport()
    var annotationPasteRun: (board: String, change: Int, count: Int)?

    var tool: AnnotationTool = .rectangle {
        didSet {
            guard tool != oldValue else { return }
            stopEditingText()
            if tool != .select { selectedIds.removeAll() }
        }
    }

    /// The styles applied to newly created shapes.
    var currentSwatch: AnnotationSwatch = .red
    /// Stroke width as the inspector's slider value; converted to page units on creation.
    var currentStrokeWidth: Double = 4
    var currentMagnifierZoom: Double = 3
    var currentMagnifierShape: MagnifierShape = .roundedSquare
    var currentGeoFill: AnnoFillStyle = .none
    var currentDash: DashStyle = .solid
    var currentRedactionDensity: Double = 0.55
    var currentTextFontSize: Double = 48
    var currentFontFamily: AnnoFontFamily = .pro
    var currentFontFace: String?
    var currentTextIsBold = true
    var currentTextIsItalic = false
    var currentTextIsUnderline = false
    var currentTextAlign: TextAlign = .start
    var currentTextBoxStyle: TextBoxStyle = .plain
    /// New plain text gets a halo unless it was turned off (Fable #10).
    var currentTextHalo = true
    var currentArrowheadStart: Arrowhead = .none
    var currentArrowheadEnd: Arrowhead = .arrow

    /// The text shape currently being typed into. The canvas puts a text view over it and skips
    /// drawing it, so the two don't double up.
    var editingTextId: AnnoShapeID?
    /// Page point of the double-click that opened the caret. The overlay consumes it once, when
    /// the text view is built. Nil means "put the caret at the end", which is what a new text
    /// shape does.
    var textCaretPagePoint: Vec?
    var onTextReplacementBoundary: (() -> Void)?
    var onTextEditingCommitted: (() -> Void)?
    var onEditingTextChanged: ((AnnoShapeID?) -> Void)?

    private(set) var interaction: AnnoInteraction = .idle
    /// Whether the last press or release chose a different selection. A snapped stroke selecting
    /// its own shape is not a choice.
    var choseSelection = false
    /// How long the pointer rests before a Freehand stroke snaps; tests shorten it.
    var snapPause: Duration = .milliseconds(500)
    var snapTask: Task<Void, Never>?
    var snapRestPoint = Vec(0, 0)
    /// The brush rectangle while box-selecting, in page space.
    private(set) var brush: Box?
    /// The shape an arrow terminal would bind to if the pointer were released now.
    private(set) var hintedBindingId: AnnoShapeID?
    private(set) var hoveredShapeId: AnnoShapeID?
    private(set) var snapGuides: [AnnoSnapGuide] = []
    /// While a corner drag sizes a lone label, its size for the badge beside the handle.
    private(set) var textSizeReadout: TextSizeReadout?

    private var undoStack: [AnnoDocument.Snapshot] = []
    /// Bumped by every undo mark, undo and redo, so a caller can tell
    /// whether anything else touched the history since its own mark.
    private(set) var historyRevision = 0
    private var redoStack: [AnnoDocument.Snapshot] = []

    /// Called after every change, for the canvas to redraw itself.
    var onChange: (() -> Void)?

    func notifyChanged() { onChange?() }

    func setInteraction(_ interaction: AnnoInteraction) {
        self.interaction = interaction
        switch interaction {
        case .drawing, .snapped: break
        default: snapTask?.cancel()
        }
        if case .idle = interaction {
            snapGuides = []
            textSizeReadout = nil
        }
    }
    func setSnapGuides(_ guides: [AnnoSnapGuide]) { snapGuides = guides }
    func setTextSizeReadout(_ readout: TextSizeReadout?) { textSizeReadout = readout }
    func setBrush(_ brush: Box?) { self.brush = brush }
    func setHintedBinding(_ id: AnnoShapeID?) { hintedBindingId = id }

    func setHoveredShape(_ id: AnnoShapeID?) {
        guard hoveredShapeId != id else { return }
        hoveredShapeId = id
        notifyChanged()
    }

    // MARK: - Camera

    func pageToScreen(_ p: Vec) -> Vec {
        let s = viewport.scale
        return Vec(
            Double(viewport.imageFrame.minX) + p.x * s,
            Double(viewport.imageFrame.minY) + p.y * s
        )
    }

    func screenToPage(_ p: Vec) -> Vec {
        let s = viewport.scale
        guard s != 0 else { return p }
        return Vec(
            (p.x - Double(viewport.imageFrame.minX)) / s,
            (p.y - Double(viewport.imageFrame.minY)) / s
        )
    }

    /// A screen-space distance expressed in page units, so hit margins and handle sizes stay a
    /// constant number of points no matter how far the canvas is zoomed.
    func pageDistance(forScreen distance: Double) -> Double {
        let s = viewport.scale
        return s == 0 ? distance : distance / s
    }

    // MARK: - Document access

    func replaceDocument(shapes: [AnnoShape], bindings: [ArrowBinding] = []) {
        document.restore(AnnoDocument.Snapshot(shapes: shapes, bindings: bindings))
        selectedIds.removeAll()
        editingTextId = nil
        interaction = .idle
        hoveredShapeId = nil
        snapGuides = []
        undoStack.removeAll()
        redoStack.removeAll()
        notifyChanged()
    }

    var shapes: [AnnoShape] { document.shapes }

    // MARK: - Pasted pictures

    /// Adds a pasted picture as one undo step, selected and with Select armed, so it can be
    /// dragged out at once (sd-eec).
    @discardableResult
    func insertImage(_ asset: AnnoImageAsset, assetID: String = UUID().uuidString) -> AnnoShapeID {
        imageAssets[assetID] = asset
        let rect = Self.pastedImageRect(
            pixelSize: CGSize(width: asset.image.width, height: asset.image.height),
            pageSize: viewport.imageSize
        )
        markUndo()
        let shape = AnnoShape(x: rect.minX, y: rect.minY,
                              kind: .image(ImageProps(assetID: assetID, w: rect.width, h: rect.height)))
        document.add(shape)
        tool = .select
        selectedIds = [shape.id]
        notifyChanged()
        return shape.id
    }

    /// Drops the shapes and the pasted pictures' pixels, for a closed editor whose scene can
    /// outlive its window. `replaceDocument` keeps the pixels, since undo and crop go through it.
    func release() {
        replaceDocument(shapes: [])
        imageAssets.removeAll()
        annotationPasteRun = nil
    }

    /// Where a pasted picture lands: no more than 40% of the screenshot's width and height (never
    /// enlarged, aspect kept), centred a little right of the screenshot's centre, for the user to
    /// drag out beside it as Shottr does.
    static func pastedImageRect(pixelSize: CGSize, pageSize: CGSize) -> CGRect {
        guard pixelSize.width > 0, pixelSize.height > 0 else { return .zero }
        let scale = min(1, pageSize.width * 0.4 / pixelSize.width, pageSize.height * 0.4 / pixelSize.height)
        let size = CGSize(width: max(1, pixelSize.width * scale), height: max(1, pixelSize.height * scale))
        return CGRect(x: pageSize.width * 0.6 - size.width / 2, y: pageSize.height * 0.5 - size.height / 2,
                      width: size.width, height: size.height)
    }

    // MARK: - Undo

    func markUndo() {
        historyRevision += 1
        undoStack.append(document.snapshot())
        if undoStack.count > 200 { undoStack.removeFirst() }
        redoStack.removeAll()
    }

    var canUndo: Bool { !undoStack.isEmpty }
    var canRedo: Bool { !redoStack.isEmpty }

    func undo() {
        guard let snapshot = undoStack.popLast() else { return }
        historyRevision += 1
        snapGuides = []
        redoStack.append(document.snapshot())
        document.restore(snapshot)
        selectedIds = selectedIds.filter { document.shape($0) != nil }
        stopEditingText()
        notifyChanged()
    }

    func redo() {
        guard let snapshot = redoStack.popLast() else { return }
        historyRevision += 1
        snapGuides = []
        undoStack.append(document.snapshot())
        document.restore(snapshot)
        selectedIds = selectedIds.filter { document.shape($0) != nil }
        stopEditingText()
        notifyChanged()
    }

    // MARK: - Selection

    var selectedShapes: [AnnoShape] {
        document.shapes.filter { selectedIds.contains($0.id) }
    }

    /// The selection frame. A lone shape keeps its own rotated frame; several shapes share an
    /// axis-aligned page-space frame.
    var selectionBounds: AnnoSelectionBounds? {
        let selected = selectedShapes
        guard !selected.isEmpty else { return nil }
        if selected.count == 1 {
            let shape = selected[0]
            return AnnoSelectionBounds(box: document.geometry(shape).bounds, transform: shape.pageTransform)
        }
        let boxes = selected.compactMap { document.pageBounds($0.id) }
        guard !boxes.isEmpty else { return nil }
        return AnnoSelectionBounds(box: Box.common(boxes), transform: .identity)
    }

    /// The shape under a page point, topmost first, with a margin that grows as you zoom out so
    /// thin strokes stay clickable.
    func hitShape(at pagePoint: Vec) -> AnnoShape? {
        let margin = Swift.max(4, pageDistance(forScreen: 8))
        // Pasted pictures draw under every annotation, so they're tested last, and a drawing tool
        // draws on them rather than grabbing them (sd-zt9e).
        let shapes = document.shapes.reversed()
        let candidates = shapes.filter { $0.imageProps == nil }
            + (tool.drawsOverPictures ? [] : shapes.filter { $0.imageProps != nil })
        for shape in candidates {
            let localPoint = document.pointInShapeSpace(shape, pagePoint)
            let geometry = document.geometry(shape)
            // Region geometry stays filled for marquee selection; only its edge is a grab target.
            let hit = shape.isRedaction || shape.isHighlight
                ? abs(geometry.distanceToPoint(localPoint)) <= margin
                : geometry.hitTestPoint(localPoint, margin: margin, hitInside: shape.isFilled)
                    // A hand-drawn stroke bows off its shape's own outline (sd-drv); a click on
                    // what's drawn grabs it too. Bounds, snapping and binding keep the outline.
                    || (shape.isHandDrawn
                        && Self.drawnStroke(document.renderElements(shape.id), contains: localPoint, margin: margin))
                    // So does a label's tail, which is drawn past its box (sd-cxui).
                    || shape.textProps.flatMap(TextMeasure.tailPath)?.contains(localPoint.cgPoint) == true
                    || shape.numberedProps?.tailPath?.contains(localPoint.cgPoint) == true
            if hit {
                return shape
            }
        }
        return nil
    }

    /// Whether `point`, in the shape's own space, lands on one of its stroked elements as drawn,
    /// widened by `margin` on each side.
    static func drawnStroke(_ elements: [RenderElement], contains point: Vec, margin: Double) -> Bool {
        elements.contains { element in
            guard element.stroke != nil, case let .path(path) = element.content else { return false }
            // Hover calls this on every move: rule out a far click before stroking the path.
            let reach = element.strokeWidth / 2 + margin
            guard path.boundingBoxOfPath.insetBy(dx: -reach, dy: -reach).contains(point.cgPoint) else { return false }
            return path.copy(strokingWithWidth: element.strokeWidth + margin * 2,
                             lineCap: .round, lineJoin: .round, miterLimit: 10)
                .contains(point.cgPoint)
        }
    }

    /// Shapes overlapping a page-space box, for brush selection.
    func shapes(in box: Box) -> [AnnoShape] {
        let polygon = box.corners
        return document.shapes.filter { shape in
            let localPolygon = shape.pageTransform.inverse.applyToPoints(polygon)
            return document.geometry(shape).overlapsPolygon(localPolygon)
        }
    }

    func selectAll() {
        selectedIds = Set(document.shapes.map { $0.id })
        notifyChanged()
    }

    /// Escape puts any armed drawing tool away and clears the selection so
    /// Command-C immediately copies the annotated image.
    func escapeSelectionOrDisarm() {
        guard case .idle = interaction else { return }
        stopEditingText()
        tool = .select
        selectedIds.removeAll()
        hoveredShapeId = nil
        notifyChanged()
    }

    func deleteSelected() {
        guard !selectedIds.isEmpty else { return }
        markUndo()
        document.delete(selectedIds)
        selectedIds.removeAll()
        stopEditingText()
        notifyChanged()
    }

    /// Moves the selection by `dx`, `dy` page units; `recordingUndo` false
    /// adds the move to the step the previous nudge marked.
    func nudgeSelected(dx: Double, dy: Double, recordingUndo: Bool = true) {
        guard !selectedIds.isEmpty else { return }
        if recordingUndo { markUndo() }
        for id in selectedIds {
            document.update(id) { shape in
                shape.x += dx
                shape.y += dy
            }
        }
        notifyChanged()
    }

    /// A side shorter than this on screen has no middle handle: it wouldn't fit between the corners.
    static let minSideForMiddleHandle = 32.0

    /// The resize handles of a selection frame with their screen points. Drawing and hit testing
    /// both read this, so a handle can be grabbed exactly where one is shown.
    func resizeHandlePoints(_ bounds: AnnoSelectionBounds) -> [(handle: AnnoSelectionHandle, screen: Vec)] {
        func screen(_ x: Double, _ y: Double) -> Vec { pageToScreen(bounds.pagePoint(Vec(x, y))) }
        let width = Vec.dist(screen(0, 0), screen(1, 0))
        let height = Vec.dist(screen(0, 0), screen(0, 1))
        var points: [(handle: AnnoSelectionHandle, screen: Vec)] = [
            (.topLeft, screen(0, 0)), (.topRight, screen(1, 0)),
            (.bottomRight, screen(1, 1)), (.bottomLeft, screen(0, 1)),
        ]
        if width >= Self.minSideForMiddleHandle {
            points += [(.top, screen(0.5, 0)), (.bottom, screen(0.5, 1))]
        }
        if height >= Self.minSideForMiddleHandle {
            points += [(.left, screen(0, 0.5)), (.right, screen(1, 0.5))]
        }
        return points
    }

    /// Which selection handle, if any, is under a screen point. Handles are tested in screen space
    /// so they stay the same size to grab at every zoom level.
    func handle(at screenPoint: Vec) -> AnnoSelectionHandle? {
        guard let bounds = selectionBounds else { return nil }
        let hitRadius = 9.0

        if selectedIds.count == 1, let shape = selectedShapes.first, case let .magnifier(props) = shape.kind {
            for (handle, point) in props.handles {
                if Vec.dist(pageToScreen(shape.pageTransform.applyToPoint(point)), screenPoint) <= hitRadius { return handle }
            }
            return nil
        }

        // A lone arrow gets its own three handles instead of a resize frame.
        if selectedIds.count == 1, let shape = selectedShapes.first, shape.isArrow,
           let info = document.arrowInfo(shape.id) {
            // A measurement has none: its body moves it, and nothing reshapes it.
            if shape.isMeasurement { return nil }
            let transform = shape.pageTransform
            let candidates: [(AnnoSelectionHandle, Vec)] = [
                (.arrowStart, info.start.handle),
                (.arrowMiddle, info.middle),
                (.arrowEnd, info.end.handle),
            ]
            for (handle, localPoint) in candidates where handle != .arrowMiddle || shape.arrowProps?.isHighlighter != true {
                let screen = pageToScreen(transform.applyToPoint(localPoint))
                if Vec.dist(screen, screenPoint) <= hitRadius { return handle }
            }
            return nil
        }

        if let tail = textTailHandlePoint, Vec.dist(tail, screenPoint) <= hitRadius { return .textTail }

        for (handle, screen) in resizeHandlePoints(bounds) where Vec.dist(screen, screenPoint) <= hitRadius {
            return handle
        }

        // The rotate handles sit just outside each corner.
        let corners = [Vec(0, 0), Vec(1, 0), Vec(1, 1), Vec(0, 1)]
        let center = pageToScreen(bounds.pageCenter)
        for (i, normalized) in corners.enumerated() {
            let screen = pageToScreen(bounds.pagePoint(normalized))
            let outward = Vec.sub(screen, center).uni
            let rotatePoint = Vec.add(screen, Vec.mul(outward, 14))
            if Vec.dist(rotatePoint, screenPoint) <= hitRadius { return .rotate(corner: i) }
        }
        return nil
    }

    /// How far below a boxed label's bottom edge the tail's pull handle sits, in screen points:
    /// clear of the bottom resize handle's 9 pt reach.
    static let tailPullHandleOffset = 20.0

    /// Where a lone selected boxed label shows its tail handle (sd-cxui), in screen points: at
    /// the tip, or with no tail yet, the pull handle below the middle of the box. Nil while the
    /// label is being typed into.
    var textTailHandlePoint: Vec? {
        if selectedIds.count == 1, let shape = selectedShapes.first, let props = shape.numberedProps {
            // A numbered circle's: at the tip, or the pull handle below the circle.
            let transform = shape.pageTransform
            if let tip = props.tailPoint { return pageToScreen(transform.applyToPoint(tip)) }
            let bottom = pageToScreen(transform.applyToPoint(Vec(props.diameter / 2, props.diameter)))
            let below = pageToScreen(transform.applyToPoint(Vec(props.diameter / 2, props.diameter + 1)))
            return Vec.add(bottom, Vec.mul(Vec.sub(below, bottom).uni, Self.tailPullHandleOffset))
        }
        guard selectedIds.count == 1, let shape = selectedShapes.first, shape.id != editingTextId,
              let props = shape.textProps, props.hasBox, !props.text.isEmpty else { return nil }
        let transform = shape.pageTransform
        if let tip = props.tail, TextMeasure.tailPath(props) != nil {
            return pageToScreen(transform.applyToPoint(tip))
        }
        let box = TextMeasure.outerRect(props)
        let bottom = pageToScreen(transform.applyToPoint(Vec(box.midX, box.maxY)))
        let below = pageToScreen(transform.applyToPoint(Vec(box.midX, box.maxY + 1)))
        return Vec.add(bottom, Vec.mul(Vec.sub(below, bottom).uni, Self.tailPullHandleOffset))
    }

    // MARK: - Style

    /// Stroke width in page units. The inspector's slider is authored against a 900px image, the
    /// same reference the old renderer used, so existing presets keep their look.
    func pageStrokeWidth(_ sliderValue: Double) -> Double {
        let edge = Swift.max(Double(viewport.imageSize.width), Double(viewport.imageSize.height))
        guard edge > 0 else { return sliderValue }
        return Swift.max(1, sliderValue * edge / 900)
    }

    func sliderStrokeWidth(_ pageWidth: Double) -> Double {
        let edge = Swift.max(Double(viewport.imageSize.width), Double(viewport.imageSize.height))
        guard edge > 0 else { return pageWidth }
        return pageWidth * 900 / edge
    }

    func applyStyleToSelection(_ apply: (inout AnnoShape) -> Void) {
        guard !selectedIds.isEmpty else { return }
        markUndo()
        for id in selectedIds {
            document.update(id) { apply(&$0) }
        }
        notifyChanged()
    }
}

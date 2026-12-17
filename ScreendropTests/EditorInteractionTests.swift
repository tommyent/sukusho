// Ported from scripts/check-editor-interaction.swift; production model/cache code, no UI.
import AppKit
import Testing

@MainActor
@Suite
struct EditorInteractionTests {
    static func pointer(_ x: Double, _ y: Double, command: Bool = false) -> PointerInfo {
        PointerInfo(screenPoint: Vec(x, y), pagePoint: Vec(x, y), command: command)
    }

    static func editor(fill: AnnoFillStyle = .none) -> AnnoEditor {
        let editor = AnnoEditor()
        editor.viewport = AnnoViewport(imageFrame: CGRect(x: 0, y: 0, width: 800, height: 600),
                                       imageSize: CGSize(width: 800, height: 600))
        var props = GeoProps()
        props.w = 200; props.h = 160; props.fill = fill
        editor.replaceDocument(shapes: [AnnoShape(x: 100, y: 100, kind: .geo(props))])
        return editor
    }

    private static func drawLoop(_ editor: AnnoEditor) {
        let loop = RecordingInkTests.handDrawnBox
        editor.pointerDown(pointer(loop[0].x, loop[0].y))
        for p in loop.dropFirst() { editor.pointerMove(pointer(p.x, p.y)) }
    }

    @Test static func pauseSnapsFreehandLoop() async {
        let engine = editor()
        engine.replaceDocument(shapes: [])
        engine.tool = .freehand
        engine.currentSwatch = .blue
        engine.currentDash = .draw
        engine.snapPause = .zero
        drawLoop(engine)
        let width = engine.shapes[0].drawProps?.strokeWidth
        await engine.snapTask?.value
        guard case let .geo(geo) = engine.shapes.first?.kind else { Issue.record("Held loop did not snap"); return }
        #expect(geo.geo == .rectangle && geo.swatch == .blue && geo.strokeWidth == width && geo.fill == .none && geo.dash == .draw)
        #expect(abs(geo.w - 240) < 10 && abs(geo.h - 140) < 10)
        let snapped = engine.shapes
        // Releasing while snapped keeps the shape, a resting hand's jitter included.
        let last = RecordingInkTests.handDrawnBox.last!
        engine.pointerMove(pointer(last.x + 2, last.y + 1))
        engine.pointerUp(pointer(last.x + 2, last.y + 1))
        #expect(engine.shapes == snapped && engine.selectedIds == [snapped[0].id])
        engine.undo()
        #expect(engine.shapes.isEmpty)
    }

    /// The inspector copies a shape's fill into the user's setting only for a selection the user
    /// chose, so moving a snapped outline leaves Fill set to Solid alone.
    @Test static func onlyAChosenSelectionHandsItsFillToTheSettings() async {
        let engine = editor()
        engine.replaceDocument(shapes: [])
        engine.tool = .freehand
        engine.snapPause = .zero
        drawLoop(engine)
        await engine.snapTask?.value
        let end = RecordingInkTests.handDrawnBox.last!
        engine.pointerUp(pointer(end.x, end.y))
        #expect(!engine.choseSelection)
        // Move the snapped shape by its stroke, still selected.
        engine.pointerDown(pointer(100, 170))
        #expect(!engine.choseSelection)
        engine.pointerMove(pointer(130, 190))
        engine.pointerUp(pointer(130, 190))
        #expect(!engine.choseSelection)
        // Deselecting and clicking it again is choosing it.
        engine.selectedIds = []
        engine.pointerDown(pointer(130, 190))
        #expect(engine.choseSelection)
    }

    @Test static func movingOnAfterASnapResumesTheStroke() async {
        let engine = editor()
        engine.replaceDocument(shapes: [])
        engine.tool = .freehand
        engine.snapPause = .zero
        drawLoop(engine)
        let held = engine.shapes[0].drawProps?.points ?? []
        await engine.snapTask?.value
        #expect(engine.shapes[0].geoProps != nil)
        engine.snapPause = .seconds(60)
        // A lifting finger's nudge keeps the shape; moving clearly on brings the stroke back.
        let rest = engine.snapRestPoint
        engine.pointerMove(pointer(rest.x + 11, rest.y))
        #expect(engine.shapes[0].geoProps != nil)
        engine.pointerMove(pointer(rest.x + 13, rest.y))
        #expect(engine.shapes[0].drawProps?.points.count == held.count + 2)
        engine.pointerMove(pointer(400, 300))
        let points = engine.shapes[0].drawProps?.points ?? []
        #expect(engine.shapes.count == 1 && points.count == held.count + 3 && Array(points.dropLast(3)) == held)
        engine.pointerUp(pointer(400, 300))
        #expect(engine.shapes[0].drawProps != nil)
        engine.undo()
        #expect(engine.shapes.isEmpty)
    }

    /// The pause at a corner that used to end a triangle as a line.
    @Test static func aStrokeSnappedAsALineCanStillBecomeATriangle() async {
        let loop = FreehandShapeSnapTests.loop([.init(x: 220, y: 100), .init(x: 330, y: 290), .init(x: 110, y: 290)])
        let engine = editor()
        engine.replaceDocument(shapes: [])
        engine.tool = .freehand
        engine.snapPause = .zero
        engine.pointerDown(pointer(loop[0].x, loop[0].y))
        for p in loop[1...24] { engine.pointerMove(pointer(p.x, p.y)) }
        await engine.snapTask?.value
        #expect(engine.shapes[0].arrowProps != nil)
        for p in loop.dropFirst(25) { engine.pointerMove(pointer(p.x, p.y)) }
        await engine.snapTask?.value
        engine.pointerUp(pointer(loop.last!.x, loop.last!.y))
        #expect(engine.shapes.count == 1 && engine.shapes[0].geoProps?.geo == .triangle)
    }

    @Test static func inspectorNamesTrianglesAndStars() {
        for (geo, name) in [(GeoKind.triangle, "Triangle"), (.star, "Star"), (.rectangle, "Rectangle")] {
            var props = GeoProps()
            props.geo = geo
            let shape = AnnoShape(x: 0, y: 0, kind: .geo(props))
            #expect(AnnotationToolSlot.tool(shape.tool.paletteTool).heading(for: shape) == name)
        }
        #expect(AnnotationToolSlot.tool(.arrow).heading(for: nil) == "Arrow")
    }

    @Test static func quickFreehandLoopStaysFreehand() async {
        let engine = editor()
        engine.replaceDocument(shapes: [])
        engine.tool = .freehand
        engine.snapPause = .seconds(60)
        drawLoop(engine)
        let pause = engine.snapTask
        engine.pointerUp(pointer(106, 102))
        #expect(pause?.isCancelled == true)
        await pause?.value
        #expect(engine.shapes.count == 1 && engine.shapes[0].drawProps != nil)
    }

    private static func held(_ stroke: [CGPoint]) async -> AnnoEditor {
        let engine = editor()
        engine.replaceDocument(shapes: [])
        engine.tool = .freehand
        engine.currentArrowheadEnd = .none
        engine.snapPause = .zero
        engine.pointerDown(pointer(stroke[0].x, stroke[0].y))
        for p in stroke.dropFirst() { engine.pointerMove(pointer(p.x, p.y)) }
        await engine.snapTask?.value
        engine.pointerUp(pointer(stroke[stroke.count - 1].x, stroke[stroke.count - 1].y))
        return engine
    }

    @Test static func pauseSnapsLinesArrowsAndTurnedTriangles() async {
        let line = await held(FreehandShapeSnapTests.stroke([.init(x: 100, y: 100), .init(x: 340, y: 160)]))
        #expect(line.shapes.first?.tool == .line && line.shapes.first?.arrowProps?.end.x == 240)
        let arrow = await held(FreehandShapeSnapTests.stroke([.init(x: 100, y: 200), .init(x: 360, y: 200), .init(x: 312, y: 172)]))
        #expect(arrow.shapes.first?.tool == .arrow && arrow.shapes.first?.arrowProps?.arrowheadEnd == .arrow)
        // A turned shape keeps its place: its middle stays where it was drawn.
        let down = await held(FreehandShapeSnapTests.loop([.init(x: 100, y: 100), .init(x: 320, y: 100), .init(x: 210, y: 290)]))
        guard let shape = down.shapes.first, case let .geo(props) = shape.kind else { Issue.record("No triangle"); return }
        let middle = shape.pageTransform.applyToPoint(Vec(props.w / 2, props.h / 2))
        #expect(props.geo == .triangle && abs(middle.x - 210) < 8 && abs(middle.y - 195) < 8)
    }

    /// The head is shorter than the move that would bring the stroke back.
    @Test static func aShortHeadDrawnAfterRestingAtTheTipMakesAnArrow() async {
        let engine = editor()
        engine.replaceDocument(shapes: [])
        engine.tool = .freehand
        engine.snapPause = .zero
        engine.pointerDown(pointer(100, 200))
        for x in stride(from: 104.0, through: 180, by: 4) { engine.pointerMove(pointer(x, 200)) }
        await engine.snapTask?.value
        #expect(engine.shapes[0].tool == .line)
        for step in 1...3 { engine.pointerMove(pointer(180 - 3 * Double(step), 200 - 1.7 * Double(step))) }
        await engine.snapTask?.value
        // The ring is measured from where the pointer rests now, so a lift nudge keeps the arrow.
        engine.snapPause = .seconds(60)
        engine.pointerMove(pointer(168, 193.2))
        engine.pointerUp(pointer(168, 193.2))
        #expect(engine.shapes.count == 1 && engine.shapes[0].tool == .arrow && engine.shapes[0].arrowProps?.end.x == 80)
        engine.undo()
        #expect(engine.shapes.isEmpty)
    }

    /// A rest inside the ring re-arms a timer that finds nothing new; leaving the ring right after
    /// must still leave one running.
    @Test static func leavingTheRingAfterASecondRestCanSnapAgain() async {
        let engine = editor()
        engine.replaceDocument(shapes: [])
        engine.tool = .freehand
        engine.snapPause = .zero
        drawLoop(engine)
        await engine.snapTask?.value
        let rest = engine.snapRestPoint
        engine.pointerMove(pointer(rest.x + 10, rest.y))
        await engine.snapTask?.value
        engine.pointerMove(pointer(rest.x + 13, rest.y))
        #expect(engine.shapes[0].drawProps != nil)
        await engine.snapTask?.value
        #expect(engine.shapes[0].geoProps != nil)
    }

    @Test static func interaction() {
        regionGrabChecks()
        // Every armed tool can grab the stroke; pressing Command later cannot turn it into a draw.
        for tool in AnnotationTool.paletteTools {
            let engine = editor()
            let id = engine.shapes[0].id
            engine.tool = tool
            engine.pointerDown(pointer(100, 135))
            guard case .translating = engine.interaction else { Issue.record("\(tool) did not grab the stroke"); return }
            engine.pointerMove(pointer(120, 155, command: true))
            engine.pointerUp(pointer(120, 155, command: true))
            #expect(engine.shapes.count == 1 && engine.document.shape(id)?.x == 120 && engine.tool == tool)
        }
        let hollow = editor()
        hollow.selectedIds = [hollow.shapes[0].id]
        hollow.pointerDown(pointer(190, 165))
        guard case .creatingGeo = hollow.interaction else { Issue.record("Hollow interior did not draw"); return }
        hollow.pointerMove(pointer(240, 215, command: true))
        hollow.pointerUp(pointer(240, 215))
        #expect(hollow.shapes.count == 2 && hollow.tool.createsAnnotation)

        let filled = editor(fill: .solid)
        filled.pointerDown(pointer(190, 165))
        guard case .translating = filled.interaction else { Issue.record("Filled body did not move"); return }
        filled.pointerUp(pointer(190, 165))

        let forced = editor()
        forced.selectedIds = [forced.shapes[0].id]
        // A selected corner would resize without Command; a forced draw wins even there.
        forced.pointerDown(pointer(100, 100, command: true))
        guard case .creatingGeo = forced.interaction else { Issue.record("Command did not force draw"); return }
        forced.pointerMove(pointer(165, 165))
        forced.pointerUp(pointer(165, 165))
        #expect(forced.shapes.count == 2 && forced.shapes[0].x == 100 && forced.tool.createsAnnotation)
        forced.escapeSelectionOrDisarm()
        #expect(forced.selectedIds.isEmpty && forced.tool == .select && !AnnotationTool.paletteTools.contains(.select))
        forced.pointerDown(pointer(30, 30))
        guard case .brushing = forced.interaction else { Issue.record("Disarmed drag is not a marquee"); return }
        forced.pointerUp(pointer(400, 350))
        #expect(forced.selectedIds.count == 2)

        let handle = editor()
        handle.selectedIds = [handle.shapes[0].id]
        handle.tool = .arrow
        handle.selectedIds = [handle.shapes[0].id]
        handle.pointerDown(pointer(100, 100))
        guard case .resizing = handle.interaction else { Issue.record("Armed tool did not resize via handle"); return }
        handle.pointerUp(pointer(100, 100))
        #expect(handle.tool == .arrow)

        let text = editor()
        text.tool = .text
        text.pointerDown(pointer(500, 300))
        let textID = text.editingTextId!
        text.updateEditingText(textID, to: "Commit text and keep the Text tool")
        text.stopEditingText()
        #expect(text.tool == .text && text.selectedIds == [textID])
        text.tool = .rectangle
        var double = pointer(text.document.shape(textID)!.x + 10, text.document.shape(textID)!.y + 10)
        double.clickCount = 2
        text.pointerDown(double)
        #expect(text.editingTextId == textID && text.tool == .rectangle)
        text.stopEditingText()
        text.pointerUp(double)

        var hoverChanges = 0
        text.onChange = { hoverChanges += 1 }
        text.setHoveredShape(textID)
        text.setHoveredShape(textID)
        #expect(text.hoveredShapeId == textID && hoverChanges == 1)
        text.setHoveredShape(nil)
        #expect(text.hoveredShapeId == nil && hoverChanges == 2)
        print("PASS: every tool grabs; hollow interiors draw; Command and intent latch; handles, single Escape to Select and deselect, marquee, committed text and hover updates")
    }

    @Test static func drawingCommitsSelectTheNewShapeAndKeepTheTool() {
        for tool in AnnotationTool.allCases where tool.createsAnnotation {
            let engine = editor()
            engine.replaceDocument(shapes: [])
            engine.tool = tool
            engine.pointerDown(pointer(100, 100))
            engine.pointerMove(pointer(140, 125))
            engine.pointerMove(pointer(180, 160))
            engine.pointerUp(pointer(180, 160))
            if let id = engine.editingTextId {
                #expect(engine.tool == .text, "Text stays editable until commit")
                engine.updateEditingText(id, to: "New text")
                engine.stopEditingText()
            }
            #expect(engine.shapes.count == 1, "\(tool) creates one shape")
            guard let shape = engine.shapes.first else { continue }
            let expectedSelection: Set<AnnoShapeID> = tool == .highlighter ? [] : [shape.id]
            #expect(engine.tool == tool && engine.selectedIds == expectedSelection,
                    "\(tool) stays armed with expected post-draw selection")
            engine.undo()
            #expect(engine.shapes.isEmpty)
            engine.redo()
            #expect(engine.shapes.map(\.id) == [shape.id])
        }
    }

    @Test static func toolsCanBeDrawnInRunsUntilEscape() {
        for tool in [AnnotationTool.freehand, .highlighter, .numberedCircle, .arrow, .rectangle] {
            let engine = editor()
            engine.replaceDocument(shapes: [])
            engine.tool = tool
            for index in 1...3 {
                let x = Double(index) * 150
                engine.pointerDown(pointer(x, 100))
                engine.pointerMove(pointer(x + 40, 140))
                engine.pointerUp(pointer(x + 40, 140))
                #expect(engine.shapes.count == index && engine.tool == tool)
                let expectedSelection: Set<AnnoShapeID> = tool == .highlighter ? [] : [engine.shapes[index - 1].id]
                #expect(engine.selectedIds == expectedSelection)
            }
            if tool == .numberedCircle {
                #expect(engine.shapes.compactMap { $0.numberedProps?.value } == [1, 2, 3])
            }
            engine.escapeSelectionOrDisarm()
            #expect(engine.selectedIds.isEmpty && engine.tool == .select)
        }
    }

    @Test static func singleEscapeDisarmsToolAndClearsSelectionForCopy() {
        let engine = editor()
        engine.replaceDocument(shapes: [])
        engine.tool = .arrow
        engine.pointerDown(pointer(100, 100))
        engine.pointerMove(pointer(260, 180))
        engine.pointerUp(pointer(260, 180))
        #expect(engine.tool == .arrow && engine.selectedIds.count == 1)

        // One Escape disarms the tool and deselects the arrow so Cmd-C copies the image.
        engine.escapeSelectionOrDisarm()
        #expect(engine.tool == .select && engine.selectedIds.isEmpty && engine.selectedShapes.isEmpty)

        // Escape while typing commits the text, switches to Select, and clears selection too.
        engine.tool = .text
        engine.pointerDown(pointer(300, 200))
        if let textID = engine.editingTextId {
            engine.updateEditingText(textID, to: "Note")
        }
        engine.escapeSelectionOrDisarm()
        #expect(engine.editingTextId == nil && engine.tool == .select && engine.selectedIds.isEmpty)
        #expect(engine.shapes.count == 2)
    }

    @Test static func uncommittedDrawsAndExplicitToolChanges() {
        for tool in [AnnotationTool.arrow, .line, .freehand, .highlighter] {
            let engine = editor()
            engine.replaceDocument(shapes: [])
            engine.tool = tool
            engine.pointerDown(pointer(100, 100))
            engine.pointerUp(pointer(100, 100))
            #expect(engine.shapes.isEmpty && engine.selectedIds.isEmpty && engine.tool == tool)
        }
        let text = editor()
        text.tool = .text
        text.pointerDown(pointer(500, 300))
        text.stopEditingText()
        #expect(text.shapes.count == 1 && text.selectedIds.isEmpty && text.tool == .text)
        text.tool = .text
        text.pointerDown(pointer(500, 300))
        if let id = text.editingTextId { text.updateEditingText(id, to: "Keep my next tool") }
        text.tool = .arrow
        #expect(text.editingTextId == nil && text.tool == .arrow)
    }

    @Test static func clickingOutsideEditingTextCommitsWithoutStartingAnotherShape() throws {
        let engine = editor()
        engine.replaceDocument(shapes: [])
        engine.tool = .text

        // Create and type the first text box.
        engine.pointerDown(pointer(100, 100))
        let firstID = try #require(engine.editingTextId)
        engine.pointerUp(pointer(100, 100))
        engine.updateEditingText(firstID, to: "First")

        // Clicking empty canvas outside commits the text without starting a second text box.
        engine.pointerDown(pointer(450, 350))
        engine.pointerUp(pointer(450, 350))
        #expect(engine.editingTextId == nil)
        #expect(engine.shapes.count == 1 && engine.document.shape(firstID)?.textProps?.text == "First")
        #expect(engine.tool == .text && engine.selectedIds == [firstID])

        // A second click on empty canvas starts another text box with the Text tool still armed.
        engine.pointerDown(pointer(450, 350))
        let secondID = try #require(engine.editingTextId)
        #expect(secondID != firstID && engine.shapes.count == 2)
        engine.pointerUp(pointer(450, 350))

        // Clicking empty canvas while the new text box is empty dismisses it without starting a third.
        engine.pointerDown(pointer(600, 450))
        engine.pointerUp(pointer(600, 450))
        #expect(engine.editingTextId == nil)
        #expect(engine.shapes.count == 1 && engine.shapes[0].id == firstID)
        #expect(engine.selectedIds.isEmpty && engine.tool == .text)

        // Double-clicking text while another drawing tool is armed, then clicking empty canvas,
        // commits without creating a stray shape of that tool.
        engine.tool = .rectangle
        let first = try #require(engine.document.shape(firstID))
        var doubleClick = pointer(first.x + 10, first.y + 10)
        doubleClick.clickCount = 2
        engine.pointerDown(doubleClick)
        engine.pointerUp(doubleClick)
        #expect(engine.editingTextId == firstID)
        engine.pointerDown(pointer(500, 400))
        guard case .idle = engine.interaction else {
            Issue.record("Clicking empty canvas to finish text started an interaction: \(engine.interaction)")
            return
        }
        engine.pointerUp(pointer(500, 400))
        #expect(engine.editingTextId == nil && engine.shapes.count == 1 && engine.tool == .rectangle)
    }

    @Test static func clickingAnotherShapeWhileEditingTextCommitsAndGrabsThatShape() throws {
        let engine = editor()
        let rectID = engine.shapes[0].id
        engine.tool = .text

        // Place text right next to the rectangle's right edge so its bottom-right resize handle
        // would sit near the rectangle after commit.
        engine.pointerDown(pointer(340, 140))
        let textID = try #require(engine.editingTextId)
        engine.pointerUp(pointer(340, 140))
        engine.updateEditingText(textID, to: "Note")

        // Click the rectangle's left stroke while editing text: commits text and moves the rectangle.
        engine.pointerDown(pointer(100, 135))
        #expect(engine.editingTextId == nil)
        guard case .translating = engine.interaction else {
            Issue.record("Clicking another shape while editing text did not grab it: \(engine.interaction)")
            return
        }
        #expect(engine.selectedIds == [rectID])
        engine.pointerMove(pointer(120, 155, command: true))
        engine.pointerUp(pointer(120, 155, command: true))
        #expect(engine.document.shape(rectID)?.x == 120)
        #expect(engine.document.shape(textID)?.textProps?.text == "Note")
    }

    @Test(arguments: [false, true])
    static func highlighterDrawsOneAxisLockedSegmentRegardlessOfShift(shift: Bool) throws {
        for destination in [Vec(400, 120), Vec(120, 400), Vec(20, 80), Vec(80, 20), Vec(200, 200)] {
            let engine = editor()
            engine.replaceDocument(shapes: [])
            engine.tool = .highlighter
            engine.viewport.imageSize = CGSize(width: 1800, height: 600)
            engine.currentStrokeWidth = 16
            engine.currentSwatch = AnnotationStylePreset.defaultHighlighterSwatch
            engine.currentDash = .draw
            var down = pointer(100, 100)
            down.shift = shift; down.isPen = true; down.pressure = 0.1
            engine.pointerDown(down)
            for point in [Vec(200, 140), Vec(130, 300), destination] {
                var move = pointer(point.x, point.y)
                move.shift = !shift; move.isPen = true; move.pressure = 0.9
                engine.pointerMove(move)
                let props = try #require(engine.shapes.first?.arrowProps)
                #expect(props.start.x == props.end.x || props.start.y == props.end.y)
                #expect(props.bend == 0 && props.dash == .solid)
            }
            engine.pointerUp(pointer(destination.x, destination.y))
            #expect(engine.shapes.count == 1)
            let shape = try #require(engine.shapes.first)
            let props = try #require(shape.arrowProps)
            let horizontal = abs(destination.x - 100) >= abs(destination.y - 100)
            #expect(shape.tool == .highlighter && props.isHighlighter == true)
            #expect(shape.drawProps == nil && props.start == .zero)
            #expect(props.end == (horizontal ? Vec(destination.x - 100, 0) : Vec(0, destination.y - 100)))
            #expect(props.arrowheadStart == .none && props.arrowheadEnd == .none)
            #expect(shape.swatch == AnnotationStylePreset.defaultHighlighterSwatch && shape.swatch?.alpha == 0.35)
            #expect(props.strokeWidth == 32)
            engine.undo(); #expect(engine.shapes.isEmpty)
            engine.redo(); #expect(engine.shapes == [shape])
        }
    }

    @Test static func commandForcesMarkerDrawingOverASelection() {
        let engine = editor()
        let original = engine.shapes[0]
        engine.tool = .highlighter; engine.selectedIds = [original.id]
        engine.pointerDown(pointer(100, 100, command: true))
        guard case .creatingArrow = engine.interaction else { Issue.record("Command did not force marker drawing"); return }
        engine.pointerMove(pointer(250, 100))
        engine.pointerUp(pointer(250, 100))
        #expect(engine.shapes.count == 2 && engine.shapes[0] == original)
        #expect(engine.shapes[1].tool == .highlighter && engine.tool == .highlighter)
    }

    @Test(arguments: [false, true])
    static func highlighterHasOnlyEndpointsAndItsBodyMoves(horizontal: Bool) throws {
        let engine = editor()
        let props = ArrowProps(end: horizontal ? Vec(300, 0) : Vec(0, 300), arrowheadEnd: .none,
                               swatch: AnnotationStylePreset.defaultHighlighterSwatch, strokeWidth: 16, isHighlighter: true)
        let marker = AnnoShape(x: 100, y: 100, kind: .arrow(props))
        engine.replaceDocument(shapes: [marker]); engine.tool = .highlighter
        let middle = marker.pageTransform.applyToPoint(Vec.med(props.start, props.end))
        engine.pointerDown(pointer(middle.x, middle.y))
        #expect(engine.selectedIds == [marker.id])
        engine.pointerUp(pointer(middle.x, middle.y))
        #expect(engine.handle(at: Vec(100, 100)) == .arrowStart)
        #expect(engine.handle(at: marker.pageTransform.applyToPoint(props.end)) == .arrowEnd)
        #expect(engine.handle(at: middle) == nil)
        #expect(engine.handle(at: Vec(86, 86)) == nil)
        engine.pointerDown(pointer(middle.x, middle.y))
        guard case .translating = engine.interaction else { Issue.record("Marker body did not move"); return }
        engine.pointerMove(pointer(middle.x + 40, middle.y + 30, command: true))
        engine.pointerUp(pointer(middle.x + 40, middle.y + 30))
        let moved = try #require(engine.shapes.first)
        #expect(moved.x == 140 && moved.y == 130 && moved.arrowProps == props)
        engine.undo(); #expect(engine.shapes == [marker])
        engine.redo(); #expect(engine.shapes == [moved])
    }

    @Test(arguments: [AnnoSelectionHandle.arrowStart, .arrowEnd])
    static func highlighterEndpointDragsStayOnAnAxis(handle: AnnoSelectionHandle) throws {
        let engine = editor()
        let props = ArrowProps(end: Vec(300, 0), arrowheadEnd: .none,
                               swatch: AnnotationStylePreset.defaultHighlighterSwatch, strokeWidth: 16, isHighlighter: true)
        let marker = AnnoShape(x: 100, y: 100, kind: .arrow(props))
        var targetProps = GeoProps(); targetProps.w = 100; targetProps.h = 100
        let target = AnnoShape(x: 600, y: 104, kind: .geo(targetProps))
        engine.replaceDocument(shapes: [marker, target]); engine.selectedIds = [marker.id]
        let anchor = handle == .arrowStart ? props.end : props.start
        let initialPoint = marker.pageTransform.applyToPoint(handle == .arrowStart ? props.start : props.end)
        engine.pointerDown(pointer(initialPoint.x, initialPoint.y))
        guard case let .draggingArrowHandle(_, grabbed) = engine.interaction else {
            Issue.record("Marker endpoint did not start an endpoint drag"); return
        }
        #expect(grabbed == handle)
        for offset in [Vec(200, 35), Vec(20, 200), Vec(-200, 35), Vec(20, -200), Vec(200, 200), Vec(0, 0)] {
            let point = marker.pageTransform.applyToPoint(Vec.add(anchor, offset))
            var move = pointer(point.x, point.y); move.shift = true
            engine.pointerMove(move)
            let actual = try #require(engine.document.shape(marker.id)?.arrowProps)
            let horizontal = abs(offset.x) >= abs(offset.y)
            let expected = Vec.add(anchor, horizontal ? Vec(offset.x, 0) : Vec(0, offset.y))
            #expect((handle == .arrowStart ? actual.start : actual.end) == expected)
            #expect((handle == .arrowStart ? actual.end : actual.start) == anchor)
            #expect(actual.bend == 0 && actual.strokeWidth == 16 && actual.swatch == props.swatch)
            #expect(engine.document.bindings.isEmpty)
        }
        engine.pointerUp(pointer(100, 100))
        engine.undo(); #expect(engine.shapes == [marker, target])
    }

    @Test static func highlighterNeverBindsToShapesDuringCreationOrEndpointDrags() throws {
        let engine = editor(fill: .solid)
        engine.tool = .highlighter
        engine.pointerDown(pointer(100, 100, command: true))
        engine.pointerMove(pointer(300, 104))
        engine.pointerUp(pointer(300, 104))
        let marker = try #require(engine.shapes.last)
        #expect(marker.arrowProps?.end == Vec(200, 0) && engine.document.bindings.isEmpty)
        engine.selectedIds = [marker.id]
        engine.pointerDown(pointer(300, 100))
        engine.pointerMove(pointer(300, 258))
        engine.pointerUp(pointer(300, 258))
        #expect(engine.document.shape(marker.id)?.arrowProps?.end == Vec(200, 0))
        #expect(engine.document.bindings.isEmpty)
    }

    @Test static func highlighterLeavesBandUnselectedWhileOtherToolsSelect() throws {
        let engine = editor()
        engine.replaceDocument(shapes: [])
        engine.tool = .highlighter
        engine.currentStrokeWidth = 16
        engine.pointerDown(pointer(100, 100))
        engine.pointerMove(pointer(300, 102))
        engine.pointerUp(pointer(300, 102))
        let first = try #require(engine.shapes.first)
        #expect(engine.selectedIds.isEmpty)
        #expect(engine.handle(at: Vec(100, 100)) == nil && engine.handle(at: Vec(300, 100)) == nil)

        // Pressing right below the first band starts a fresh band rather than grabbing handles.
        engine.pointerDown(pointer(100, 118))
        engine.pointerMove(pointer(260, 118))
        engine.pointerUp(pointer(260, 118))
        #expect(engine.shapes.count == 2)
        #expect(engine.shapes[0] == first && engine.selectedIds.isEmpty)

        // Select still picks and edits the band.
        engine.tool = .select
        engine.pointerDown(pointer(200, 100))
        engine.pointerUp(pointer(200, 100))
        #expect(engine.selectedIds == [first.id])
        #expect(engine.handle(at: Vec(100, 100)) == .arrowStart && engine.handle(at: Vec(300, 100)) == .arrowEnd)

        // Other tools keep selecting the shape they just drew.
        engine.tool = .arrow
        engine.pointerDown(pointer(100, 220))
        engine.pointerMove(pointer(260, 220))
        engine.pointerUp(pointer(260, 220))
        let arrow = try #require(engine.shapes.last)
        #expect(engine.selectedIds == [arrow.id])

        engine.tool = .rectangle
        engine.pointerDown(pointer(100, 260))
        engine.pointerMove(pointer(220, 320))
        engine.pointerUp(pointer(220, 320))
        let rect = try #require(engine.shapes.last)
        #expect(engine.selectedIds == [rect.id])
    }

    @Test(arguments: [false, true])
    static func legacyFreehandHighlighterCanStillBeSelectedResizedAndRotated(horizontal: Bool) throws {
        let engine = editor()
        let props = DrawProps(points: horizontal ? [Vec(0, 0), Vec(300, 0)] : [Vec(0, 0), Vec(200, 40), Vec(300, 100)],
                              isComplete: true, isHighlighter: true, strokeWidth: 16)
        let marker = AnnoShape(x: 100, y: 100, kind: .draw(props))
        engine.replaceDocument(shapes: [marker]); engine.tool = .select
        let hit = marker.pageTransform.applyToPoint(engine.document.geometry(marker).vertices[1])
        engine.pointerDown(pointer(hit.x, hit.y))
        #expect(engine.selectedIds == [marker.id])
        engine.pointerUp(pointer(hit.x, hit.y))
        let bounds = try #require(engine.selectionBounds)
        let corner = bounds.pagePoint(Vec(1, 1))
        engine.pointerDown(pointer(corner.x, corner.y))
        guard case .resizing = engine.interaction else { Issue.record("Marker handle did not resize"); return }
        engine.pointerMove(pointer(corner.x + 100, corner.y + 50, command: true))
        engine.pointerUp(pointer(corner.x + 100, corner.y + 50))
        let resized = try #require(engine.shapes.first)
        #expect(resized.drawProps?.points != props.points && resized.tool == .highlighter)
        #expect(resized.swatch == marker.swatch && resized.strokeWidth == marker.strokeWidth)
        let center = try #require(engine.selectionBounds).pageCenter
        engine.markUndo()
        engine.setInteraction(.rotating(center: center, startAngle: 0, initial: engine.document.snapshot()))
        engine.pointerMove(pointer(center.x, center.y + 100, command: true))
        engine.pointerUp(pointer(center.x, center.y + 100))
        let rotated = try #require(engine.shapes.first)
        #expect(abs(rotated.rotation - .pi / 2) < 0.0001 && rotated.tool == .highlighter)
        engine.undo(); #expect(engine.shapes == [resized])
        engine.undo(); #expect(engine.shapes == [marker])
    }

    static func regionGrabChecks() {
        for regionTool in [AnnotationTool.pixelate, .blur, .highlight] {
            let kind: AnnoShapeKind
            if regionTool == .highlight {
                kind = .highlight(HighlightProps(w: 200, h: 160))
            } else {
                var props = RedactionProps(); props.kind = regionTool == .blur ? .blur : .pixelate
                props.w = 200; props.h = 160; kind = .redaction(props)
            }
            let region = AnnoShape(x: 100, y: 100, kind: kind)
            for drawingTool in [AnnotationTool.arrow, .magnifier] {
                let engine = editor()
                engine.replaceDocument(shapes: [region]); engine.selectedIds = [region.id]
                engine.tool = drawingTool
                #expect(engine.hitShape(at: Vec(180, 170)) == nil, "\(regionTool) interior must not grab")
                engine.pointerDown(pointer(180, 170))
                switch (drawingTool, engine.interaction) {
                case (.arrow, .creatingArrow), (.magnifier, .creatingMagnifier): break
                default: Issue.record("\(drawingTool) must draw inside \(regionTool) without Command"); return
                }
                engine.pointerMove(pointer(250, 230)); engine.pointerUp(pointer(250, 230))
                #expect(engine.shapes.count == 2 && engine.shapes[0] == region && engine.tool == drawingTool && engine.selectedIds == [engine.shapes[1].id])
            }
            let edge = editor(); edge.replaceDocument(shapes: [region]); edge.tool = .magnifier
            #expect(edge.hitShape(at: Vec(95, 135))?.id == region.id && edge.hitShape(at: Vec(110, 135)) == nil)
            #expect(edge.shapes(in: Box(150, 150, 10, 10)).map(\.id) == [region.id], "Marquee overlap stays filled")
            edge.pointerDown(pointer(100, 135))
            guard case .translating = edge.interaction else { Issue.record("Region edge must move"); return }
            edge.pointerMove(pointer(120, 155, command: true)); edge.pointerUp(pointer(120, 155))
            #expect(edge.shapes[0].x == 120 && edge.shapes[0].y == 120)
            edge.undo(); #expect(edge.shapes == [region])
            edge.selectedIds = [region.id]
            edge.pointerDown(pointer(100, 100))
            guard case .resizing = edge.interaction else { Issue.record("Selected region handle must resize"); return }
            edge.pointerUp(pointer(100, 100))

            var rotated = region; rotated.rotation = .pi / 4
            let rotation = editor(); rotation.replaceDocument(shapes: [rotated])
            #expect(rotation.hitShape(at: rotated.pageTransform.applyToPoint(Vec(0, 35)))?.id == region.id)
            #expect(rotation.hitShape(at: rotated.pageTransform.applyToPoint(Vec(80, 70))) == nil)
        }
        print("PASS: pixelate/blur/highlight interiors draw arrows and magnifiers; edges move, handles resize, rotated hits, marquee and undo preserved")
    }
}

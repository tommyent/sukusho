// Checks annotator text commit and Command-Z history against the real AnnotationEditorModel,
// without launching the app. Compiled and run by scripts/check-editor-text-undo.sh inside a
// fresh home with harness-guard.c loaded.
import AppKit
import ImageIO
import UniformTypeIdentifiers

@main
struct CheckEditorTextUndo {
    struct Failure: Error, CustomStringConvertible { let description: String }

    static func check(_ ok: Bool, _ what: String) throws {
        if !ok { throw Failure(description: what) }
    }

    static func png(width: Int = 800, height: Int = 600) throws -> Data {
        guard let context = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
            space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { throw Failure(description: "Cannot allocate fixture bitmap") }
        context.setFillColor(CGColor(gray: 0.95, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let data = NSMutableData()
        guard let writer = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil),
              let image = context.makeImage() else { throw Failure(description: "Cannot encode fixture") }
        CGImageDestinationAddImage(writer, image, nil)
        try check(CGImageDestinationFinalize(writer), "Fixture PNG failed")
        return data as Data
    }

    static let frame = CGRect(x: 0, y: 0, width: 800, height: 600)

    static func makeModel() throws -> AnnotationEditorModel {
        let dir = ScreenshotHistoryStore.historyDirectory
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let source = dir.appendingPathComponent("text-undo-\(UUID()).png")
        try png().write(to: source)
        let model = AnnotationEditorModel(renderSave: { snapshot in try await snapshot.render() })
        model.allowsIdleSave = { false }
        model.sourceURL = source
        model.baseImageURL = source
        model.imageSize = frame.size
        model.updateViewport(imageFrame: frame)
        model.markSaved()
        return model
    }

    static func click(_ model: AnnotationEditorModel, at point: CGPoint) {
        model.beginInteraction(at: point, imageFrame: frame, boundaryFrame: frame)
        model.endInteraction(at: point, imageFrame: frame, boundaryFrame: frame)
    }

    static func drag(_ model: AnnotationEditorModel, from start: CGPoint, to end: CGPoint) {
        model.beginInteraction(at: start, imageFrame: frame, boundaryFrame: frame)
        model.updateInteraction(to: end, imageFrame: frame, boundaryFrame: frame)
        model.endInteraction(at: end, imageFrame: frame, boundaryFrame: frame)
    }

    static func main() throws {
        setvbuf(stdout, nil, _IONBF, 0)
        _ = NSApplication.shared
        let home = ProcessInfo.processInfo.environment["TEXT_UNDO_HOME"] ?? ""
        let isolated = URL(fileURLWithPath: home).resolvingSymlinksInPath().path
        let support = ScreendropStorage.applicationSupportDirectory.resolvingSymlinksInPath().path
        let temporary = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().path
        guard home.hasPrefix("/private/tmp/"),
              support.hasPrefix(isolated + "/"),
              temporary.hasPrefix(isolated + "/") else {
            throw Failure(description: "Refusing to run outside isolated home: support=\(support) tmp=\(temporary)")
        }

        try testClickOutsideAndUndoEmptySecondText()
        try testUndoWhileTypingNonEmptySecondText()
        try testClickOtherShapeWhileEditingCommitsSeparateUndoStep()
        try testUndoClearedExistingTextAndUnchangedExistingText()
        try testUndoEmptyNewTextAtHistoryCap()

        print("PASS: annotator text click-outside commit and Command-Z history")
    }

    /// 1 & 2: Click outside commits without starting a second box; starting an empty second box
    /// and pressing Cmd-Z removes only the empty second box and keeps the first.
    static func testClickOutsideAndUndoEmptySecondText() throws {
        let model = try makeModel()
        defer { model.releaseEditorResources() }
        model.selectTool(.text)

        // Create and type first text box.
        click(model, at: CGPoint(x: 100, y: 100))
        guard let firstID = model.editingTextID else { throw Failure(description: "First text did not start editing") }
        model.engine.updateEditingText(firstID, to: "First")

        // Clicking empty canvas outside commits First without starting a second box.
        click(model, at: CGPoint(x: 450, y: 350))
        try check(model.editingTextID == nil, "Click outside started another text box instead of finishing")
        try check(model.shapes.count == 1 && model.shapes[0].textProps?.text == "First",
                  "Click outside did not keep First text")
        try check(model.selectedTool == .text, "Text tool did not stay armed")

        // Clicking empty canvas a second time starts an empty second text box.
        click(model, at: CGPoint(x: 450, y: 350))
        guard let secondID = model.editingTextID, secondID != firstID else {
            throw Failure(description: "Second click did not start a new text box")
        }
        try check(model.shapes.count == 2, "Expected two text boxes while empty second is open")

        // Cmd-Z on the empty second text box removes ONLY the empty second box and keeps First.
        model.undo()
        try check(model.editingTextID == nil, "Cmd-Z did not close empty second text box")
        try check(model.shapes.count == 1 && model.shapes[0].id == firstID
                  && model.shapes[0].textProps?.text == "First",
                  "Cmd-Z on empty second text box removed First text too (shapes=\(model.shapes.count))")

        // A second Cmd-Z removes First, and Redo brings First back.
        model.undo()
        try check(model.shapes.isEmpty, "Second Cmd-Z did not undo First text")
        model.redo()
        try check(model.shapes.count == 1 && model.shapes[0].textProps?.text == "First",
                  "Redo did not restore First text")
    }

    /// 3: Typing into a second text box and hitting Cmd-Z removes only the second box and keeps First.
    static func testUndoWhileTypingNonEmptySecondText() throws {
        let model = try makeModel()
        defer { model.releaseEditorResources() }
        model.selectTool(.text)

        click(model, at: CGPoint(x: 100, y: 100))
        guard let firstID = model.editingTextID else { throw Failure(description: "No first text") }
        model.engine.updateEditingText(firstID, to: "First")
        click(model, at: CGPoint(x: 450, y: 350)) // commit First

        click(model, at: CGPoint(x: 450, y: 350)) // start Second
        guard let secondID = model.editingTextID else { throw Failure(description: "No second text") }
        model.engine.updateEditingText(secondID, to: "Second")

        model.undo()
        try check(model.editingTextID == nil, "Undo left text editing open")
        try check(model.shapes.count == 1 && model.shapes[0].textProps?.text == "First",
                  "Undo while typing Second removed First too")

        model.redo()
        try check(model.shapes.count == 2
                  && model.shapes.map { $0.textProps?.text } == ["First", "Second"],
                  "Redo did not restore Second")
    }

    /// 4: Clicking directly on another shape while typing commits the text as its own undo step
    /// before moving that shape.
    static func testClickOtherShapeWhileEditingCommitsSeparateUndoStep() throws {
        let model = try makeModel()
        defer { model.releaseEditorResources() }

        // Put a rectangle in the document and baseline history.
        model.selectTool(.rectangle)
        drag(model, from: CGPoint(x: 100, y: 100), to: CGPoint(x: 260, y: 220))
        try check(model.shapes.count == 1, "Rectangle was not created")
        let rectID = model.shapes[0].id
        let originalRectX = model.shapes[0].x

        // Create and type text.
        model.selectTool(.text)
        click(model, at: CGPoint(x: 450, y: 350))
        guard let textID = model.editingTextID else { throw Failure(description: "No text") }
        model.engine.updateEditingText(textID, to: "Label")

        // While still typing, grab the rectangle's left stroke and drag it right.
        drag(model, from: CGPoint(x: 100, y: 150), to: CGPoint(x: 140, y: 150))
        try check(model.editingTextID == nil, "Dragging another shape did not commit text")
        try check(model.shapes.count == 2, "Expected rectangle and text")
        let movedRectX = model.engine.document.shape(rectID)?.x ?? -1
        try check(abs(movedRectX - (originalRectX + 40)) < 1, "Rectangle did not move")

        // First Cmd-Z undoes ONLY the rectangle drag, keeping the text label.
        model.undo()
        try check(model.shapes.count == 2, "First Cmd-Z lost the text label along with the drag")
        let undoneRectX = model.engine.document.shape(rectID)?.x ?? -1
        try check(abs(undoneRectX - originalRectX) < 1, "First Cmd-Z did not restore rectangle position")
        try check(model.engine.document.shape(textID)?.textProps?.text == "Label", "Text label changed")

        // Second Cmd-Z removes the text label.
        model.undo()
        try check(model.shapes.count == 1 && model.shapes[0].id == rectID,
                  "Second Cmd-Z did not undo the text label")
    }

    /// 5 & 6: Clearing an existing text box and pressing Cmd-Z restores it; opening an existing
    /// text box without edits and pressing Cmd-Z undoes the previous edit.
    static func testUndoClearedExistingTextAndUnchangedExistingText() throws {
        let model = try makeModel()
        defer { model.releaseEditorResources() }
        model.selectTool(.text)

        click(model, at: CGPoint(x: 100, y: 100))
        guard let firstID = model.editingTextID else { throw Failure(description: "No text") }
        model.engine.updateEditingText(firstID, to: "Keep me")
        click(model, at: CGPoint(x: 450, y: 350)) // commit

        // Re-open existing text, clear it completely, then Cmd-Z -> must restore "Keep me".
        model.engine.startEditingText(firstID)
        model.engine.updateEditingText(firstID, to: "")
        model.undo()
        try check(model.shapes.count == 1 && model.shapes[0].textProps?.text == "Keep me",
                  "Cmd-Z after clearing existing text did not restore it")

        // Re-open existing text without changing it, then Cmd-Z -> must undo creating it.
        model.engine.startEditingText(firstID)
        model.undo()
        try check(model.shapes.isEmpty,
                  "Cmd-Z on untouched existing text did not undo its creation")
    }

    /// 7: At the 201-entry history cap, Cmd-Z on a new empty text box still keeps the previous shape.
    static func testUndoEmptyNewTextAtHistoryCap() throws {
        let model = try makeModel()
        defer { model.releaseEditorResources() }
        model.selectTool(.text)

        click(model, at: CGPoint(x: 100, y: 100))
        guard let firstID = model.editingTextID else { throw Failure(description: "No text") }
        model.engine.updateEditingText(firstID, to: "First")
        click(model, at: CGPoint(x: 450, y: 350)) // commit

        // Fill history past the 201-entry cap by nudging the shape.
        for _ in 0..<210 {
            model.engine.nudgeSelected(dx: 1, dy: 0, recordingUndo: true)
        }
        let expectedX = model.engine.document.shape(firstID)?.x ?? -1

        // Start a new empty text box and press Cmd-Z: must dismiss empty box and keep First at expectedX.
        click(model, at: CGPoint(x: 500, y: 400))
        guard let emptyID = model.editingTextID, emptyID != firstID else {
            throw Failure(description: "Did not start new empty text at history cap")
        }
        model.undo()
        try check(model.editingTextID == nil && model.shapes.count == 1,
                  "Empty text box not dismissed at history cap")
        try check(model.engine.document.shape(firstID)?.x == expectedX,
                  "Cmd-Z on empty text at history cap undid previous nudge")
    }
}

import Foundation
import Testing

@MainActor
struct AnnotationDocumentTests {
    @Test func degenerateGeometryProducesFiniteFallbacks() {
        #expect(Mat.scale(0, 1).inverse == .identity)
        #expect(Mat.translate(.infinity, 0).inverse == .identity)
        #expect(getVerticesCountForArcLength(.infinity) == 8)
        #expect(getVerticesCountForArcLength(200, spacing: 0) == 8)
        #expect(perfectDashProps(totalLength: .greatestFiniteMagnitude, strokeWidth: 1, style: .dotted).dashes.isEmpty)
        #expect(Vec.angleBetween(.zero, Vec(1, 0)) == 0)
        #expect(Vec.angleBetween(Vec(1e300, 0), Vec(0, -1e300)) == -.pi / 2)
    }

    private func withFiles(_ body: (URL, URL, URL) throws -> Void) throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("Screendrop-SidecarTests-\(UUID())")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let display = folder.appendingPathComponent("capture.png")
        let base = folder.appendingPathComponent("capture.base.png")
        try Data("display pixels".utf8).write(to: display)
        try Data("untouched pixels".utf8).write(to: base)
        try body(display, base, display.appendingPathExtension(SukushoFileNames.editDocumentExtension))
    }

    /// What an older build does with a triangle or a star: the whole document is refused, so
    /// saving is blocked and nothing in it is dropped or written over.
    @Test func aShapeKindThisBuildLacksRefusesTheWholeDocument() throws {
        let saved = AnnotationDocument(shapes: [AnnoShape(x: 1, y: 2, kind: .geo(.init()))],
                                       background: AnnotationBackgroundSettings())
        let json = try #require(String(data: JSONEncoder().encode(saved), encoding: .utf8))
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        try Data(json.replacingOccurrences(of: "\"rectangle\"", with: "\"cloud\"").utf8).write(to: url)
        #expect(json.contains("\"rectangle\""))
        #expect(throws: AnnotationDocumentReadError.self) { try AnnotationDocument.load(from: url) }
    }

    @Test func absentSidecarIsDifferentFromAnUnreadableOne() throws {
        try withFiles { _, _, sidecar in
            let document = try AnnotationDocument.load(from: sidecar)
            #expect(document == nil)
        }
    }

    @Test func currentMagnifierDocumentRoundTrips() throws {
        try withFiles { _, _, sidecar in
            let document = AnnotationDocument(shapes: [AnnoShape(x: 10, y: 20, kind: .magnifier(.init()))],
                                              background: AnnotationBackgroundSettings())
            try JSONEncoder().encode(document).write(to: sidecar)
            #expect(try AnnotationDocument.load(from: sidecar) == document)
        }
    }

    @Test func oldFreehandAndMarkedDrawDocumentsRoundTrip() throws {
        let plain = DrawProps(points: [Vec(0, 0), Vec(100, 0), Vec(100, 80)], isComplete: true)
        let legacyData = try JSONEncoder().encode(plain)
        let legacyJSON = try #require(JSONSerialization.jsonObject(with: legacyData) as? [String: Any])
        #expect(legacyJSON["isHighlighter"] == nil)
        let decoded = try JSONDecoder().decode(DrawProps.self, from: legacyData)
        #expect(decoded.isHighlighter == nil && AnnoShape(x: 0, y: 0, kind: .draw(decoded)).tool == .freehand)

        var marker = plain
        marker.isHighlighter = true
        marker.swatch = AnnotationStylePreset.defaultHighlighterSwatch
        marker.strokeWidth = 16
        let document = AnnotationDocument(shapes: [AnnoShape(x: 0, y: 0, kind: .draw(marker)),
                                                   AnnoShape(x: 0, y: 0, kind: .highlight(HighlightProps(w: 80, h: 40)))],
                                          background: AnnotationBackgroundSettings())
        let restored = try JSONDecoder().decode(AnnotationDocument.self, from: JSONEncoder().encode(document))
        #expect(restored == document && restored.shapes[0].tool == .highlighter)
        #expect(restored.shapes[0].swatch?.alpha == 0.35)
        #expect(restored.shapes[1].tool == .highlight && AnnotationTool.highlight.rawValue == "highlight")
        #expect(AnnotationTool.highlight.title == "Spotlight" && AnnotationTool.highlight.helpText.hasPrefix("Spotlight:"))
    }

    @Test func oldLinesAndArrowsDecodeWithoutTheHighlighterFlag() throws {
        for head in [Arrowhead.none, .arrow] {
            let props = ArrowProps(arrowheadEnd: head)
            let data = try JSONEncoder().encode(props)
            let json = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
            #expect(json["isHighlighter"] == nil)
            let decoded = try JSONDecoder().decode(ArrowProps.self, from: data)
            let shape = AnnoShape(x: 0, y: 0, kind: .arrow(decoded))
            #expect(decoded.isHighlighter == nil && shape.tool == (head == .none ? .line : .arrow))
        }
    }

    @Test func straightHighlighterDocumentRoundTripsWithItsStyleAndGeometry() throws {
        try withFiles { _, _, sidecar in
            let props = ArrowProps(end: Vec(0, -240), arrowheadEnd: .none,
                                   swatch: AnnotationStylePreset.defaultHighlighterSwatch, strokeWidth: 16, isHighlighter: true)
            let shape = AnnoShape(x: 100, y: 300, kind: .arrow(props))
            let document = AnnotationDocument(shapes: [shape], background: AnnotationBackgroundSettings())
            try JSONEncoder().encode(document).write(to: sidecar)
            let restored = try #require(try AnnotationDocument.load(from: sidecar))
            #expect(restored == document && restored.shapes[0].tool == .highlighter)
            #expect(restored.shapes[0].swatch?.alpha == 0.35)
        }
    }

    @Test func unknownShapeRefusesAndPreservesAllThreeFiles() throws {
        try withFiles { display, base, sidecar in
            let document = AnnotationDocument(shapes: [AnnoShape(x: 10, y: 20, kind: .magnifier(.init()))],
                                              background: AnnotationBackgroundSettings())
            var json = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(document)) as? [String: Any])
            var shapes = try #require(json["shapes"] as? [[String: Any]])
            shapes[0]["kind"] = ["futureMagnifier": ["_0": [:]]]
            json["shapes"] = shapes
            let original = try JSONSerialization.data(withJSONObject: json)
            try original.write(to: sidecar)
            #expect(throws: AnnotationDocumentReadError.unreadable) { try AnnotationDocument.load(from: sidecar) }
            #expect(try Data(contentsOf: display) == Data("display pixels".utf8))
            #expect(try Data(contentsOf: base) == Data("untouched pixels".utf8))
            #expect(try Data(contentsOf: sidecar) == original)
            #expect(AnnotationDocumentReadError.unreadable.localizedDescription.contains("newer Sukusho"))
        }
    }

    @Test func futureVersionCannotSilentlyDropNewFields() throws {
        try withFiles { _, _, sidecar in
            let document = AnnotationDocument(shapes: [], background: AnnotationBackgroundSettings(),
                                              version: AnnotationDocument.currentVersion + 1)
            let original = try JSONEncoder().encode(document)
            try original.write(to: sidecar)
            #expect(throws: AnnotationDocumentReadError.unreadable) { try AnnotationDocument.load(from: sidecar) }
            #expect(try Data(contentsOf: sidecar) == original)
        }
    }

    @Test(arguments: ["{", "[]", ""])
    func corruptSidecarRefusesInsteadOfOpeningAsNew(_ text: String) throws {
        try withFiles { _, _, sidecar in
            try Data(text.utf8).write(to: sidecar)
            #expect(throws: AnnotationDocumentReadError.unreadable) { try AnnotationDocument.load(from: sidecar) }
        }
    }

    @Test func legacyV1StillOpensAsFlattenedImage() throws {
        try withFiles { _, _, sidecar in
            try Data(#"{"version":1,"annotations":[]}"#.utf8).write(to: sidecar)
            let document = try #require(try AnnotationDocument.load(from: sidecar))
            #expect(document.version == 1 && document.shapes.isEmpty)
        }
    }
}

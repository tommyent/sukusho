import AppKit
import Testing

@MainActor
struct EditorExportTests {
    @Test func highlighterSymbolLoadsWithInstalledSDK() {
        #expect(NSImage(systemSymbolName: AnnotationTool.highlighter.systemImage, accessibilityDescription: nil) != nil)
    }

    @Test(arguments: [false, true])
    func highlighterUsesOneConstantWidthNormalAlphaStroke(legacy: Bool) throws {
        let size = CGSize(width: 400, height: 180)
        let swatch = AnnotationStylePreset.defaultHighlighterSwatch
        var props = DrawProps(points: (0...20).map { Vec(Double($0) * 15, 0, Double($0) / 20) },
                              isComplete: true, isPen: true, isHighlighter: true, swatch: swatch, strokeWidth: 16)
        let kind: AnnoShapeKind = legacy ? .draw(props)
            : .arrow(ArrowProps(end: Vec(300, 0), arrowheadEnd: .none, swatch: swatch, strokeWidth: 16, isHighlighter: true))
        let marker = AnnoShape(x: 40, y: 60, kind: kind)
        let document = AnnoDocument(); document.add(marker)
        let elements = AnnoShapeRenderer.elements(for: marker, in: document)
        #expect(elements.count == 1)
        if legacy {
            guard case let .path(path) = try #require(elements.first).content else {
                Issue.record("Legacy marker did not produce an outline"); return
            }
            #expect(elements[0].fill == swatch.nsColor && abs(path.boundingBoxOfPath.height - 16) < 0.01)
            props.points = props.points.map { Vec($0.x, $0.y, 0.5) }; props.isPen = false
            guard case let .path(unpressured) = try #require(AnnoShapeRenderer.elements(
                for: AnnoShape(x: 0, y: 0, kind: .draw(props)), in: document).first).content else { return }
            #expect(path == unpressured)
        } else {
            guard case .highlighterBand = try #require(elements.first).content else {
                Issue.record("Marker did not produce a felt-tip highlighter band"); return
            }
            #expect(elements[0].fill == swatch.nsColor && elements[0].stroke == nil)
        }

        let context = try #require(CGContext(data: nil, width: 400, height: 180, bitsPerComponent: 8,
                                            bytesPerRow: 1600, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(CGColor(gray: 1, alpha: 1)); context.fill(CGRect(origin: .zero, size: size))
        context.setFillColor(CGColor(gray: 0, alpha: 1)); context.fill(CGRect(x: 100, y: 0, width: 20, height: 180))
        let target = AnnoShapeDrawing.Target(transform: .identity, pageSize: size, sample: { _ in nil },
                                             spotlightClip: nil, isFlippedContext: true)
        AnnoShapeDrawing.draw(document, in: context, target: target)
        let pixels = context.data!.assumingMemoryBound(to: UInt8.self)
        func pixel(_ x: Int, _ y: Int) -> [Int] { (0..<4).map { Int(pixels[(179 - y) * 1600 + x * 4 + $0]) } }
        #expect(zip(pixel(200, 60), [255, 239, 182, 255]).allSatisfy { abs($0 - $1) <= 1 }, "Paper pixel: \(pixel(200, 60))")
        #expect(zip(pixel(110, 60), [89, 73, 16, 255]).allSatisfy { abs($0 - $1) <= 1 }, "Text pixel: \(pixel(110, 60))")
        #expect(pixel(200, 48) == [255, 255, 255, 255])
        // Draw only the additional stroke over the first pass.
        let overlap = AnnoDocument(); overlap.add(AnnoShape(x: 40, y: 60, kind: kind))
        AnnoShapeDrawing.draw(overlap, in: context, target: target)
        #expect(pixel(200, 60)[2] < 182 && pixel(110, 60)[0] > 89)
    }

    @Test func highlighterFeltTipEndsMatchAcrossScreenExportAndRedraws() throws {
        let width = 440, height = 160
        let size = CGSize(width: width, height: height)
        let swatch = AnnotationStylePreset.defaultHighlighterSwatch
        let marker = AnnoShape(
            id: AnnoShapeID("felt-tip-deterministic-seed"),
            x: 60, y: 80,
            kind: .arrow(ArrowProps(end: Vec(300, 0), arrowheadEnd: .none,
                                    swatch: swatch, strokeWidth: 40, isHighlighter: true))
        )

        func render(flippedCanvas: Bool) throws -> Data {
            let context = try #require(CGContext(
                data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                space: CGColorSpace(name: CGColorSpace.sRGB)!,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ))
            context.setFillColor(CGColor(gray: 1, alpha: 1))
            context.fill(CGRect(origin: .zero, size: size))
            let document = AnnoDocument(); document.add(marker)
            if flippedCanvas {
                // Canvas: flipped NSView context + identity page-to-view transform.
                context.translateBy(x: 0, y: CGFloat(height))
                context.scaleBy(x: 1, y: -1)
                let target = AnnoShapeDrawing.Target(transform: .identity, pageSize: size, sample: { _ in nil },
                                                     spotlightClip: nil, isFlippedContext: true)
                AnnoShapeDrawing.draw(document, in: context, target: target)
            } else {
                // Export: unflipped bitmap context + reflecting transform.
                let target = AnnoShapeDrawing.Target(
                    transform: CGAffineTransform(a: 1, b: 0, c: 0, d: -1, tx: 0, ty: CGFloat(height)),
                    pageSize: size, sample: { _ in nil }, spotlightClip: nil, isFlippedContext: false
                )
                AnnoShapeDrawing.draw(document, in: context, target: target)
            }
            return Data(bytes: context.data!, count: height * width * 4)
        }

        let screen1 = try render(flippedCanvas: true)
        let screen2 = try render(flippedCanvas: true)
        let exported = try render(flippedCanvas: false)
        // Same on every redraw and identical between screen and export.
        #expect(screen1 == screen2)
        #expect(screen1 == exported)

        func blue(_ data: Data, x: Int, y: Int) -> Int {
            Int(data[y * width * 4 + x * 4 + 2])
        }
        // Middle of the band stays uniform across its full height (y = 64...96 for sw = 40 at y = 80).
        let midBlue = blue(exported, x: 200, y: 80)
        #expect(abs(midBlue - 182) <= 1)
        for y in stride(from: 64, through: 96, by: 4) {
            #expect(blue(exported, x: 200, y: y) == midBlue)
        }
        // Both felt-tip ends feather softly (intermediate blue values between midBlue and white 255)
        // and vary irregularly across rows rather than ending in a uniform vertical cutoff.
        var rightSoftPixels = 0
        var leftSoftPixels = 0
        var rightReachByRow: [Int] = []
        for y in stride(from: 64, through: 96, by: 2) {
            var furthestRight = 360
            for x in 360..<390 {
                let b = blue(exported, x: x, y: y)
                if b > midBlue + 8 && b < 248 { rightSoftPixels += 1 }
                if b < 245 { furthestRight = x }
            }
            rightReachByRow.append(furthestRight)
            for x in 30..<60 {
                let b = blue(exported, x: x, y: y)
                if b > midBlue + 8 && b < 248 { leftSoftPixels += 1 }
            }
        }
        #expect(rightSoftPixels >= 30 && leftSoftPixels >= 30)
        #expect(Set(rightReachByRow).count >= 4)
    }

    @Test func transientSnappingGuidesNeverChangeExportPixels() {
        let size = CGSize(width: 800, height: 600)
        let editor = AnnoEditor()
        editor.viewport = AnnoViewport(imageFrame: CGRect(origin: .zero, size: size), imageSize: size)
        var props = GeoProps(); props.w = 100; props.h = 80
        let moving = AnnoShape(x: 100, y: 100, kind: .geo(props))
        let target = AnnoShape(x: 400, y: 450, kind: .geo(props))
        editor.replaceDocument(shapes: [moving, target])
        editor.pointerDown(PointerInfo(screenPoint: Vec(100, 135), pagePoint: Vec(100, 135)))
        editor.pointerMove(PointerInfo(screenPoint: Vec(295, 180), pagePoint: Vec(295, 180)))
        #expect(editor.document.shape(moving.id)?.x == 300 && !editor.snapGuides.isEmpty)

        func exported() -> Data {
            let context = CGContext(data: nil, width: 800, height: 600, bitsPerComponent: 8,
                                    bytesPerRow: 3200, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
            context.setFillColor(CGColor(gray: 1, alpha: 1))
            context.fill(CGRect(origin: .zero, size: size))
            context.translateBy(x: 0, y: 600); context.scaleBy(x: 1, y: -1)
            AnnoShapeDrawing.draw(editor.document, in: context,
                target: .init(transform: .identity, pageSize: size, sample: { _ in nil },
                              spotlightClip: nil, isFlippedContext: true))
            return Data(bytes: context.data!, count: 600 * 3200)
        }
        let withGuides = exported()
        editor.setSnapGuides([])
        #expect(withGuides == exported())
        editor.pointerUp(PointerInfo(screenPoint: Vec(295, 180), pagePoint: Vec(295, 180)))
        #expect(editor.snapGuides.isEmpty)
    }
}

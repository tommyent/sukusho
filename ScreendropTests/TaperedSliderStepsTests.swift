import AppKit
import Testing

@MainActor
struct TaperedSliderStepsTests {
    @Test func dragStopsHaveEqualSpaceAndClampAtEnds() {
        let widths = AnnotationSizeStops.lineWidths
        #expect(AnnotationSizeStops.value(at: 0.5, in: widths) == 6)
        #expect(AnnotationSizeStops.value(at: -1, in: widths) == 1)
        #expect(AnnotationSizeStops.value(at: 2, in: widths) == 16)
        for (index, stop) in widths.enumerated() {
            let fraction = CGFloat(index) / CGFloat(widths.count - 1)
            #expect(AnnotationSizeStops.value(at: fraction, in: widths) == stop)
            #expect(abs(AnnotationSizeStops.fraction(for: stop, in: widths) - fraction) < 0.0001)
        }
    }

    @Test func offStopThumbPositionInterpolatesBetweenNeighbours() {
        #expect(AnnotationSizeStops.fraction(for: 5, in: AnnotationSizeStops.lineWidths) == 0.5)
    }

    @Test func keysMoveToAnAdjacentStopFromAnExistingOffStopValue() {
        let widths = AnnotationSizeStops.lineWidths
        #expect(AnnotationSizeStops.step(from: 5, by: -1, in: widths) == 4)
        #expect(AnnotationSizeStops.step(from: 5, by: 1, in: widths) == 6)
    }

    @Test func highlighterUsesWiderStopsForToolAndSelectionWhileOtherToolsKeepLineWidths() {
        #expect(AnnotationSizeStops.highlighterWidths == [4, 6, 8, 10, 12, 16, 24, 32])
        #expect(AnnotationSizeStops.defaultHighlighterWidth == 16)

        // Armed highlighter and selected highlighter strokes use highlighterWidths.
        #expect(AnnotationSizeStops.lineWidths(selectedTools: [], armedTool: .highlighter) == AnnotationSizeStops.highlighterWidths)
        #expect(AnnotationSizeStops.lineWidths(selectedTools: [.highlighter], armedTool: .select) == AnnotationSizeStops.highlighterWidths)
        #expect(AnnotationSizeStops.lineWidths(selectedTools: [.highlighter], armedTool: .rectangle) == AnnotationSizeStops.highlighterWidths)
        #expect(AnnotationSizeStops.lineWidths(selectedTools: [.highlight, .highlighter], armedTool: .select) == AnnotationSizeStops.highlighterWidths)

        // Other tools and mixed stroke selections keep the standard lineWidths.
        for tool in [AnnotationTool.rectangle, .ellipse, .line, .arrow, .freehand, .magnifier] {
            #expect(AnnotationSizeStops.lineWidths(selectedTools: [], armedTool: tool) == AnnotationSizeStops.lineWidths)
            #expect(AnnotationSizeStops.lineWidths(selectedTools: [tool], armedTool: .highlighter) == AnnotationSizeStops.lineWidths)
        }
        #expect(AnnotationSizeStops.lineWidths(selectedTools: [.highlighter, .rectangle], armedTool: .select) == AnnotationSizeStops.lineWidths)

        // A saved highlighter width below 4 sits at the bottom of the slider without changing until moved.
        let stops = AnnotationSizeStops.highlighterWidths
        #expect(AnnotationSizeStops.fraction(for: 2, in: stops) == 0)
        #expect(AnnotationSizeStops.step(from: 2, by: -1, in: stops) == 2)
        #expect(AnnotationSizeStops.step(from: 2, by: 1, in: stops) == 4)

        // On a 2560x1600 screenshot, thinnest is ~11 px and thickest is ~91 px.
        let editor = AnnoEditor()
        editor.viewport = AnnoViewport(imageFrame: CGRect(x: 0, y: 0, width: 2560, height: 1600),
                                       imageSize: CGSize(width: 2560, height: 1600))
        let thinnest = editor.pageStrokeWidth(Double(stops.first!))
        let thickest = editor.pageStrokeWidth(Double(stops.last!))
        #expect(abs(thinnest - 11.38) < 0.1)
        #expect(abs(thickest - 91.02) < 0.1)
    }
}

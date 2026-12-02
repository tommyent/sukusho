import AppKit
import Foundation
import Testing

struct StudioTimelineBlocksTests {
    @Test @MainActor func timelineScaleRejectsNonfiniteGeometry() {
        let scale = StudioTimelineScale(viewportWidth: 500, duration: 100, zoom: 2)
        #expect(scale.x(for: .nan) == 0)
        #expect(scale.time(forX: .infinity) == 0)
        #expect(scale.x(for: 100) == scale.contentWidth)
        #expect(scale.time(forX: 500) == 50)
        let invalid = StudioTimelineScale(viewportWidth: 500, duration: 100, zoom: .infinity)
        #expect(invalid.x(for: 20) == 0)
        #expect(invalid.time(forX: 400) == 0)
    }

    // MARK: - Drag thresholds

    @Test @MainActor func editKindThresholdsSeparateMoveFromTrim() {
        #expect(StudioBlockEditKind.move.dragThreshold == 3)
        #expect(StudioBlockEditKind.trimLeading.dragThreshold == 0.5)
        #expect(StudioBlockEditKind.trimTrailing.dragThreshold == 0.5)

        // Move waits out a < 3 pt wobble, horizontally or vertically.
        #expect(!StudioBlockEditKind.move.startsDrag(translation: 2.9, vertical: 0))
        #expect(!StudioBlockEditKind.move.startsDrag(translation: 0, vertical: -2.9))
        #expect(StudioBlockEditKind.move.startsDrag(translation: 3.0, vertical: 0))
        #expect(StudioBlockEditKind.move.startsDrag(translation: -3.0, vertical: 0))
        #expect(StudioBlockEditKind.move.startsDrag(translation: 0, vertical: 3.0))

        // Trim engages at 0.5 pt horizontally and ignores pure vertical drift.
        #expect(!StudioBlockEditKind.trimLeading.startsDrag(translation: 0.49, vertical: 10))
        #expect(StudioBlockEditKind.trimLeading.startsDrag(translation: 0.5, vertical: 0))
        #expect(StudioBlockEditKind.trimLeading.startsDrag(translation: -0.5, vertical: 0))
        #expect(!StudioBlockEditKind.trimTrailing.startsDrag(translation: -0.49, vertical: 10))
        #expect(StudioBlockEditKind.trimTrailing.startsDrag(translation: -0.5, vertical: 0))
    }

    // MARK: - Hit testing & narrow blocks

    @Test @MainActor func narrowBlockKeepsGrabbableMiddleAndCappedEdgeInsets() {
        // 100 s timeline in 500 pt (5 pt/s): a 0.5 s block has natural width 2.5 pt,
        // so StudioBlockFrame widens it to minimumWidth = 24 pt.
        let scale = StudioTimelineScale(viewportWidth: 500, duration: 100, zoom: 1)
        let id = UUID()
        let frame = StudioBlockFrame(editorStart: 20, editorEnd: 20.5, scale: scale)

        #expect(frame.minX == 100)
        #expect(frame.width == StudioBlockMetrics.minimumWidth)
        #expect(frame.maxX == 124)
        // Edge inset caps at 20% of width (4.8 pt < 6 pt), leaving 60% in the middle.
        #expect(abs(frame.edgeInset - 4.8) < 0.0001)

        let tester = StudioBlockHitTester(entries: [.init(id: id, frame: frame)], selectedID: nil)
        #expect(tester.target(atX: frame.minX - 4.1) == .empty)
        #expect(tester.target(atX: frame.minX - 4.0) == .edge(id, .leading))
        #expect(tester.target(atX: frame.minX + 4.7) == .edge(id, .leading))
        #expect(tester.target(atX: frame.minX + 4.9) == .body(id))
        #expect(tester.target(atX: frame.minX + frame.width / 2) == .body(id))
        #expect(tester.target(atX: frame.maxX - 4.9) == .body(id))
        #expect(tester.target(atX: frame.maxX - 4.7) == .edge(id, .trailing))
        #expect(tester.target(atX: frame.maxX + 4.0) == .edge(id, .trailing))
        #expect(tester.target(atX: frame.maxX + 4.1) == .empty)
    }

    @Test @MainActor func selectedBlockHandlesBeatAdjacentUnselectedBlockAndMeetingEdgesPreferInside() {
        let scale = StudioTimelineScale(viewportWidth: 600, duration: 60, zoom: 1) // 10 pt/s
        let firstID = UUID()
        let secondID = UUID()
        let firstFrame = StudioBlockFrame(editorStart: 10, editorEnd: 20, scale: scale)   // 100...200
        let secondFrame = StudioBlockFrame(editorStart: 20, editorEnd: 30, scale: scale) // 200...300
        let entries: [StudioBlockHitTester.Entry] = [
            .init(id: firstID, frame: firstFrame),
            .init(id: secondID, frame: secondFrame),
        ]

        // Unselected: where two blocks meet at x = 200, being inside the second block
        // prefers its leading edge over the first block's outward reach, and vice versa.
        let unselected = StudioBlockHitTester(entries: entries, selectedID: nil)
        #expect(unselected.target(atX: 199) == .edge(firstID, .trailing))
        #expect(unselected.target(atX: 201) == .edge(secondID, .leading))

        // Selected: the selected block's outer handles extend 8 pt outside and 2 pt inside,
        // answering before its neighbour even where the handle overlaps the neighbour.
        let selectedFirst = StudioBlockHitTester(entries: entries, selectedID: firstID)
        #expect(selectedFirst.target(atX: 92) == .edge(firstID, .leading))
        #expect(selectedFirst.target(atX: 101.9) == .edge(firstID, .leading))
        #expect(selectedFirst.target(atX: 102.1) == .body(firstID))
        #expect(selectedFirst.target(atX: 197.9) == .body(firstID))
        #expect(selectedFirst.target(atX: 198.1) == .edge(firstID, .trailing))
        #expect(selectedFirst.target(atX: 208) == .edge(firstID, .trailing))
        // Past the 8 pt handle reach, the neighbour answers normally.
        #expect(selectedFirst.target(atX: 209) == .body(secondID))
    }

    @Test @MainActor func shortBlockNearTimelineEndSlidesInwardToStayWhole() {
        let scale = StudioTimelineScale(viewportWidth: 500, duration: 100, zoom: 1) // 5 pt/s
        let frame = StudioBlockFrame(editorStart: 99, editorEnd: 100, scale: scale)
        #expect(frame.width == StudioBlockMetrics.minimumWidth)
        #expect(frame.maxX == scale.contentWidth)
        #expect(frame.minX == scale.contentWidth - StudioBlockMetrics.minimumWidth)
    }

    @Test @MainActor func selectedGripsTuckInsideAtTimelineEndsForBothDrawingAndHitTesting() {
        let scale = StudioTimelineScale(viewportWidth: 500, duration: 100, zoom: 1) // 5 pt/s
        let leadingID = UUID()
        let trailingID = UUID()
        let leadingFrame = StudioBlockFrame(editorStart: 0, editorEnd: 10, scale: scale)    // 0...50
        let trailingFrame = StudioBlockFrame(editorStart: 99, editorEnd: 100, scale: scale) // 476...500 (slid inward)

        // Leading block at x = 0: leading grip stays inside [0, 8), trailing grip stays outside (48, 58].
        #expect(leadingFrame.leadingHandleInside)
        #expect(!leadingFrame.trailingHandleInside)
        #expect(leadingFrame.selectionMinX == 0)
        #expect(leadingFrame.selectionMaxX == 50 + StudioBlockMetrics.handleWidth)
        let leadingTester = StudioBlockHitTester(entries: [.init(id: leadingID, frame: leadingFrame)], selectedID: leadingID)
        #expect(leadingTester.target(atX: 0) == .edge(leadingID, .leading))
        #expect(leadingTester.target(atX: 7.9) == .edge(leadingID, .leading))
        #expect(leadingTester.target(atX: 8.1) == .body(leadingID))
        #expect(leadingTester.target(atX: 57.5) == .edge(leadingID, .trailing))

        // Trailing short block slid inward to x = 476...500: trailing grip stays inside (492, 500],
        // leading grip stays outside [468, 478), and middle [478, 492] still moves it.
        #expect(!trailingFrame.leadingHandleInside)
        #expect(trailingFrame.trailingHandleInside)
        #expect(trailingFrame.selectionMinX == trailingFrame.minX - StudioBlockMetrics.handleWidth)
        #expect(trailingFrame.selectionMaxX == scale.contentWidth)
        let trailingTester = StudioBlockHitTester(entries: [.init(id: trailingID, frame: trailingFrame)], selectedID: trailingID)
        #expect(trailingTester.target(atX: 468) == .edge(trailingID, .leading))
        #expect(trailingTester.target(atX: 485) == .body(trailingID))
        #expect(trailingTester.target(atX: 492.1) == .edge(trailingID, .trailing))
        #expect(trailingTester.target(atX: 500) == .edge(trailingID, .trailing))
    }

    // MARK: - Neighbour clamping in editor time across a speed change

    @Test @MainActor func movingBlockAcrossSpeedChangeClampsAtNeighbourAndPreservesEditorLength() throws {
        // Clip 1: 0..10 s at 1x (editor 0..10 s).
        // Clip 2: 10..30 s at 2x (editor 10..20 s). Total editor duration = 20 s.
        let clipTimeline = RecordingClipTimeline(segments: [
            RecordingClipSegment(sourceStart: 0, sourceEnd: 10, speed: 1),
            RecordingClipSegment(sourceStart: 10, sourceEnd: 30, speed: 2),
        ])
        #expect(abs(clipTimeline.duration - 20) < 0.0001)

        let blockAID = UUID()
        let blockBID = UUID()
        // Block A sits on 1x (editor 2..4, length 2 s).
        // Block B sits on 2x (editor 14..16 -> source 18..22, length 2 s).
        let overlap = StudioLaneOverlap.forbidden(spans: [
            StudioLaneSpan(id: blockAID, editorStart: 2, editorEnd: 4),
            StudioLaneSpan(id: blockBID, editorStart: 14, editorEnd: 16),
        ])

        // Drag Block A +20 editor seconds to the right, straight across the 1x -> 2x cut into Block B.
        let clampedRight = overlap.clampedDelta(
            20,
            blockID: blockAID,
            editorStart: 2,
            editorEnd: 4,
            kind: .move,
            duration: clipTimeline.duration
        )
        #expect(abs(clampedRight - 10) < 0.0001)

        let movedRight = studioMovedSourceRange(
            clipTimeline: clipTimeline,
            editorStart: 2 + clampedRight, // 12 s on 2x clip
            editorLength: 2
        )
        // On the 2x clip, 2 editor seconds starting at editor 12 covers source 14..18 (4 source seconds).
        #expect(abs(movedRight.start - 14) < 0.0001)
        #expect(abs(movedRight.end - 18) < 0.0001)

        // Mapping that source range back onto the edited timeline preserves the 2 s editor length
        // and parks flush against Block B at editor 14.
        let rightSlices = clipTimeline.slices(overlapping: movedRight.start, sourceEnd: movedRight.end)
        let firstRight = try #require(rightSlices.first)
        let lastRight = try #require(rightSlices.last)
        #expect(abs(firstRight.editorStart - 12) < 0.0001)
        #expect(abs(lastRight.editorEnd - 14) < 0.0001)

        // Conversely, sliding Block B from the 2x clip onto the 1x clip keeps its 2 s editor length
        // (shrinking its source span from 4 s to 2 s) and stops flush against Block A at editor 4.
        let clampedLeft = overlap.clampedDelta(
            -15,
            blockID: blockBID,
            editorStart: 14,
            editorEnd: 16,
            kind: .move,
            duration: clipTimeline.duration
        )
        #expect(abs(clampedLeft - (-10)) < 0.0001)

        let movedLeft = studioMovedSourceRange(
            clipTimeline: clipTimeline,
            editorStart: 14 + clampedLeft, // 4 s on 1x clip
            editorLength: 2
        )
        #expect(abs(movedLeft.start - 4) < 0.0001)
        #expect(abs(movedLeft.end - 6) < 0.0001)

        // Trimming stops cleanly at neighbours too.
        let clampedTrimTrailing = overlap.clampedDelta(
            15,
            blockID: blockAID,
            editorStart: 2,
            editorEnd: 4,
            kind: .trimTrailing,
            duration: clipTimeline.duration
        )
        #expect(abs(clampedTrimTrailing - 10) < 0.0001)

        let clampedTrimLeading = overlap.clampedDelta(
            -20,
            blockID: blockBID,
            editorStart: 14,
            editorEnd: 16,
            kind: .trimLeading,
            duration: clipTimeline.duration
        )
        #expect(abs(clampedTrimLeading - (-10)) < 0.0001)
    }

    @Test @MainActor func movingShortZoomFrom2xTo1xPreservesVisibleLengthThroughModelPlacement() throws {
        // Clip 1: 0..10 s at 1x (editor 0..10 s).
        // Clip 2: 10..20 s at 2x (editor 10..15 s).
        let clipTimeline = RecordingClipTimeline(segments: [
            RecordingClipSegment(sourceStart: 0, sourceEnd: 10, speed: 1),
            RecordingClipSegment(sourceStart: 10, sourceEnd: 20, speed: 2),
        ])
        let sourceDuration: TimeInterval = 20

        // A zoom trimmed to 0.5 s of source on 2x occupies 0.25 s in the editor.
        var shortCue = ZoomCue(start: 12.0, end: 12.5, zoom: 1.5)
        let initialSlices = clipTimeline.slices(overlapping: shortCue.start, sourceEnd: shortCue.end)
        let initialFirst = try #require(initialSlices.first)
        let initialLast = try #require(initialSlices.last)
        let editorLength = initialLast.editorEnd - initialFirst.editorStart
        #expect(abs(editorLength - 0.25) < 0.0001)

        // Move it onto 1x at editor 4.0 s, flush against a neighbour starting at source 4.25 s (if placed before it).
        let movedRange = studioMovedSourceRange(
            clipTimeline: clipTimeline,
            editorStart: 4.0,
            editorLength: editorLength
        )
        #expect(abs(movedRange.start - 4.0) < 0.0001)
        #expect(abs(movedRange.end - 4.25) < 0.0001)

        shortCue.start = movedRange.start
        shortCue.end = movedRange.end
        let cuesWithRightNeighbour = [shortCue, ZoomCue(start: 4.25, end: 6.0)]
        let placed = try #require(studioPlaceMovedZoomCue(shortCue, in: cuesWithRightNeighbour, sourceDuration: sourceDuration))
        // Must preserve 4.0..4.25 instead of inflating to 0.5 s or pushing start back to 3.75 s.
        #expect(abs(placed[0].start - 4.0) < 0.0001)
        #expect(abs(placed[0].end - 4.25) < 0.0001)

        // Editing magnification on that 0.25 s cue keeps its 4.0..4.25 span intact.
        var magnified = placed[0]
        magnified.zoom = 2.5
        let updatedAttrs = try #require(studioPlaceUpdatedZoomCue(magnified, in: placed, sourceDuration: sourceDuration))
        #expect(abs(updatedAttrs[0].start - 4.0) < 0.0001)
        #expect(abs(updatedAttrs[0].end - 4.25) < 0.0001)
        #expect(updatedAttrs[0].zoom == 2.5)

        // Explicitly resizing enforces ZoomCue.minimumDuration (0.5 s).
        var resized = updatedAttrs[0]
        resized.start = 3.9
        let updatedResize = try #require(studioPlaceUpdatedZoomCue(resized, in: [updatedAttrs[0]], sourceDuration: sourceDuration))
        #expect(abs(updatedResize[0].end - updatedResize[0].start - ZoomCue.minimumDuration) < 0.0001)
    }

    @Test @MainActor func blockedTrimOnShortZoomNeverMovesOppositeEdgeForPointerOrAccessibility() throws {
        let clipTimeline = RecordingClipTimeline.full(sourceDuration: 10)
        let sourceDuration: TimeInterval = 10
        let a11yStep = StudioBlockAccessibility(label: "", value: "").step

        // Helper exercising the shared StudioBlockLane -> StudioZoomLane trim path
        // used by both pointer drags and named accessibility actions.
        func applyTrim(
            block: StudioLaneBlock<ZoomCue>,
            kind: StudioBlockEditKind,
            rawEditorDelta: TimeInterval,
            cues: [ZoomCue]
        ) throws -> [ZoomCue] {
            let spans = studioOccupiedLaneSpans(cues: cues, clipTimeline: clipTimeline)
            let clamped = StudioLaneOverlap.forbidden(spans: spans).clampedDelta(
                rawEditorDelta,
                blockID: block.item.id,
                editorStart: block.editorStart,
                editorEnd: block.editorEnd,
                kind: kind,
                duration: clipTimeline.duration
            )
            let edit = StudioBlockEdit(base: block, kind: kind, delta: clamped)
            let resolved = try #require(studioTrimmedZoomSourceTime(for: edit, clipTimeline: clipTimeline))
            return try #require(studioPlaceTrimmedZoomCue(
                id: block.item.id,
                edge: resolved.edge,
                proposedSourceTime: resolved.sourceTime,
                base: block.item,
                in: cues,
                sourceDuration: sourceDuration
            ))
        }

        // 1. Leading edge blocked by preceding neighbour flush at 4.0 s on a 0.25 s cue (4.0..4.25 s).
        let leadingNeighbour = ZoomCue(start: 2.0, end: 4.0)
        let shortCue = ZoomCue(start: 4.0, end: 4.25)
        let leadingCues = [leadingNeighbour, shortCue]
        let shortBlock = StudioLaneBlock(item: shortCue, editorStart: 4.0, editorEnd: 4.25)

        // Pointer drag left (-0.8 s) and accessibility "Trim Start Earlier" (-step): both leave 4.0..4.25 untouched.
        for delta in [-0.8, -a11yStep] {
            let after = try applyTrim(block: shortBlock, kind: .trimLeading, rawEditorDelta: delta, cues: leadingCues)
            #expect(after == leadingCues)
            #expect(after[1].start == 4.0 && after[1].end == 4.25)
        }
        // Even with partial room (0.15 s before neighbour at 3.85 s, total 0.40 s < 0.5 s minimum),
        // the fixed trailing edge at 4.25 s must never move.
        let tightLeadingCues = [ZoomCue(start: 2.0, end: 3.85), shortCue]
        let afterTightLeading = try applyTrim(block: shortBlock, kind: .trimLeading, rawEditorDelta: -a11yStep, cues: tightLeadingCues)
        #expect(afterTightLeading == tightLeadingCues)

        // 2. Trailing edge blocked by following neighbour flush at 4.25 s on the same 0.25 s cue.
        let trailingNeighbour = ZoomCue(start: 4.25, end: 6.0)
        let trailingCues = [shortCue, trailingNeighbour]
        for delta in [0.8, a11yStep] {
            let after = try applyTrim(block: shortBlock, kind: .trimTrailing, rawEditorDelta: delta, cues: trailingCues)
            #expect(after == trailingCues)
            #expect(after[0].start == 4.0 && after[0].end == 4.25)
        }
        let tightTrailingCues = [shortCue, ZoomCue(start: 4.4, end: 6.0)]
        let afterTightTrailing = try applyTrim(block: shortBlock, kind: .trimTrailing, rawEditorDelta: a11yStep, cues: tightTrailingCues)
        #expect(afterTightTrailing == tightTrailingCues)

        // 3. Trying to shrink an already-short cue from either side (open room on both sides)
        // must leave it untouched rather than jumping backward/forward.
        let soloCues = [shortCue]
        let afterShrinkStart = try applyTrim(block: shortBlock, kind: .trimLeading, rawEditorDelta: a11yStep, cues: soloCues)
        #expect(afterShrinkStart == soloCues)
        let afterShrinkEnd = try applyTrim(block: shortBlock, kind: .trimTrailing, rawEditorDelta: -a11yStep, cues: soloCues)
        #expect(afterShrinkEnd == soloCues)

        // 4. Growing into open room moves ONLY the requested edge and enforces minimumDuration.
        let grownLeading = try applyTrim(block: shortBlock, kind: .trimLeading, rawEditorDelta: -a11yStep, cues: soloCues)
        #expect(abs(grownLeading[0].start - 3.5) < 0.0001)
        #expect(abs(grownLeading[0].end - 4.25) < 0.0001)

        let grownTrailing = try applyTrim(block: shortBlock, kind: .trimTrailing, rawEditorDelta: a11yStep, cues: soloCues)
        #expect(abs(grownTrailing[0].start - 4.0) < 0.0001)
        #expect(abs(grownTrailing[0].end - 4.75) < 0.0001)

        // 5. Normal cue trimmed past minimumDuration clamps ONLY the moving edge.
        let normalCue = ZoomCue(start: 2.0, end: 5.0)
        let normalBlock = StudioLaneBlock(item: normalCue, editorStart: 2.0, editorEnd: 5.0)
        let normalLeading = try applyTrim(block: normalBlock, kind: .trimLeading, rawEditorDelta: 2.8, cues: [normalCue])
        #expect(abs(normalLeading[0].start - 4.5) < 0.0001)
        #expect(abs(normalLeading[0].end - 5.0) < 0.0001)

        let normalTrailing = try applyTrim(block: normalBlock, kind: .trimTrailing, rawEditorDelta: -2.8, cues: [normalCue])
        #expect(abs(normalTrailing[0].start - 2.0) < 0.0001)
        #expect(abs(normalTrailing[0].end - 2.5) < 0.0001)
    }

    @Test @MainActor func zeroDeltaMovePreservesAndRestoresCutOverhangingZoomCue() throws {
        // Source zoom 3..7 s; first clip trimmed to start at source 5 s (5..15 s at 1x -> editor 0..10 s).
        let clipTimeline = RecordingClipTimeline(segments: [
            RecordingClipSegment(sourceStart: 5, sourceEnd: 15, speed: 1),
        ])
        let sourceDuration: TimeInterval = 15
        let original = ZoomCue(start: 3, end: 7)
        let originalCues = [original]

        // Visible editor block is 0..2 s.
        let slices = clipTimeline.slices(overlapping: original.start, sourceEnd: original.end)
        let block = StudioLaneBlock(
            item: original,
            editorStart: try #require(slices.first).editorStart,
            editorEnd: try #require(slices.last).editorEnd
        )
        #expect(abs(block.editorStart - 0) < 0.0001)
        #expect(abs(block.editorEnd - 2) < 0.0001)

        // Dragging straight up (vertical >= 3 pt, horizontal delta == 0) keeps source 3..7 s intact
        // so cues compare equal and the project is not marked edited.
        let zeroMove = StudioBlockEdit(base: block, kind: .move, delta: 0, verticalTranslation: -5)
        let resolvedZero = studioMovedZoomCue(for: zeroMove, clipTimeline: clipTimeline)
        let placedZero = try #require(studioPlaceMovedZoomCue(resolvedZero, in: originalCues, sourceDuration: sourceDuration))
        #expect(placedZero == originalCues)
        #expect(placedZero[0].start == 3 && placedZero[0].end == 7)

        // Moving away (+2 s -> source 7..9 s) and returning to delta == 0 restores the original 3..7 s cue.
        let movedAway = studioMovedZoomCue(
            for: StudioBlockEdit(base: block, kind: .move, delta: 2),
            clipTimeline: clipTimeline
        )
        let placedAway = try #require(studioPlaceMovedZoomCue(movedAway, in: originalCues, sourceDuration: sourceDuration))
        #expect(abs(placedAway[0].start - 7) < 0.0001 && abs(placedAway[0].end - 9) < 0.0001)

        let returnedToStart = studioMovedZoomCue(
            for: StudioBlockEdit(base: block, kind: .move, delta: 0),
            clipTimeline: clipTimeline
        )
        let placedBack = try #require(studioPlaceMovedZoomCue(returnedToStart, in: placedAway, sourceDuration: sourceDuration))
        #expect(placedBack == originalCues)
        #expect(placedBack[0].start == 3 && placedBack[0].end == 7)

        // Fractional source times (frames 12..43 at 30 fps, clip trimmed to start at 1 s):
        // zero-delta move must preserve both endpoints bit-for-bit without ULP drift
        // (`start + (end - start)` differs from `end` by 1 ULP for 12/30 and 43/30).
        let fractionalTimeline = RecordingClipTimeline(segments: [
            RecordingClipSegment(sourceStart: 1, sourceEnd: 10, speed: 1),
        ])
        let fractionalCue = ZoomCue(start: 12.0 / 30.0, end: 43.0 / 30.0)
        #expect(fractionalCue.start + fractionalCue.duration != fractionalCue.end)
        let fractionalCues = [fractionalCue]
        let fractionalSlices = fractionalTimeline.slices(overlapping: fractionalCue.start, sourceEnd: fractionalCue.end)
        let fractionalBlock = StudioLaneBlock(
            item: fractionalCue,
            editorStart: try #require(fractionalSlices.first).editorStart,
            editorEnd: try #require(fractionalSlices.last).editorEnd
        )
        let resolvedFractionalZero = studioMovedZoomCue(
            for: StudioBlockEdit(base: fractionalBlock, kind: .move, delta: 0, verticalTranslation: -5),
            clipTimeline: fractionalTimeline
        )
        let placedFractionalZero = try #require(studioPlaceMovedZoomCue(
            resolvedFractionalZero,
            in: fractionalCues,
            sourceDuration: 10
        ))
        #expect(placedFractionalZero == fractionalCues)
        #expect(placedFractionalZero[0].start == fractionalCue.start)
        #expect(placedFractionalZero[0].end == fractionalCue.end)
    }

    // MARK: - Drawn drafts land exactly where shown

    @Test @MainActor func draftRangeAndSourceSpanLandExactlyWhereDrawnAcrossSpeedChanges() throws {
        // Clip 1: 0..10 s at 1x (editor 0..10 s).
        // Clip 2: 15..25 s at 2x (editor 10..15 s; 10..15 s source was cut out).
        let clipTimeline = RecordingClipTimeline(segments: [
            RecordingClipSegment(sourceStart: 0, sourceEnd: 10, speed: 1),
            RecordingClipSegment(sourceStart: 15, sourceEnd: 25, speed: 2),
        ])
        let sourceDuration: TimeInterval = 25
        let existingID = UUID()
        let spans = [StudioLaneSpan(id: existingID, editorStart: 12, editorEnd: 14)]
        let occupiedSource: [ClosedRange<TimeInterval>] = [19...23]
        let minimum: TimeInterval = 0.5

        // 1. Short forward drag just before a neighbour on the 2x clip: grows to minimumLength
        // by pushing backward from the gap ceiling (12), landing at 11.5...12.0.
        let gap = try #require(studioGap(around: 11.8, spans: spans, duration: clipTimeline.duration))
        #expect(gap == 0...12)
        let draft = try #require(studioDraftRange(anchor: 11.8, pointer: 11.9, gap: gap, minimumLength: minimum))
        #expect(abs(draft.lowerBound - 11.5) < 0.0001)
        #expect(abs(draft.upperBound - 12.0) < 0.0001)

        // Commit through studioDrawnSourceSpan and map back to editor time: must match draft exactly.
        let sourceSpan = try #require(studioDrawnSourceSpan(
            for: draft,
            clipTimeline: clipTimeline,
            sourceDuration: sourceDuration,
            among: occupiedSource,
            minimum: minimum
        ))
        #expect(abs(sourceSpan.lowerBound - 18.0) < 0.0001)
        #expect(abs(sourceSpan.upperBound - 19.0) < 0.0001)

        let landedSlices = clipTimeline.slices(overlapping: sourceSpan.lowerBound, sourceEnd: sourceSpan.upperBound)
        let landedFirst = try #require(landedSlices.first)
        let landedLast = try #require(landedSlices.last)
        #expect(abs(landedFirst.editorStart - draft.lowerBound) < 0.0001)
        #expect(abs(landedLast.editorEnd - draft.upperBound) < 0.0001)

        // 2. Backward drag spanning the 1x/2x boundary lands at the exact drawn range.
        let crossDraft = try #require(studioDraftRange(anchor: 11.0, pointer: 9.0, gap: gap, minimumLength: minimum))
        #expect(abs(crossDraft.lowerBound - 9.0) < 0.0001)
        #expect(abs(crossDraft.upperBound - 11.0) < 0.0001)

        let crossSource = try #require(studioDrawnSourceSpan(
            for: crossDraft,
            clipTimeline: clipTimeline,
            sourceDuration: sourceDuration,
            among: occupiedSource,
            minimum: minimum
        ))
        let crossSlices = clipTimeline.slices(overlapping: crossSource.lowerBound, sourceEnd: crossSource.upperBound)
        #expect(abs((try #require(crossSlices.first).editorStart) - crossDraft.lowerBound) < 0.0001)
        #expect(abs((try #require(crossSlices.last).editorEnd) - crossDraft.upperBound) < 0.0001)

        // 3. A gap narrower than minimumLength produces no draft, and pressing inside a block has no gap.
        #expect(studioGap(around: 13.0, spans: spans, duration: clipTimeline.duration) == nil)
        let tinyGap: ClosedRange<TimeInterval> = 14...14.3
        #expect(studioDraftRange(anchor: 14.1, pointer: 14.2, gap: tinyGap, minimumLength: minimum) == nil)

        // 4. A hidden cue in the cut-out 10..15 source stretch acts as an editor-time barrier at
        // the cut (10.0), so both the draft and the committed block stop at 10.0 and land identically.
        let hiddenCue = ZoomCue(start: 10, end: 15)
        let visibleCue = ZoomCue(id: existingID, start: 19, end: 23)
        let allCues = [hiddenCue, visibleCue]
        let occupiedSpans = studioOccupiedLaneSpans(cues: allCues, clipTimeline: clipTimeline)
        let hiddenOccupied = allCues.map { $0.start...$0.end }

        // Forward draw from 9.0 across the cut toward 11.0 stops at 10.0 and commits to exact 9..10.
        let beforeCutGap = try #require(studioGap(around: 9.0, toward: 11.0, spans: occupiedSpans, duration: clipTimeline.duration))
        #expect(beforeCutGap == 0...10)
        let beforeCutDraft = try #require(studioDraftRange(anchor: 9.0, pointer: 11.0, gap: beforeCutGap, minimumLength: minimum))
        #expect(abs(beforeCutDraft.lowerBound - 9.0) < 0.0001)
        #expect(abs(beforeCutDraft.upperBound - 10.0) < 0.0001)

        let beforeCutSource = try #require(studioDrawnSourceSpan(
            for: beforeCutDraft,
            clipTimeline: clipTimeline,
            sourceDuration: sourceDuration,
            among: hiddenOccupied,
            minimum: minimum
        ))
        #expect(abs(beforeCutSource.lowerBound - 9.0) < 0.0001)
        #expect(abs(beforeCutSource.upperBound - 10.0) < 0.0001)
        let beforeCutSlices = clipTimeline.slices(overlapping: beforeCutSource.lowerBound, sourceEnd: beforeCutSource.upperBound)
        #expect(abs((try #require(beforeCutSlices.first).editorStart) - beforeCutDraft.lowerBound) < 0.0001)
        #expect(abs((try #require(beforeCutSlices.last).editorEnd) - beforeCutDraft.upperBound) < 0.0001)

        // Backward draw from 11.0 across the cut toward 9.0 stops at 10.0 and commits to exact 10..11 (source 15..17).
        let afterCutGap = try #require(studioGap(around: 11.0, toward: 9.0, spans: occupiedSpans, duration: clipTimeline.duration))
        #expect(afterCutGap == 10...12)
        let afterCutDraft = try #require(studioDraftRange(anchor: 11.0, pointer: 9.0, gap: afterCutGap, minimumLength: minimum))
        #expect(abs(afterCutDraft.lowerBound - 10.0) < 0.0001)
        #expect(abs(afterCutDraft.upperBound - 11.0) < 0.0001)
        let afterCutSource = try #require(studioDrawnSourceSpan(
            for: afterCutDraft,
            clipTimeline: clipTimeline,
            sourceDuration: sourceDuration,
            among: hiddenOccupied,
            minimum: minimum
        ))
        #expect(abs(afterCutSource.lowerBound - 15.0) < 0.0001)
        #expect(abs(afterCutSource.upperBound - 17.0) < 0.0001)
        let afterCutSlices = clipTimeline.slices(overlapping: afterCutSource.lowerBound, sourceEnd: afterCutSource.upperBound)
        #expect(abs((try #require(afterCutSlices.first).editorStart) - afterCutDraft.lowerBound) < 0.0001)
        #expect(abs((try #require(afterCutSlices.last).editorEnd) - afterCutDraft.upperBound) < 0.0001)

        // Moving a 2 s cue from editor 2..4 to 8..10 against the hidden zoom at cut 10.0 maps the
        // trailing edge to clip 1's end (10.0), not clip 2's start (15.0), so it parks cleanly at 8..10.
        let movingCue = ZoomCue(start: 2, end: 4)
        let moveSpans = studioOccupiedLaneSpans(cues: [movingCue, hiddenCue, visibleCue], clipTimeline: clipTimeline)
        let moveDelta = StudioLaneOverlap.forbidden(spans: moveSpans).clampedDelta(
            10,
            blockID: movingCue.id,
            editorStart: 2,
            editorEnd: 4,
            kind: .move,
            duration: clipTimeline.duration
        )
        #expect(abs(moveDelta - 6.0) < 0.0001)
        let movedAtCut = studioMovedSourceRange(
            clipTimeline: clipTimeline,
            editorStart: 2 + moveDelta,
            editorLength: 2
        )
        #expect(abs(movedAtCut.start - 8.0) < 0.0001)
        #expect(abs(movedAtCut.end - 10.0) < 0.0001)
        let movedAtCutSlices = clipTimeline.slices(overlapping: movedAtCut.start, sourceEnd: movedAtCut.end)
        #expect(abs((try #require(movedAtCutSlices.first).editorStart) - 8.0) < 0.0001)
        #expect(abs((try #require(movedAtCutSlices.last).editorEnd) - 10.0) < 0.0001)
    }

    // MARK: - Clip strip tidy-ups

    @Test @MainActor func clipStripShowsTitleOnlyWhenSelectedOrHoveredAndSkipsNarrowClipBadges() {
        let control = RecordingClipTimelineControl(frame: NSRect(x: 0, y: 0, width: 200, height: 52))
        let store = RecordingTimelineThumbnailStore()
        // First clip is 0.12 s at 8x -> 0.015 s editor out of 10.015 s -> < 1 pt wide,
        // so rect.insetBy(dx: 12, dy: 5) produces a null rect (8c3a2e0 regression).
        let narrowSpedUp = RecordingClipSegment(sourceStart: 0, sourceEnd: 0.12, speed: 8)
        let mainClip = RecordingClipSegment(sourceStart: 0.12, sourceEnd: 10.12, speed: 1)
        let timeline = RecordingClipTimeline(segments: [narrowSpedUp, mainClip])

        control.update(
            timeline: timeline,
            sourceDuration: 10.12,
            thumbnails: store,
            selectedClipID: nil,
            playheadTime: 0
        )

        // Unselected & unhovered clip does not show its title, even when wide.
        let wideRect = CGRect(x: 0, y: 0, width: 120, height: 48)
        let narrowRect = CGRect(x: 0, y: 0, width: 40, height: 48)
        #expect(!control.showsTitle(on: mainClip, in: wideRect))

        // Selecting the clip reveals its title when wide, still hides it when narrow.
        control.update(
            timeline: timeline,
            sourceDuration: 10.12,
            thumbnails: store,
            selectedClipID: mainClip.id,
            playheadTime: 0
        )
        #expect(control.showsTitle(on: mainClip, in: wideRect))
        #expect(!control.showsTitle(on: mainClip, in: narrowRect))
        #expect(!control.showsTitle(on: narrowSpedUp, in: wideRect))

        // Speed badge formatting.
        #expect(RecordingClipSegment.speedTitle(1) == "1×")
        #expect(RecordingClipSegment.speedTitle(1.5) == "1.5×")
        #expect(RecordingClipSegment.speedTitle(8) == "8×")

        // Drawing the control with the narrow sped-up clip selected must not crash on null inset rect.
        control.update(
            timeline: timeline,
            sourceDuration: 10.12,
            thumbnails: store,
            selectedClipID: narrowSpedUp.id,
            playheadTime: 0
        )
        let rep = control.bitmapImageRepForCachingDisplay(in: control.bounds)
        #expect(rep != nil)
        if let rep {
            control.cacheDisplay(in: control.bounds, to: rep)
        }
    }

    // MARK: - Playhead flag grab offset

    @Test @MainActor func grabbingExpandedEndFlagPreservesEndTimeWithoutJump() {
        // 611 pt track with a 9 s recording: stem is at x = 611, expanded flag center is 28 pt left (583).
        let scale = StudioTimelineScale(viewportWidth: 611, duration: 9, zoom: 1)
        var grabOffset: CGFloat?

        let onPress = scale.playheadDragTime(
            locationX: 583,
            startX: 583,
            stemX: 611,
            grabOffset: &grabOffset,
            scrollX: 0
        )
        #expect(grabOffset == -28)
        #expect(abs(onPress - 9.0) < 0.0001)

        // Dragging 61.1 pt left from the flag center moves 0.9 s left from the end (8.1 s).
        let afterDrag = scale.playheadDragTime(
            locationX: 583 - 61.1,
            startX: 583,
            stemX: 611,
            grabOffset: &grabOffset,
            scrollX: 0
        )
        #expect(abs(afterDrag - 8.1) < 0.0001)
    }

    // MARK: - Saved zoom cue normalization

    @Test @MainActor func normalizingSavedZoomCuesDeduplicatesIDsDropsInvertedRangesAndTrimsOverlaps() {
        let sharedID = UUID()
        let raw: [ZoomCue] = [
            ZoomCue(id: sharedID, start: 5, end: 4),           // inverted -> dropped
            ZoomCue(id: sharedID, start: 2, end: 2),           // empty -> dropped
            ZoomCue(id: sharedID, start: .nan, end: 3),        // non-finite -> dropped
            ZoomCue(id: sharedID, start: 1, end: 4, zoom: 9),  // valid, zoom clamped to 4
            ZoomCue(id: sharedID, start: 3, end: 6),           // duplicate ID + overlaps 1..4 -> new ID, trimmed to 4..6
            ZoomCue(start: 8, end: 15),                        // past sourceDuration 10 -> clamped to 8..10
        ]

        let normalized = studioNormalizedZoomCues(raw, sourceDuration: 10)
        #expect(normalized.count == 3)
        #expect(Set(normalized.map(\.id)).count == 3)
        #expect(normalized[0].start == 1 && normalized[0].end == 4 && normalized[0].zoom == 4)
        #expect(normalized[1].start == 4 && normalized[1].end == 6)
        #expect(normalized[2].start == 8 && normalized[2].end == 10)
        #expect(normalized.allSatisfy { $0.end > $0.start })
    }
}

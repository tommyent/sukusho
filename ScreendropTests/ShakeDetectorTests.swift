import AppKit
import CoreGraphics
import Foundation
import Testing

@Suite
struct ShakeDetectorTests {
    /// Feeds a side-to-side wave sampled at `rate` per second; the times it fired.
    private func fires(hz: Double, amplitude: CGFloat, seconds: Double, rate: Double = 120,
                       detector: inout ShakeDetector) -> [TimeInterval] {
        var times: [TimeInterval] = []
        for step in 0...Int(seconds * rate) {
            let time = Double(step) / rate
            let x = 500 + amplitude * CGFloat(sin(2 * .pi * hz * time))
            if detector.add(x: x, time: time) { times.append(time) }
        }
        return times
    }

    private func fires(hz: Double, amplitude: CGFloat, seconds: Double, rate: Double = 120) -> [TimeInterval] {
        var detector = ShakeDetector()
        return fires(hz: hz, amplitude: amplitude, seconds: seconds, rate: rate, detector: &detector)
    }

    @Test func aBriskShakeFiresOnItsThirdTurn() throws {
        // Out and back 4 times a second, 80 points wide: it turns at 0.19, 0.31 and 0.44 s,
        // and the last turn counts once the pointer is half a stroke back.
        let first = try #require(fires(hz: 4, amplitude: 40, seconds: 1).first)
        #expect(first > 0.44 && first < 0.55)
    }

    @Test func aSmallSlowShakeStillCounts() {
        // 60-point strokes at 2.5 Hz: three turns 0.2 s apart.
        #expect(!fires(hz: 2.5, amplitude: 30, seconds: 1).isEmpty)
    }

    @Test func coarseSamplesStillCount() {
        // A busy Mac or VM may deliver drag events at 30 a second.
        #expect(!fires(hz: 4, amplitude: 50, seconds: 1, rate: 30).isEmpty)
    }

    @Test func slowSwayingIsAimingNotShaking() {
        #expect(fires(hz: 1.5, amplitude: 80, seconds: 3).isEmpty)
    }

    @Test func jitterAndSmallCorrectionsNeverCount() {
        // 30-point strokes, however fast, stay under the 40-point stroke.
        #expect(fires(hz: 8, amplitude: 15, seconds: 3).isEmpty)
        #expect(fires(hz: 5, amplitude: 19, seconds: 3).isEmpty)
    }

    @Test func aStraightDragNeverCounts() {
        var detector = ShakeDetector()
        let fired = (0...120).contains { step in
            detector.add(x: CGFloat(step) * 8, time: Double(step) / 120)
        }
        #expect(!fired)
    }

    @Test func aPauseStartsTheCountOver() {
        var detector = ShakeDetector()
        // Out, back, out: two turns.
        let strokes: [(CGFloat, TimeInterval)] = [(0, 0), (60, 0.08), (0, 0.16), (60, 0.24)]
        #expect(!strokes.contains { detector.add(x: $0.0, time: $0.1) })
        // Held still past the window, then two more turns: never three in a row.
        let later: [(CGFloat, TimeInterval)] = [(60, 0.9), (0, 0.98), (60, 1.06), (0, 1.14)]
        #expect(!later.contains { detector.add(x: $0.0, time: $0.1) })
    }

    @Test func turnsSpreadOverMoreThanTheWindowDontCount() {
        var detector = ShakeDetector()
        // Each stroke takes 0.3 s: the three turns span 0.6 s.
        let points: [(CGFloat, TimeInterval)] = (0...8).flatMap { stroke -> [(CGFloat, TimeInterval)] in
            let from: CGFloat = stroke.isMultiple(of: 2) ? 0 : 100
            let to: CGFloat = 100 - from
            return (0..<10).map { step in
                (from + (to - from) * CGFloat(step) / 10, Double(stroke) * 0.3 + Double(step) * 0.03)
            }
        }
        #expect(!points.contains { detector.add(x: $0.0, time: $0.1) })
    }

    @Test func firingStartsTheCountOver() {
        var detector = ShakeDetector()
        // A 4 Hz shake turns every 0.125 s, so a second shake needs three more turns.
        let times = fires(hz: 4, amplitude: 40, seconds: 1.2, detector: &detector)
        #expect(times.count == 2)
        if times.count == 2 { #expect(times[1] - times[0] >= 0.375 - 0.01) }
    }

    @Test func galleriesNeedTwoOrMoreReadableImagesAndAWorkerThatHasThem() {
        let images = ["a.png", "b.JPG", "c.heic"].map { URL(fileURLWithPath: "/tmp/\($0)") }
        #expect(ShakeShelfFiles.canShareGallery(images, workerSupportsGalleries: true))
        #expect(!ShakeShelfFiles.canShareGallery(images, workerSupportsGalleries: false))
        #expect(!ShakeShelfFiles.canShareGallery(Array(images.prefix(1)), workerSupportsGalleries: true))
        let mixed = images + [URL(fileURLWithPath: "/tmp/notes.pdf")]
        #expect(!ShakeShelfFiles.canShareGallery(mixed, workerSupportsGalleries: true))
        let withMovie = images + [URL(fileURLWithPath: "/tmp/clip.mov")]
        #expect(!ShakeShelfFiles.canShareGallery(withMovie, workerSupportsGalleries: true))
        let noExtension = images + [URL(fileURLWithPath: "/tmp/README")]
        #expect(!ShakeShelfFiles.canShareGallery(noExtension, workerSupportsGalleries: true))
        let tooMany = (0...CloudGalleryAPI.maxImages).map { URL(fileURLWithPath: "/tmp/\($0).png") }
        #expect(!ShakeShelfFiles.canShareGallery(tooMany, workerSupportsGalleries: true))
    }

    /// What a tile reads from a drop: the files, in the drag's order, and nothing that isn't a file.
    @Test func aDropGivesItsFilesInOrderAndNothingElse() {
        let board = NSPasteboard(name: .init("SukushoShelfTest-\(UUID().uuidString)"))
        defer { board.releaseGlobally() }
        #expect(ShakeShelfFiles.fileURLs(on: board).isEmpty)

        let files = ["one.png", "two with space.jpg", "three.pdf"].map { URL(fileURLWithPath: "/tmp/SukushoShelfTest/\($0)") }
        board.clearContents()
        #expect(board.writeObjects(files.map { $0 as NSURL } + [NSURL(string: "https://example.com/page")!, "some text" as NSString]))
        #expect(ShakeShelfFiles.fileURLs(on: board).map(\.path) == files.map(\.path))

        // Text and a web address alone are no files.
        board.clearContents()
        #expect(board.writeObjects([NSURL(string: "https://example.com/page")!, "some text" as NSString]))
        #expect(ShakeShelfFiles.fileURLs(on: board).isEmpty)
    }

    @Test func optionSaveDistinguishesIntentionalOptionClickFromVoiceOver() {
        #expect(ShakeShelfFiles.wantsFolderPicker(eventType: .leftMouseUp, modifiers: .option))
        #expect(ShakeShelfFiles.wantsFolderPicker(eventType: .leftMouseDown, modifiers: .option))
        // Plain click, keyboard activation, VoiceOver (Control-Option-Space), and AXPress (nil event) stay ordinary Save.
        #expect(!ShakeShelfFiles.wantsFolderPicker(eventType: .leftMouseUp, modifiers: []))
        #expect(!ShakeShelfFiles.wantsFolderPicker(eventType: .leftMouseUp, modifiers: [.control, .option]))
        #expect(!ShakeShelfFiles.wantsFolderPicker(eventType: .keyDown, modifiers: [.control, .option]))
        #expect(!ShakeShelfFiles.wantsFolderPicker(eventType: .keyDown, modifiers: .option))
        #expect(!ShakeShelfFiles.wantsFolderPicker(eventType: nil, modifiers: .option))

        // Explicit keyboard route for Save to Folder… is ⇧⌘S only.
        #expect(ShakeShelfFiles.isSaveToFolderShortcut(eventType: .keyDown, characters: "S", modifiers: [.command, .shift]))
        #expect(ShakeShelfFiles.isSaveToFolderShortcut(eventType: .keyDown, characters: "s", modifiers: [.command, .shift]))
        #expect(!ShakeShelfFiles.isSaveToFolderShortcut(eventType: .keyDown, characters: "s", modifiers: [.command]))
        #expect(!ShakeShelfFiles.isSaveToFolderShortcut(eventType: .keyDown, characters: " ", modifiers: [.control, .option]))
        #expect(!ShakeShelfFiles.isSaveToFolderShortcut(eventType: .keyUp, characters: "s", modifiers: [.command, .shift]))
    }

    @Test func shelfPillFrameInsetsMarginAndKeepsDragOwnershipAcrossGaps() {
        let bounds = CGRect(x: 0, y: 0, width: 420, height: 138)
        #expect(ShakeShelfDrop.pillFrame(in: bounds, margin: 12) == CGRect(x: 12, y: 12, width: 396, height: 114))
        // Degenerate bounds smaller than twice the margin fall back unchanged.
        let tiny = CGRect(x: 0, y: 0, width: 10, height: 10)
        #expect(ShakeShelfDrop.pillFrame(in: tiny, margin: 12) == tiny)

        // Over a tile: copy when the source allows it, so macOS shows the `+` badge.
        #expect(ShakeShelfDrop.dragOperation(overTile: true, sourceMask: .every) == .copy)
        #expect(ShakeShelfDrop.dragOperation(overTile: true, sourceMask: [.copy, .move]) == .copy)
        #expect(ShakeShelfDrop.dragOperation(overTile: true, sourceMask: [.generic]) == .generic)
        #expect(ShakeShelfDrop.dragOperation(overTile: true, sourceMask: [.move]) == .move)

        // Over the pill's inset, tile gaps or caption: non-empty `.generic` keeps the shelf as the sole
        // destination without showing the `+` badge, so Finder behind the shelf never lights up.
        #expect(ShakeShelfDrop.dragOperation(overTile: false, sourceMask: .every) == .generic)
        #expect(ShakeShelfDrop.dragOperation(overTile: false, sourceMask: [.copy, .generic]) == .generic)
        #expect(ShakeShelfDrop.dragOperation(overTile: false, sourceMask: [.copy]) == .copy)
        #expect(ShakeShelfDrop.dragOperation(overTile: false, sourceMask: [.move]) == .move)

        // An empty source mask accepts nothing.
        #expect(ShakeShelfDrop.dragOperation(overTile: true, sourceMask: []) == [])
        #expect(ShakeShelfDrop.dragOperation(overTile: false, sourceMask: []) == [])
    }

    @Test func theStepsCardOpensWhereThereIsRoomAndTheTrayMovesOnlyWhenThereIsNone() {
        let bounds = CGRect(x: 0, y: 0, width: 1000, height: 800), steps = CGSize(width: 300, height: 400)
        func place(_ x: CGFloat, _ bounds: CGRect) -> (tray: CGRect, steps: CGRect) {
            ShakeShelfDrop.stepsPlace(tray: CGRect(x: x, y: 500, width: 400, height: 280), steps: steps, in: bounds, margin: 20)
        }
        // The frames overlap by their margins, so that the glass stands 10 pt apart.
        let left = place(500, bounds)
        #expect(left.tray.minX == 500 && left.steps == CGRect(x: 230, y: 380, width: 300, height: 400))
        let right = place(100, bounds)
        #expect(right.tray.minX == 100 && right.steps == CGRect(x: 470, y: 380, width: 300, height: 400))
        // Room on neither side: the tray moves the shorter way, and both are on the screen.
        let narrow = CGRect(x: 0, y: 0, width: 700, height: 800)
        let toTheRight = place(200, narrow)
        #expect(toTheRight.tray.minX == 270 && toTheRight.steps.minX == 0)
        let toTheLeft = place(60, narrow)
        #expect(toTheLeft.tray.minX == 30 && toTheLeft.steps.maxX == 700)
        // Taller than what is left below the tray's top: up, not off the screen.
        #expect(ShakeShelfDrop.stepsPlace(tray: CGRect(x: 500, y: 20, width: 400, height: 280), steps: steps, in: bounds, margin: 20).steps.minY == 0)
    }

    @Test func shelfHoverHitTestingAndCaptionTrackTargetedTile() {
        let tiles = [
            CGRect(x: 10, y: 32, width: 88, height: 72),
            CGRect(x: 106, y: 32, width: 88, height: 72),
            CGRect(x: 202, y: 32, width: 88, height: 72),
            CGRect(x: 298, y: 32, width: 88, height: 72),
        ]
        #expect(ShakeShelfDrop.tileIndex(at: CGPoint(x: 54, y: 68), in: tiles) == 0)
        #expect(ShakeShelfDrop.tileIndex(at: CGPoint(x: 150, y: 68), in: tiles) == 1)
        #expect(ShakeShelfDrop.tileIndex(at: CGPoint(x: 246, y: 68), in: tiles) == 2)
        #expect(ShakeShelfDrop.tileIndex(at: CGPoint(x: 342, y: 68), in: tiles) == 3)
        // Gaps between tiles, inset border, and caption strip select no tile.
        #expect(ShakeShelfDrop.tileIndex(at: CGPoint(x: 102, y: 68), in: tiles) == nil)
        #expect(ShakeShelfDrop.tileIndex(at: CGPoint(x: 4, y: 68), in: tiles) == nil)
        #expect(ShakeShelfDrop.tileIndex(at: CGPoint(x: 54, y: 16), in: tiles) == nil)

        // Caption identifies the hovered button and clears back to the default when hover leaves.
        #expect(ShakeShelfDrop.caption(fileNames: ["shot.png"], targetedTitle: "Optimize", targetedIsShare: false,
                                       offersShare: true, isUploading: false) == "Optimize · shot.png")
        #expect(ShakeShelfDrop.caption(fileNames: ["shot.png"], targetedTitle: "Share…", targetedIsShare: true,
                                       offersShare: true, isUploading: false) == "Share… · shot.png · ⌥ skips options")
        #expect(ShakeShelfDrop.caption(fileNames: ["a.png", "b.png"], targetedTitle: "WebP", targetedIsShare: false,
                                       offersShare: true, isUploading: false) == "WebP · 2 files")
        #expect(ShakeShelfDrop.caption(fileNames: ["shot.png"], targetedTitle: nil, targetedIsShare: false,
                                       offersShare: true, isUploading: false) == "shot.png · ⌥ skips options")
        #expect(ShakeShelfDrop.caption(fileNames: ["shot.png"], targetedTitle: nil, targetedIsShare: false,
                                       offersShare: false, isUploading: true) == "shot.png · still uploading the last ones")
    }
}

import CoreGraphics
import Foundation
import ImageIO
import Testing

private final class OffsetFixtureBundle: NSObject {}

/// 600x400 crops of Wikipedia's "Scroll" article (CC BY-SA 4.0), corpus page
/// fresh-wikipedia: frame 4 is frame 3 scrolled 180 px, frame 25 is 3,000 px on.
@Suite struct ScrollingOffsetTests {
    private func frame(_ index: Int) throws -> (pixels: [UInt8], width: Int, height: Int) {
        let url = try #require(Bundle(for: OffsetFixtureBundle.self).url(forResource: "wikipedia-scroll-\(index)", withExtension: "png"))
        let image = try #require(CGImageSourceCreateWithURL(url as CFURL, nil).flatMap { CGImageSourceCreateImageAtIndex($0, 0, nil) })
        let pixels = try #require(ScrollingCapturePixels.bytes(of: image, in: CGColorSpace(name: CGColorSpace.sRGB)!))
        return (pixels, image.width, image.height)
    }

    @Test("The verifier accepts the true offset and rejects it one or two pixels off")
    func verifierIsExact() throws {
        let last = try frame(3), new = try frame(4)
        func verified(_ candidate: Int) -> Int? {
            ScrollingCaptureOffsetVerifier.verifiedOffset(candidate: candidate, from: last.pixels, to: new.pixels,
                width: last.width, height: last.height, ignoredTrailingColumns: 0)?.offset
        }
        #expect(verified(180) == 180)
        // Each tries its candidate ±2: 181...185 and 175...179.
        #expect(verified(183) == nil)
        #expect(verified(177) == nil)
    }

    @Test("The stitcher trims on the second upward frame, not the first")
    func stitcherTrimsOnSecondUpwardFrame() async throws {
        let top = try frame(3), lower = try frame(4)
        let stitcher = try #require(ScrollingCaptureFrameStitcher(firstFrame: top.pixels,
            width: top.width, height: top.height, ignoredTrailingColumns: 0))
        #expect(await stitcher.add(lower.pixels).placement == .appended(180))
        #expect(await stitcher.add(top.pixels).placement == .upward(-180))
        #expect(await stitcher.stitchedHeight == top.height + 180)
        #expect(await stitcher.add(top.pixels).placement == .trimmed(-180))
        #expect(await stitcher.stitchedHeight == top.height)
        #expect(await stitcher.makeImage() == top.pixels)
    }

    @Test("A frame that differs only in the ignored trailing columns repeats the view")
    func sameViewIgnoresTrailingColumns() throws {
        let view = try frame(3)
        var scrollBar = view.pixels
        for y in 0..<view.height { scrollBar[(y * view.width + view.width - 2) * 4] ^= 0xFF }
        func same(_ other: [UInt8], ignoring trailing: Int) -> Bool {
            ScrollingCaptureOffsetVerifier.sameView(view.pixels, other, width: view.width, height: view.height,
                                                    ignoredTrailingColumns: trailing)
        }
        #expect(same(scrollBar, ignoring: 8))
        #expect(!same(scrollBar, ignoring: 0))
        #expect(!same(try frame(4).pixels, ignoring: 8))
    }

    /// `height` rows from `top` of a page whose rows repeat every 20 rows, apart from the first 8
    /// columns, which number each repeat: log lines alike but for a counter.
    private func logFrame(top: Int, height: Int = 400) -> [UInt8] {
        let width = 64
        var pixels = [UInt8](repeating: 255, count: width * height * 4)
        for y in 0..<height {
            let row = top + y
            for x in 0..<width {
                let value = UInt8(truncatingIfNeeded: x < 8 ? (row / 20) * 37 + x * 11 : (row % 20) * 13 + x * 7)
                pixels.replaceSubrange(((y * width + x) * 4)..<((y * width + x) * 4 + 3), with: [value, value, value])
            }
        }
        return pixels
    }

    @Test("On repeating rows, a candidate a whole repeat off falls back to the last step")
    func lastStepRescuesRepeatAlias() async throws {
        let stitcher = try #require(ScrollingCaptureFrameStitcher(firstFrame: logFrame(top: 0), width: 64, height: 400,
                                                                  ignoredTrailingColumns: 0))
        #expect(await stitcher.place(logFrame(top: 40), candidate: 40) == .appended(40))
        // Three repeats off: most strips agree there, but no row matches whole, so the verifier refuses it.
        #expect(await stitcher.place(logFrame(top: 80), candidate: -20) == .appended(40))
        #expect(await stitcher.makeImage() == logFrame(top: 0, height: 480))
        // Before any step there's nothing to fall back on: the same candidate is refused.
        let fresh = try #require(ScrollingCaptureFrameStitcher(firstFrame: logFrame(top: 0), width: 64, height: 400,
                                                               ignoredTrailingColumns: 0))
        #expect(await fresh.place(logFrame(top: 40), candidate: -20) == .skipped)
    }

    /// 80 x 400: columns 0-23 and 56-79 pinned (a sidebar each side, the same in every frame),
    /// 24-55 the page from row `top`. Each has blank rows, as text lines do.
    private func pinnedFrame(top: Int, change: Bool = false) -> [UInt8] {
        let width = 80, height = 400
        var pixels = [UInt8](repeating: 255, count: width * height * 4)
        for y in 0..<height {
            let row = top + y
            for x in 0..<width {
                let pinned = x < 24 || x >= 56
                guard pinned ? y % 10 < 5 : row % 8 < 6 else { continue }
                var value = UInt8(truncatingIfNeeded: pinned ? y * 7 + x * 13 : row * 29 + x * 3)
                if change, !pinned, y < 40 { value ^= 0x55 }
                pixels.replaceSubrange(((y * width + x) * 4)..<((y * width + x) * 4 + 3), with: [value, value, value])
            }
        }
        return pixels
    }

    @Test("Pinned side columns can't pass a moved page as unmoved when another offset fits more rows")
    func pinnedColumnsDontHideMotion() async throws {
        let stitcher = try #require(ScrollingCaptureFrameStitcher(firstFrame: pinnedFrame(top: 0), width: 80, height: 400,
                                                                  ignoredTrailingColumns: 0))
        // Vision's whole-frame fallback says 0 (the pinned columns); the bands that saw the page say 40.
        #expect(ScrollingCaptureOffsetVerifier.verifiedOffset(candidate: 0, from: pinnedFrame(top: 0),
            to: pinnedFrame(top: 40), width: 80, height: 400, ignoredTrailingColumns: 0)?.offset == 0)
        #expect(await stitcher.place(pinnedFrame(top: 40), candidate: 0, alternatives: [40]) == .appended(40))
        // At rest, a change in part of the frame still places at 0: the last step (40) never
        // overrides it, and a shift two bands agree on only does when it's confirmed exactly.
        #expect(await stitcher.place(pinnedFrame(top: 40, change: true), candidate: 0) == .redrawn)
        #expect(await stitcher.place(pinnedFrame(top: 40, change: true), candidate: 0, alternatives: [24]) == .redrawn)
        #expect(ScrollingCaptureOffsetEstimator.pairs([-0.2, 40, 39.5, 120, 40.8]) == [40])
    }

    /// 96 x 400, MDN's layout in small: a dense sidebar each side (columns 0-23 and 72-95, the same in
    /// every frame, something in every row), a gap of 4 blank columns inside each, and between them
    /// the page from row `top`, whose rows repeat nothing. `left` and `right` replace a sidebar's
    /// pixels at screen row y, column x (0-23 within it).
    private func sidebarFrame(top: Int, page: ((Int, Int) -> UInt8)? = nil,
                              left: ((Int, Int) -> UInt8)? = nil, right: ((Int, Int) -> UInt8)? = nil) -> [UInt8] {
        let width = 96, height = 400
        let page: (Int, Int) -> UInt8 = page ?? { (row: Int, x: Int) -> UInt8 in
            guard row % 8 < 6 else { return 255 }
            return UInt8(truncatingIfNeeded: row * 29 + x * 3 + (row / 256) * 101)
        }
        let left: (Int, Int) -> UInt8 = left ?? { (y: Int, x: Int) -> UInt8 in UInt8(truncatingIfNeeded: y * 7 + x * 13) }
        let right: (Int, Int) -> UInt8 = right ?? { (y: Int, x: Int) -> UInt8 in UInt8(truncatingIfNeeded: y * 11 + x * 5 + 3) }
        var pixels = [UInt8](repeating: 255, count: width * height * 4)
        for y in 0..<height {
            for x in 0..<width {
                let value: UInt8 = switch x {
                case 0..<24: left(y, x)
                case 72..<96: right(y, x - 72)
                case 28..<68: page(top + y, x)
                default: 255
                }
                pixels.replaceSubrange(((y * width + x) * 4)..<((y * width + x) * 4 + 3), with: [value, value, value])
            }
        }
        return pixels
    }

    /// Exact captured rows for the 96x400 fixtures with 40-row accepted steps.
    private func capturedRows(_ frames: [[UInt8]], last: [UInt8]? = nil) -> [UInt8] {
        let rowBytes = 96 * 4, cut = ScrollingCaptureOffsetVerifier.cut(in: 0..<400)
        var result = Array(frames[0][..<(cut * rowBytes)])
        for frame in frames.dropFirst() {
            result.append(contentsOf: frame[((cut - 40) * rowBytes)..<(cut * rowBytes)])
        }
        result.append(contentsOf: (last ?? frames[frames.count - 1])[(cut * rowBytes)...])
        return result
    }

    @Test("With a dense sidebar pinned each side, the content between verifies at its offset")
    func pinnedSidebarsLeftOut() {
        // No row matches whole at 40 across the sidebars; with them left out the page does.
        let found = ScrollingCaptureOffsetVerifier.verifiedOffset(candidate: 40, from: sidebarFrame(top: 0),
            to: sidebarFrame(top: 40), width: 96, height: 400, ignoredTrailingColumns: 0)
        #expect(found == .init(offset: 40, pinnedLeft: 28, pinnedRight: 28))
        // At rest, nothing is pinned.
        #expect(ScrollingCaptureOffsetVerifier.verifiedOffset(candidate: 0, from: sidebarFrame(top: 40),
            to: sidebarFrame(top: 40), width: 96, height: 400, ignoredTrailingColumns: 0) == .init(offset: 0))
    }

    @Test("Pinned sidebars extend past a redrawn column at the allowed change limit")
    func pinnedSidebarsExtendPastARedrawnColumn() {
        // Neither edge is a multiple of the fast scan's 64 columns. Exactly an eighth of
        // column 63 changes on each side; the clean columns past it must still count.
        let w = 221, h = 400, usable = w - 7, step = 40
        func bytes(_ shift: Int) -> [UInt8] {
            let pixels = (0..<(w * h)).map { i -> UInt32 in
                let x = i % w, y = i / w
                let row = x < 67 || x >= usable - 70 ? y : y + shift
                var pixel = UInt32(row) &* 2_654_435_761 ^ UInt32(x)
                if shift > 0, y < h / 8, x == 63 || x == usable - 64 { pixel ^= 0x55 }
                return pixel
            }
            return pixels.withUnsafeBytes { Array($0) }
        }
        let result = ScrollingCaptureOffsetVerifier.verifiedOffset(candidate: step, from: bytes(0), to: bytes(step),
            width: w, height: h, ignoredTrailingColumns: w - usable)
        #expect(result == .init(offset: step, pinnedLeft: 67, pinnedRight: 70))
    }

    @Test("Pinned sidebars keep every captured row, including two repeated 40-row slices")
    func pinnedSidebarsKeepCapturedRows() async throws {
        let first = sidebarFrame(top: 0), second = sidebarFrame(top: 40), third = sidebarFrame(top: 80)
        let stitcher = try #require(ScrollingCaptureFrameStitcher(firstFrame: first, width: 96, height: 400,
                                                                  ignoredTrailingColumns: 0))
        #expect(await stitcher.place(second, candidate: 40) == .appended(40))
        #expect(await stitcher.place(third, candidate: 40) == .appended(40))
        let image = await stitcher.makeImage()
        #expect(await stitcher.makeImageData() == Data(image))
        #expect(image.count == 96 * 480 * 4)
        #expect(image == capturedRows([first, second, third]))
    }

    @Test("When only the pinned sidebars confirm 0, the last step is tried between them; at rest it isn't")
    func sidesOnlyZeroYieldsToTheLastStep() async throws {
        let stitcher = try #require(ScrollingCaptureFrameStitcher(firstFrame: sidebarFrame(top: 0), width: 96, height: 400,
                                                                  ignoredTrailingColumns: 0))
        #expect(await stitcher.place(sidebarFrame(top: 40), candidate: 40) == .appended(40))
        // Vision says 0 with no band pair (MDN, VM 2026-11-08 frames 4-6); the sidebars confirm it.
        #expect(ScrollingCaptureOffsetVerifier.verifiedOffset(candidate: 0, from: sidebarFrame(top: 40),
            to: sidebarFrame(top: 80), width: 96, height: 400, ignoredTrailingColumns: 0)
            == .init(offset: 0, sidesOnly: true))
        #expect(await stitcher.place(sidebarFrame(top: 80), candidate: 0) == .appended(40))
        // At rest, something small changes between the sidebars: the content there still confirms 0.
        let hover: (Int, Int) -> UInt8 = { (row: Int, x: Int) -> UInt8 in
            let base: UInt8 = row % 8 < 6 ? UInt8(truncatingIfNeeded: row * 29 + x * 3 + (row / 256) * 101) : 255
            return (200..<216).contains(row) && (40..<52).contains(x) ? base ^ 0x5A : base
        }
        #expect(await stitcher.place(sidebarFrame(top: 80, page: hover), candidate: 0) == .redrawn)
    }

    @Test("Redrawn and pushed sidebars keep captured rows, even when sidebar slices repeat")
    func sidebarsKeepCapturedRowsWhenRedrawnOrMoved() async throws {
        // A contents column on the left (lines every 20 rows, each its own) and no right sidebar.
        func toc(_ shift: Int) -> (Int, Int) -> UInt8 {
            { (y: Int, x: Int) -> UInt8 in
                let r = y - 20 - shift
                guard r >= 0, r % 20 < 6, y < 380 else { return 255 }
                return UInt8(truncatingIfNeeded: (r / 20) * 41 + x * 9 + 7)
            }
        }
        let none: (Int, Int) -> UInt8 = { (_: Int, _: Int) -> UInt8 in 255 }
        func frame(_ top: Int, left: @escaping (Int, Int) -> UInt8) -> [UInt8] { sidebarFrame(top: top, left: left, right: none) }
        func sidebarPixels(_ image: [UInt8], rows: Range<Int>) -> Int {
            rows.reduce(0) { count, y in count + (0..<24).filter { image[(y * 96 + $0) * 4] != 255 }.count }
        }
        // Redrawn in place: the current section turns bold and the lines below move down 10 rows.
        let first = frame(0, left: toc(0)), second = frame(40, left: toc(0))
        let third = frame(80, left: toc(10)), fourth = frame(120, left: toc(10))
        let redrawn = try #require(ScrollingCaptureFrameStitcher(firstFrame: first, width: 96, height: 400,
                                                                 ignoredTrailingColumns: 0))
        #expect(await redrawn.place(second, candidate: 40) == .appended(40))
        #expect(await redrawn.place(third, candidate: 40) == .appended(40))
        #expect(await redrawn.place(fourth, candidate: 40) == .appended(40))
        let redrawnImage = await redrawn.makeImage()
        #expect(redrawnImage == capturedRows([first, second, third, fourth]))
        #expect(sidebarPixels(redrawnImage, rows: 400..<520) > 0) // at most three 40-row captured slices repeat
        // Moved with the page (a footer pushing it up): the column's own pixels are kept from there.
        let pushed = frame(80, left: toc(-40))
        let moved = try #require(ScrollingCaptureFrameStitcher(firstFrame: first, width: 96, height: 400,
                                                               ignoredTrailingColumns: 0))
        #expect(await moved.place(second, candidate: 40) == .appended(40))
        #expect(await moved.place(pushed, candidate: 40) == .appended(40))
        let movedImage = await moved.makeImage()
        #expect(movedImage == capturedRows([first, second, pushed]))
        #expect(sidebarPixels(movedImage, rows: 400..<480) > 0)
    }

    @Test("An inner scroller moving above the cut while the page stands still is refused")
    func innerScrollerStaysRefused() async throws {
        // A static page with a box (columns 28-67, rows 100-199) scrolling its own list by 20.
        func frame(_ list: Int) -> [UInt8] {
            sidebarFrame(top: 0, page: { (row: Int, x: Int) -> UInt8 in
                guard (100..<200).contains(row) else { return UInt8(truncatingIfNeeded: row * 3 + x * 17) }
                return UInt8(truncatingIfNeeded: (row + list) * 29 + x * 3)
            })
        }
        #expect(ScrollingCaptureOffsetVerifier.verifiedOffset(candidates: [20], from: frame(0), to: frame(20),
            width: 96, height: 400, ignoredTrailingColumns: 0) == nil)
        let stitcher = try #require(ScrollingCaptureFrameStitcher(firstFrame: frame(0), width: 96, height: 400,
                                                                  ignoredTrailingColumns: 0))
        #expect(await stitcher.place(frame(20), candidate: 0, alternatives: [20]) == .redrawn)
    }

    @Test("A sparse page that jumps past the overlap beside a pinned sidebar is refused")
    func sparseJumpStaysRefused() {
        // Six-row lines every 50 rows, each its own; the view jumps 1,000 rows.
        let sparse: (Int, Int) -> UInt8 = { (row: Int, x: Int) -> UInt8 in
            guard row % 50 < 6 else { return 255 }
            return UInt8(truncatingIfNeeded: (row / 50) * 37 + row * 5 + x * 3)
        }
        let last = sidebarFrame(top: 0, page: sparse), new = sidebarFrame(top: 1000, page: sparse)
        #expect(ScrollingCaptureOffsetVerifier.verifiedOffset(candidates: [40, 50, -3], from: last, to: new,
            width: 96, height: 400, ignoredTrailingColumns: 0) == nil)
    }

    @Test("Side columns that repeat at the offset, such as a list's icons, aren't pinned")
    func repeatingColumnsArentPinned() {
        let icons: (Int, Int) -> UInt8 = { y, x in UInt8(truncatingIfNeeded: (y % 40) * 7 + x * 13) }
        let found = ScrollingCaptureOffsetVerifier.verifiedOffset(candidate: 40, from: sidebarFrame(top: 0, left: icons),
            to: sidebarFrame(top: 40, left: icons), width: 96, height: 400, ignoredTrailingColumns: 0)
        #expect(found == .init(offset: 40, pinnedLeft: 0, pinnedRight: 28))
    }

    /// 100 x 400, Apple's docs at the end of the page in small: a dense navigator (columns 0-36, text in
    /// 8 rows of 10) from row `side`, and the article (columns 37-99, text in 4 rows of 8) from row `page`:
    /// a footer pushes the navigator up at another rate than the article.
    private func pushedSidebarFrame(side: Int, page: Int) -> [UInt8] {
        let width = 100, height = 400
        var pixels = [UInt8](repeating: 255, count: width * height * 4)
        for y in 0..<height {
            for x in 0..<width {
                let row = x < 37 ? side + y : page + y
                guard x < 37 ? row % 10 < 8 : row % 8 < 4 else { continue }
                let value = UInt8(truncatingIfNeeded: row * 29 + x * 3 + (row / 256) * 101 + (x < 37 ? 0 : 50))
                pixels.replaceSubrange(((y * width + x) * 4)..<((y * width + x) * 4 + 3), with: [value, value, value])
            }
        }
        return pixels
    }

    @Test("Of two shifts that both verify, the one most of Vision's bands saw wins over the one with more rows")
    func bandsPickBetweenShifts() async throws {
        let last = pushedSidebarFrame(side: 0, page: 0), new = pushedSidebarFrame(side: 24, page: 40)
        func place(bands: [Int]) async throws -> ScrollingCaptureFrameStitcher.Placement {
            let stitcher = try #require(ScrollingCaptureFrameStitcher(firstFrame: last, width: 100, height: 400,
                                                                      ignoredTrailingColumns: 0))
            // Vision's whole-frame shift doesn't verify, so the shifts two or more bands agree on are tried.
            return await stitcher.place(new, candidate: -900, alternatives: [24, 40], bands: bands)
        }
        // Both verify alone; the dense navigator matches more rows at 24, so the rows pick it.
        func verified(_ k: Int) -> Int? {
            ScrollingCaptureOffsetVerifier.verifiedOffset(candidates: [k], from: last, to: new, width: 100, height: 400,
                                                          ignoredTrailingColumns: 0)?.offset
        }
        #expect(verified(24) == 24 && verified(40) == 40)
        #expect(try await place(bands: []) == .appended(24))
        // Three of five bands saw the article move 40: it wins.
        #expect(try await place(bands: [24, 24, 40, 40, 40]) == .appended(40))
        // Without a majority of the bands, the rows decide as before.
        #expect(try await place(bands: [24, 24, 24, 40, 40]) == .appended(24))
        #expect(try await place(bands: [24, 40, 40, 7, 99]) == .appended(24))
    }

    /// 100 x 400 of a page whose every row is its own, an X timeline in small: a white margin and a dark
    /// border at each side (columns 0-1 and 98-99, 2 and 97), text pixels on every row between. Page rows
    /// in `video` show, over columns 12-99, content that changes with `frame`; rows in `post` have a grey
    /// background when `hovered`, under the text, and a picture over columns 12-87 in its `picture` rows.
    private func timelineFrame(top: Int, frame: Int = 0, video: Range<Int> = 0..<0, post: Range<Int> = 0..<0,
                               picture: Range<Int> = 0..<0, hovered: Bool = false) -> [UInt8] {
        let width = 100, height = 400
        var pixels = [UInt8](repeating: 255, count: width * height * 4)
        for y in 0..<height {
            let row = top + y
            for x in 0..<width {
                let value: UInt8
                if x < 2 || x > 97 { value = 255 }
                else if x == 2 || x == 97 { value = 40 }
                else if video.contains(row), x >= 12 { value = UInt8(truncatingIfNeeded: row * 13 + x * 7 + frame * 91) }
                else if picture.contains(row), (12..<88).contains(x) { value = UInt8(truncatingIfNeeded: row * 29 + x * 3) }
                else if (x + row) % 4 == 0 { value = UInt8(truncatingIfNeeded: row * 31 + x * 5) % 200 }
                else { value = post.contains(row) && hovered ? 240 : 255 }
                pixels.replaceSubrange(((y * width + x) * 4)..<((y * width + x) * 4 + 3), with: [value, value, value])
            }
        }
        return pixels
    }

    @Test("A video over most of the frame: enough rows stand in for the share where Vision's bands agree")
    func videoPassesOnAgreeingBands() {
        // The view moves 40 while the video (page rows 60-359) plays: 20 rows match whole, share 0.19.
        let last = timelineFrame(top: 0, frame: 0, video: 60..<360), new = timelineFrame(top: 40, frame: 1, video: 60..<360)
        func verified(_ candidate: Int, votes: [Int]) -> Int? {
            ScrollingCaptureOffsetVerifier.verifiedOffset(candidates: [candidate], votes: votes, from: last, to: new,
                width: 100, height: 400, ignoredTrailingColumns: 0)?.offset
        }
        #expect(verified(40, votes: []) == nil)
        #expect(verified(40, votes: [40, 40, 40, 40, 40]) == 40)
        #expect(verified(40, votes: [40, 40, 40, 7, 99]) == nil)
        // At the edge of the window tried, the bands' offset isn't taken: the true one may lie past it.
        #expect(verified(42, votes: [40, 40, 40, 40, 40]) == nil)
    }

    @Test("A hover that greys most of the frame: its picture's strips place the frame where the bands agree, never upward")
    func hoverPassesOnStrips() async throws {
        // The post (page rows 30-369) greys under the pointer; no row matches whole across its grey edges.
        func frame(_ top: Int, hovered: Bool) -> [UInt8] {
            timelineFrame(top: top, post: 30..<370, picture: 50..<350, hovered: hovered)
        }
        func verified(_ last: [UInt8], _ new: [UInt8], _ candidate: Int, votes: [Int]) -> Int? {
            ScrollingCaptureOffsetVerifier.verifiedOffset(candidates: [candidate], votes: votes, from: last, to: new,
                width: 100, height: 400, ignoredTrailingColumns: 0)?.offset
        }
        let last = frame(0, hovered: false), moved = frame(40, hovered: true)
        #expect(verified(last, moved, 40, votes: []) == nil)
        #expect(verified(last, moved, 40, votes: [40, 40, 40, 40, 40]) == 40)
        #expect(verified(last, moved, 40, votes: [40, 40, 40, 7, 99]) == nil)
        #expect(verified(last, moved, 42, votes: [40, 40, 40, 40, 40]) == nil)
        // Scrolled back up, it's refused: an upward frame trims.
        #expect(verified(frame(40, hovered: false), frame(0, hovered: true), -40, votes: [-40, -40, -40, -40, -40]) == nil)
        // At rest, the frame with the grey moved replaces the reference instead of refusing every frame after it.
        let stitcher = try #require(ScrollingCaptureFrameStitcher(firstFrame: last, width: 100, height: 400,
                                                                  ignoredTrailingColumns: 0))
        #expect(await stitcher.place(frame(0, hovered: true), candidate: 0) == .skipped)
        #expect(await stitcher.place(frame(0, hovered: true), candidate: 0, bands: [0, 0, 0, 0, 0]) == .redrawn)
        #expect(await stitcher.place(frame(40, hovered: true), candidate: 40, bands: [40, 40, 40, 40, 40]) == .appended(40))
    }

    /// 64 x 400 of a page that repeats every 100 rows, MDN's code examples in small: each repeat's first 10 rows
    /// are its own (a label with the repeat's number), the other 90 are the same in every repeat.
    private func examplesFrame(top: Int) -> [UInt8] {
        let width = 64, height = 400
        var pixels = [UInt8](repeating: 255, count: width * height * 4)
        for y in 0..<height {
            let row = top + y
            for x in 0..<width {
                let value = UInt8(truncatingIfNeeded: row % 100 < 10 ? (row / 100) * 53 + row * 7 + x * 3 : (row % 100) * 13 + x * 7)
                pixels.replaceSubrange(((y * width + x) * 4)..<((y * width + x) * 4 + 3), with: [value, value, value])
            }
        }
        return pixels
    }

    @Test("On repeating content, a candidate a whole repeat off yields to where the rows that occur once line up")
    func uniqueRowsBeatARepeatAlias() async throws {
        let last = examplesFrame(top: 0), new = examplesFrame(top: 40)
        func verified(_ candidate: Int) -> Int? {
            ScrollingCaptureOffsetVerifier.verifiedOffset(candidate: candidate, from: last, to: new, width: 64, height: 400,
                                                          ignoredTrailingColumns: 0)?.offset
        }
        // A repeat back (-60, the frame would trim) and a repeat on (140): 90 rows of each repeat match there too.
        #expect(verified(-60) == 40)
        #expect(verified(140) == 40)
        #expect(verified(40) == 40)
        // The stitcher appends the true step, so the labels show once each.
        let stitcher = try #require(ScrollingCaptureFrameStitcher(firstFrame: last, width: 64, height: 400,
                                                                  ignoredTrailingColumns: 0))
        #expect(await stitcher.place(new, candidate: 140) == .appended(40))
        // With no row of its own in either frame, the page gives nothing to tell them apart: the candidate stands.
        let plain = { (top: Int) in self.logFrame(top: top).enumerated().map { $0.offset % (64 * 4) < 8 * 4 ? 0 : $0.element } }
        #expect(ScrollingCaptureOffsetVerifier.verifiedOffset(candidate: 20, from: plain(0), to: plain(40), width: 64,
            height: 400, ignoredTrailingColumns: 0)?.offset == 20)
    }

    @Test("Between pinned sidebars, a repeat alias yields too: the sidebars don't make the repeated rows occur once")
    func uniqueRowsBetweenPinnedSidebars() async throws {
        // MDN's examples beside both sidebars (Air, frame 132: -1,042 passed where the view moved 470). Blank over the
        // top quarter and dense below, the sidebars let the alias pass over the whole width, on rows that occur once
        // across it, while the page between them repeats.
        let examples = { (row: Int, x: Int) -> UInt8 in
            UInt8(truncatingIfNeeded: row % 100 < 10 ? (row / 100) * 53 + row * 7 + x * 3 : (row % 100) * 13 + x * 7)
        }
        func frame(top: Int) -> [UInt8] {
            sidebarFrame(top: top, page: examples,
                         left: { y, x in y < 100 ? 255 : UInt8(truncatingIfNeeded: y * 7 + x * 13) },
                         right: { y, x in y < 100 ? 255 : UInt8(truncatingIfNeeded: y * 11 + x * 5 + 3) })
        }
        let last = frame(top: 0), new = frame(top: 40)
        func verified(_ candidate: Int) -> ScrollingCaptureOffsetVerifier.Verified? {
            ScrollingCaptureOffsetVerifier.verifiedOffset(candidate: candidate, from: last, to: new, width: 96, height: 400,
                                                          ignoredTrailingColumns: 0)
        }
        #expect(verified(-60)?.offset == 40)
        #expect(verified(140)?.offset == 40)
        #expect(verified(40) == .init(offset: 40, pinnedLeft: 28, pinnedRight: 28))
        let stitcher = try #require(ScrollingCaptureFrameStitcher(firstFrame: last, width: 96, height: 400,
                                                                  ignoredTrailingColumns: 0))
        #expect(await stitcher.place(new, candidate: -60) == .appended(40))
    }

    /// `height` rows of a page drawn in runs of 5 rows, 4 alike and 1 its own, so 2 rows off 2 of each 5 still match
    /// whole: log lines whose glyphs have long vertical strokes.
    private func strokesFrame(top: Int, height: Int = 400) -> [UInt8] {
        let width = 64
        var pixels = [UInt8](repeating: 255, count: width * height * 4)
        for y in 0..<height {
            let row = top + y, run = row / 5
            for x in 0..<width {
                let value = UInt8(truncatingIfNeeded: row % 5 < 4 ? run * 37 + x * (run % 7 + 1) : row * 11 + x * 5 + 101)
                pixels.replaceSubrange(((y * width + x) * 4)..<((y * width + x) * 4 + 3), with: [value, value, value])
            }
        }
        return pixels
    }

    @Test("An offset at the edge of the window tried is only taken as a peak: the window grows past it")
    func edgeOfWindowGrowsToThePeak() async throws {
        let last = strokesFrame(top: 0), new = strokesFrame(top: 66)
        // 68 passes, 2 rows off: 2 rows of each 5 match whole. The last step, 70, tried 68...72.
        #expect(ScrollingCaptureOffsetVerifier.verifiedOffset(candidate: 70, from: last, to: new, width: 64, height: 400,
            ignoredTrailingColumns: 0)?.offset == 66)
        let stitcher = try #require(ScrollingCaptureFrameStitcher(firstFrame: strokesFrame(top: 0), width: 64, height: 400,
                                                                  ignoredTrailingColumns: 0))
        #expect(await stitcher.place(strokesFrame(top: 70), candidate: 70) == .appended(70))
        // Vision far off (as on the Air, -1,214); the last step's window finds 66 past its edge.
        #expect(await stitcher.place(strokesFrame(top: 136), candidate: -1214) == .appended(66))
        #expect(await stitcher.makeImage() == strokesFrame(top: 0, height: 536))
    }

    @Test("The bands of two frames with no overlap reach no consensus")
    func estimatorBandsDisagree() throws {
        let last = try frame(3), far = try frame(25)
        let shifts = ScrollingCaptureOffsetEstimator.bandShifts(from: last.pixels, to: far.pixels,
            width: last.width, height: last.height, ignoredTrailingColumns: 0)
        #expect(shifts.count == ScrollingCaptureOffsetEstimator.bands)
        #expect(ScrollingCaptureOffsetEstimator.consensus(shifts) == nil)
    }

    @Test("Sticky headers and footers are trimmed before Vision proposes an offset")
    func stickyChromeDoesNotHijackVision() async throws {
        let base = try frame(3), moved = try frame(4) // 600x400, true offset 180
        let w = base.width, h = base.height, header = 70, footer = 50
        func withStickyChrome(_ pixels: [UInt8]) -> [UInt8] {
            var out = pixels
            for y in 0..<header {
                for x in 0..<w {
                    let v: UInt8 = (y % 6 < 3 && x % 12 < 6) ? 30 : 210
                    out.replaceSubrange(((y * w + x) * 4)..<((y * w + x) * 4 + 3), with: [v, v, v])
                }
            }
            for y in (h - footer)..<h {
                for x in 0..<w {
                    let v: UInt8 = (y % 5 < 2 && x % 10 < 5) ? 50 : 220
                    out.replaceSubrange(((y * w + x) * 4)..<((y * w + x) * 4 + 3), with: [v, v, v])
                }
            }
            return out
        }
        let last = withStickyChrome(base.pixels), new = withStickyChrome(moved.pixels)
        let stitcher = try #require(ScrollingCaptureFrameStitcher(firstFrame: last, width: w, height: h, ignoredTrailingColumns: 0))
        #expect(await stitcher.add(new).placement == .appended(180))
    }

    @Test("Unique-row line-up rescues rhythmic line-height pages when Vision misses, without placing non-overlapping jumps")
    func uniqueLineUpRescuesMissedOverlap() async throws {
        // Regular 24-row line rhythm (16 px text, 8 px gap) with unique per-line pixels:
        // mimics prose/code where Vision can miss at uneven hand-scroll steps.
        let w = 120, h = 400
        func rhythmicFrame(top: Int) -> [UInt8] {
            var px = [UInt8](repeating: 255, count: w * h * 4)
            for y in 0..<h {
                let row = top + y
                guard row % 24 < 16 else { continue }
                for x in 10..<(w - 10) where (x + (row / 24) * 5) % 4 < 3 {
                    let v = UInt8(truncatingIfNeeded: row * 31 + (row / 256) * 53 + x * 13)
                    px.replaceSubrange(((y * w + x) * 4)..<((y * w + x) * 4 + 3), with: [v, v, v])
                }
            }
            return px
        }
        let f0 = rhythmicFrame(top: 0), f1 = rhythmicFrame(top: 220), far = rhythmicFrame(top: 900)
        #expect(ScrollingCaptureOffsetVerifier.uniqueLineUpCandidate(from: f0, to: f1, width: w, height: h, ignoredTrailingColumns: 0) == 220)
        #expect(ScrollingCaptureOffsetVerifier.uniqueLineUpCandidate(from: f0, to: far, width: w, height: h, ignoredTrailingColumns: 0) == nil)
        let stitcher = try #require(ScrollingCaptureFrameStitcher(firstFrame: f0, width: w, height: h, ignoredTrailingColumns: 0))
        #expect(await stitcher.add(f1).placement == .appended(220))
        #expect(await stitcher.add(far).placement == .skipped)
    }

    @Test("Unique-row fallback ignores shift 0 even with a sticky header broken at row 0 and a jump near cut")
    func uniqueLineUpNeverPicksShiftZero() async throws {
        let w = 120, h = 400 // cut = 300
        func frame(top: Int, headerTick: Int) -> [UInt8] {
            var px = [UInt8](repeating: 255, count: w * h * 4)
            for y in 0..<h {
                if y == 0 {
                    // Changing top row defeats unmovedEdges so the header stays in the band.
                    let v = UInt8(truncatingIfNeeded: headerTick * 73 + 11)
                    for x in 0..<w { px.replaceSubrange(((y * w + x) * 4)..<((y * w + x) * 4 + 3), with: [v, v, v]) }
                } else if y <= 20 {
                    // 20 unique header rows in center columns (3 of 5 bands < consensusBands=4; share < 0.3)
                    // so direct Vision verification returns nil and the fallback is exercised.
                    for x in 30..<(w - 30) {
                        let v = UInt8(truncatingIfNeeded: y * 41 + x * 17 + 5)
                        px.replaceSubrange(((y * w + x) * 4)..<((y * w + x) * 4 + 3), with: [v, v, v])
                    }
                } else {
                    let row = top + y
                    for x in 10..<(w - 10) {
                        let v: UInt8 = switch x {
                        case 10: UInt8(truncatingIfNeeded: row)
                        case 11: UInt8(truncatingIfNeeded: row >> 8)
                        default: UInt8(truncatingIfNeeded: row * 31 + x * 13)
                        }
                        px.replaceSubrange(((y * w + x) * 4)..<((y * w + x) * 4 + 3), with: [v, v, v])
                    }
                }
            }
            return px
        }
        let last = frame(top: 0, headerTick: 0), jumped = frame(top: 295, headerTick: 1) // 5 rows overlap (< 8)
        // Confirm Vision itself misses (does not verify 0) so the fallback path is exercised.
        let est = ScrollingCaptureOffsetEstimator.candidate(from: last, to: jumped, width: w, height: h, ignoredTrailingColumns: 0)
        if let est {
            let direct = ScrollingCaptureOffsetVerifier.verifiedOffset(candidates: [est.offset] + est.alternatives,
                votes: est.bands, from: last, to: jumped, width: w, height: h, ignoredTrailingColumns: 0)
            #expect(direct == nil)
        }
        #expect(ScrollingCaptureOffsetVerifier.uniqueLineUpCandidate(from: last, to: jumped, width: w, height: h, ignoredTrailingColumns: 0) == nil)
        let stitcher = try #require(ScrollingCaptureFrameStitcher(firstFrame: last, width: w, height: h, ignoredTrailingColumns: 0))
        #expect(await stitcher.add(jumped).placement == .skipped)
    }

    @Test("A sticky header over blank margins does not copy a bottom link bubble into appended rows")
    func stickyHeaderDoesNotCopyBottomBubble() async throws {
        // A sticky header (rows 0-39): a logo at the left end and an icon at the right end that stay put,
        // and a marker in the middle that moves every frame (a scrollspy), so the header is in the band.
        // Below it the margins are blank. The frame that moves first has Chrome's link bubble at its
        // bottom left, as the owner's capture 1 did.
        func frame(_ top: Int, bubble: Bool = false) -> [UInt8] {
            let page = { (row: Int, x: Int) -> UInt8 in
                if row - top < 40 { return (x - 28) / 4 == (top / 40) % 10 ? 0 : 250 }
                if row % 8 >= 6 { return 255 }
                return UInt8(truncatingIfNeeded: row * 29 + x * 3 + (row / 256) * 101)
            }
            let left = { (y: Int, x: Int) -> UInt8 in
                if y < 40 { return x < 20 ? UInt8(truncatingIfNeeded: y * 7 + x * 13) : 250 }
                return bubble && y >= 380 ? 30 : 255
            }
            let right = { (y: Int, x: Int) -> UInt8 in
                if y >= 40 { return 255 }
                return x >= 8 ? UInt8(truncatingIfNeeded: y * 11 + x * 5 + 3) : 250
            }
            return sidebarFrame(top: top, page: page, left: left, right: right)
        }
        let stitcher = try #require(ScrollingCaptureFrameStitcher(firstFrame: frame(0), width: 96, height: 400,
                                                                  ignoredTrailingColumns: 0))
        #expect(await stitcher.place(frame(40, bubble: true), candidate: 40) == .appended(40))
        #expect(await stitcher.place(frame(80), candidate: 40) == .appended(40))
        let image = await stitcher.makeImage()
        #expect(image.count == 96 * 480 * 4)
        // Below the header the margins are the page's: blank, with no bubble and no fill over them.
        var marked = 0
        for y in 40..<480 {
            for x in 0..<96 where (x < 28 || x >= 68) && image[(y * 96 + x) * 4] != 255 { marked += 1 }
        }
        #expect(marked == 0)
    }

    @Test("A full-width footer remains level across captured side and middle rows")
    func footerKeepsCapturedRowsLevel() async throws {
        // Text between columns 28 and 67 and blank margins, then from page row 600 a full-width footer: a dark
        // band with text lines between the margins.
        func page(_ row: Int, _ x: Int) -> UInt8 {
            if row >= 600 {
                guard (28..<68).contains(x), row % 4 < 3 else { return 30 }
                return UInt8(truncatingIfNeeded: (row - 600) * 13 + x * 7 + 60)
            }
            guard (28..<68).contains(x), row % 8 < 6 else { return 255 }
            return UInt8(truncatingIfNeeded: row * 29 + x * 3 + (row / 256) * 101)
        }
        // A sticky widget is in the right margin. `thumb` is the overlay scroll thumb in the
        // trailing columns; `card` is a hover card redrawn over the right margin.
        func frame(_ top: Int, thumb: Bool, card: Bool) -> [UInt8] {
            var pixels = [UInt8](repeating: 255, count: 96 * 400 * 4)
            let widget = min(250, 600 - top - 70)
            for y in 0..<400 {
                for x in 0..<96 {
                    var value = page(top + y, x)
                    if (76..<84).contains(x), (widget..<(widget + 60)).contains(y) {
                        value = UInt8(truncatingIfNeeded: (y - widget) * 5 + x * 11)
                    }
                    if card, (68..<88).contains(x), y < 200 { value = UInt8(truncatingIfNeeded: y * 3 + x * 17 + top) }
                    if thumb, (90..<94).contains(x), ((10 + top / 4)..<(210 + top / 4)).contains(y) {
                        value = UInt8(60 + top / 40 % 3 * 40)
                    }
                    pixels.replaceSubrange(((y * 96 + x) * 4)..<((y * 96 + x) * 4 + 3), with: [value, value, value])
                }
            }
            return pixels
        }
        // Both kinds of transient content occur beside the arriving footer.
        for (thumb, cards, trailing) in [(true, Set<Int>(), 8), (false, Set([280, 320]), 0)] {
            let stitcher = try #require(ScrollingCaptureFrameStitcher(firstFrame: frame(0, thumb: thumb, card: false),
                                                                      width: 96, height: 400, ignoredTrailingColumns: trailing))
            for top in stride(from: 40, through: 400, by: 40) {
                #expect(await stitcher.place(frame(top, thumb: thumb, card: cards.contains(top)), candidate: 40) == .appended(40))
            }
            let image = await stitcher.makeImage()
            #expect(image.count == 96 * 800 * 4)
            // The footer starts on row 600 in every column. The trailing thumb strip is outside
            // this assertion because its captured pixels are kept (sd-g39).
            let columns = 0..<(96 - trailing)
            #expect(columns.allSatisfy { image[(599 * 96 + $0) * 4] == 255 })
            var wrong = 0
            for y in 600..<800 {
                for x in columns where image[(y * 96 + x) * 4] != page(y, x) { wrong += 1 }
            }
            #expect(wrong == 0)
        }
    }

    @Test("A pushed sidebar preserves captured rows through the push boundary")
    func pushedSidebarKeepsCapturedRows() async throws {
        // A contents column, lines every 24 rows, pinned for four steps, then pushed up 40 with the page.
        // Its blank lines in the pushed frame match blank lines of slices appended while it was pinned.
        func toc(_ shift: Int) -> (Int, Int) -> UInt8 {
            { (y: Int, x: Int) -> UInt8 in
                let r = y - 20 - shift
                guard r >= 0, r % 24 < 14, y < 380 else { return 255 }
                return UInt8(truncatingIfNeeded: (r / 24) * 41 + x * 9 + 7)
            }
        }
        let none: (Int, Int) -> UInt8 = { (_: Int, _: Int) -> UInt8 in 255 }
        let frames = (0...5).map { step in
            sidebarFrame(top: step * 40, left: toc(step == 5 ? -40 : 0), right: none)
        }
        let stitcher = try #require(ScrollingCaptureFrameStitcher(firstFrame: frames[0],
                                                                  width: 96, height: 400, ignoredTrailingColumns: 0))
        for next in frames.dropFirst() {
            #expect(await stitcher.place(next, candidate: 40) == .appended(40))
        }
        let image = await stitcher.makeImage()
        func sidebarPixels(_ rows: Range<Int>) -> Int {
            rows.reduce(0) { count, y in count + (0..<24).filter { image[(y * 96 + $0) * 4] != 255 }.count }
        }
        #expect(image == capturedRows(frames))
        // At most five captured 40-row slices can repeat; none is painted over at the push.
        #expect(sidebarPixels(380..<460) > 0)
        #expect(sidebarPixels(460..<520) > 0)
    }

    @Test("Textured and solid bottom bars keep their captured rows beside sidebars")
    func bottomBarsKeepCapturedRows() async throws {
        // A bottom bar occupies the last 30 rows in every frame; the captured slices decide which
        // rows appear in the output, including any sidebar content beside them.
        func frame(_ top: Int, solid: Bool) -> [UInt8] {
            var pixels = sidebarFrame(top: top)
            for y in 370..<400 {
                for x in 0..<96 {
                    let value: UInt8 = solid ? 42 : UInt8(truncatingIfNeeded: x * 2 + y * 3 + 1)
                    pixels.replaceSubrange(((y * 96 + x) * 4)..<((y * 96 + x) * 4 + 3), with: [value, value, value])
                }
            }
            return pixels
        }
        for solid in [false, true] {
            let first = frame(0, solid: solid), second = frame(40, solid: solid), third = frame(80, solid: solid)
            let stitcher = try #require(ScrollingCaptureFrameStitcher(firstFrame: first, width: 96, height: 400,
                                                                      ignoredTrailingColumns: 0))
            #expect(await stitcher.place(second, candidate: 40) == .appended(40))
            #expect(await stitcher.place(third, candidate: 40) == .appended(40))
            let image = await stitcher.makeImage()
            #expect(image.count == 96 * 480 * 4)
            #expect(image == capturedRows([first, second, third]))
        }
        // Plain bottom rows still come from the captured frame, not a guessed bar or fill.
        let plain = sidebarFrame(top: 0), next = sidebarFrame(top: 40)
        let noBar = try #require(ScrollingCaptureFrameStitcher(firstFrame: plain, width: 96, height: 400,
                                                               ignoredTrailingColumns: 0))
        #expect(await noBar.place(next, candidate: 40) == .appended(40))
        #expect(await noBar.makeImage() == capturedRows([plain, next]))
    }

    @Test("Footer rows added below the selection remain captured pixels")
    func rowsBelowStayUntouched() async throws {
        let stitcher = try #require(ScrollingCaptureFrameStitcher(firstFrame: sidebarFrame(top: 0), width: 96,
                                                                  height: 400, ignoredTrailingColumns: 0))
        #expect(await stitcher.place(sidebarFrame(top: 40), candidate: 40) == .appended(40))
        #expect(await stitcher.place(sidebarFrame(top: 80), candidate: 40) == .appended(40))
        var footer = [UInt8](repeating: 30, count: 96 * 20 * 4)
        for i in 0..<(96 * 20) { footer[i * 4 + 3] = 255 }
        let image = await stitcher.makeImage(appending: footer)
        #expect(await stitcher.makeImageData(appending: footer) == Data(image))
        #expect(image.count == 96 * 500 * 4)
        var wrong = 0
        for y in 480..<500 {
            for x in 0..<96 where image[(y * 96 + x) * 4] != 30 { wrong += 1 }
        }
        #expect(wrong == 0)
    }

    @Test("A full-width footer in the held-back final-frame tail remains captured pixels")
    func finalFrameFooterStaysUntouched() async throws {
        let stitcher = try #require(ScrollingCaptureFrameStitcher(firstFrame: sidebarFrame(top: 0), width: 96,
                                                                  height: 400, ignoredTrailingColumns: 0))
        #expect(await stitcher.place(sidebarFrame(top: 40), candidate: 40) == .appended(40))
        #expect(await stitcher.place(sidebarFrame(top: 80), candidate: 40) == .appended(40))
        var last = sidebarFrame(top: 80)
        for y in 350..<400 {
            for x in 0..<96 {
                let i = (y * 96 + x) * 4
                last[i] = 30; last[i + 1] = 30; last[i + 2] = 30
            }
        }
        #expect(await stitcher.place(last, candidate: 0) == .redrawn)
        let image = await stitcher.makeImage()
        #expect(await stitcher.makeImageData() == Data(image))
        var wrong = 0
        for y in 430..<480 {
            for x in 0..<96 where image[(y * 96 + x) * 4] != 30 { wrong += 1 }
        }
        #expect(wrong == 0)
    }

    @Test("Moving text below a stationary sidebar keeps its captured line ends")
    func movingTextBelowSidebar() async throws {
        func text(_ row: Int, _ x: Int) -> UInt8 {
            guard (80..<84).contains(x), (310..<313).contains(row) || (350..<353).contains(row) else { return 255 }
            return UInt8(60 + (x - 80) * 11 + row % 3)
        }
        func frame(_ top: Int) -> [UInt8] {
            let none: (Int, Int) -> UInt8 = { _, _ in 255 }
            return sidebarFrame(top: top, left: none) { y, x in
                if y < 180 { return UInt8(truncatingIfNeeded: y * 7 + x * 13) }
                return text(top + y, x + 72)
            }
        }
        let stitcher = try #require(ScrollingCaptureFrameStitcher(firstFrame: frame(0), width: 96,
                                                                  height: 400, ignoredTrailingColumns: 0))
        #expect(await stitcher.place(frame(40), candidate: 40) == .appended(40))
        #expect(await stitcher.place(frame(80), candidate: 40) == .appended(40))
        let image = await stitcher.makeImage()
        var wrong = 0
        for y in 300..<400 {
            for x in 80..<84 where image[(y * 96 + x) * 4] != text(y, x) { wrong += 1 }
        }
        #expect(wrong == 0)
    }

    @Test("Every captured side pixel survives a footer gap, sparse footer, matching bar colour, or sidebar redraw",
          arguments: ["bottom-gap", "sparse", "same-colour-bar", "sidebar-redraw"])
    func capturedSideRowsSurvive(_ mode: String) async throws {
        let width = 96, height = 400
        func frame(_ top: Int) -> [UInt8] {
            var pixels = [UInt8](repeating: 255, count: width * height * 4)
            for y in 0..<height {
                for x in 0..<width {
                    let row = top + y
                    let value: UInt8 = switch x {
                    case 0..<24: UInt8(truncatingIfNeeded: y * 7 + x * 13)
                    case 72..<96: UInt8(truncatingIfNeeded: y * 11 + (x - 72) * 5 + 3)
                    case 28..<68: row % 8 < 6 ? UInt8(truncatingIfNeeded: row * 29 + x * 3 + (row / 256) * 101) : 255
                    default: 255
                    }
                    let i = (y * width + x) * 4
                    pixels[i] = value; pixels[i + 1] = value; pixels[i + 2] = value
                }
            }
            if mode == "same-colour-bar" {
                for y in Array(200..<201) + Array(370..<400) {
                    for x in 0..<width {
                        let i = (y * width + x) * 4
                        pixels[i] = 42; pixels[i + 1] = 42; pixels[i + 2] = 42
                    }
                }
            }
            return pixels
        }
        let first = frame(0), second = frame(40), third = frame(80)
        let stitcher = try #require(ScrollingCaptureFrameStitcher(firstFrame: first, width: width, height: height,
                                                                  ignoredTrailingColumns: 0))
        #expect(await stitcher.place(second, candidate: 40) == .appended(40))
        #expect(await stitcher.place(third, candidate: 40) == .appended(40))
        var final = third
        if mode != "same-colour-bar" {
            for y in 350..<(mode == "bottom-gap" ? 399 : 400) {
                for x in 0..<width where (mode != "sparse" || x % 4 == 0)
                    && (mode != "sidebar-redraw" || x < 24 || x >= 72) {
                    let i = (y * width + x) * 4
                    final[i] = 30; final[i + 1] = 30; final[i + 2] = 30
                }
            }
            #expect(await stitcher.place(final, candidate: 0) == .redrawn)
        }
        let expected = capturedRows([first, second, third], last: final)
        let image = await stitcher.makeImage()
        #expect(image == expected)
        #expect(await stitcher.makeImageData() == Data(expected))
    }

    @Test("Repeated black text strokes never give a side run permission to erase captured text")
    func repeatedBlackTextSurvives() async throws {
        let width = 96, height = 400
        func page(_ row: Int, _ x: Int) -> UInt8 {
            if (80..<84).contains(x), (310..<313).contains(row) || (351..<354).contains(row) { return 0 }
            if (28..<68).contains(x), row % 8 < 6 {
                return UInt8(truncatingIfNeeded: row * 29 + x * 3 + (row / 256) * 101)
            }
            return 255
        }
        func frame(_ top: Int) -> [UInt8] {
            var pixels = [UInt8](repeating: 255, count: width * height * 4)
            for y in 0..<height {
                for x in 0..<width {
                    let value = (76..<96).contains(x) && y < 180
                        ? UInt8(truncatingIfNeeded: y * 7 + x * 13) : page(top + y, x)
                    let i = (y * width + x) * 4
                    pixels[i] = value; pixels[i + 1] = value; pixels[i + 2] = value
                }
            }
            return pixels
        }
        let first = frame(0), second = frame(40), third = frame(80)
        let stitcher = try #require(ScrollingCaptureFrameStitcher(firstFrame: first, width: width, height: height,
                                                                  ignoredTrailingColumns: 0))
        #expect(await stitcher.place(second, candidate: 40) == .appended(40))
        #expect(await stitcher.place(third, candidate: 40) == .appended(40))
        let expected = capturedRows([first, second, third])
        let image = await stitcher.makeImage()
        #expect(image == expected)
        #expect(await stitcher.makeImageData() == Data(expected))
    }

    /// A 200x400 synthetic page with unique non-blank rows everywhere and an embedded playing
    /// video rectangle at page coordinates `(videoX, videoY)` whose solid fill changes per `videoFrame`.
    private func pageWithVideo(top: Int, width: Int = 200, height: Int = 400,
                               videoX: Range<Int>, videoY: Range<Int>, videoColor: (UInt8, UInt8, UInt8)) -> [UInt8] {
        var pixels = [UInt8](repeating: 255, count: width * height * 4)
        for y in 0..<height {
            let pageRow = top + y
            let inVideoY = videoY.contains(pageRow)
            for x in 0..<width {
                let i = (y * width + x) * 4
                if inVideoY && videoX.contains(x) {
                    // Add a subtle gradient inside the video so rows inside the video aren't flagged as blank.
                    let localX = UInt8(truncatingIfNeeded: (x - videoX.lowerBound) &* 3)
                    let localY = UInt8(truncatingIfNeeded: (pageRow - videoY.lowerBound) &* 5)
                    pixels[i] = videoColor.0 &+ localX
                    pixels[i + 1] = videoColor.1 &+ localY
                    pixels[i + 2] = videoColor.2
                } else if pageRow % 6 < 5 {
                    let stride = (pageRow % 11) + 3
                    let hi = pageRow / 256
                    let r = UInt8(truncatingIfNeeded: pageRow &* 31 &+ x &* stride &+ hi &* 71)
                    let g = UInt8(truncatingIfNeeded: (pageRow &* 17 ^ (x &* 13)) &+ hi &* 113)
                    let b = UInt8(truncatingIfNeeded: pageRow &* 43 &+ (x &* (stride + 2)) &+ hi &* 29)
                    pixels[i] = r; pixels[i + 1] = g; pixels[i + 2] = b
                }
            }
        }
        return pixels
    }

    @Test("Motion detector finds a large playing video at rest and refuses to mask a real scroll")
    func motionDetectorFindsVideoAndRejectsScroll() {
        let width = 200, height = 400
        let videoX = 16..<184, videoY = 80..<304 // ~56% of frame area
        let f0 = pageWithVideo(top: 0, width: width, height: height, videoX: videoX, videoY: videoY, videoColor: (20, 40, 200))
        let f1 = pageWithVideo(top: 0, width: width, height: height, videoX: videoX, videoY: videoY, videoColor: (210, 80, 30))
        let detected = ScrollingCaptureMotionDetector.detect(from: f0, to: f1, offset: 0, width: width, height: height,
                                                             ignoredTrailingColumns: 0)
        #expect(detected.count == 1)
        #expect(detected[0].x == videoX && detected[0].y == videoY)

        // A real scroll with no stationary rows matching at offset 0 must not fabricate a motion mask.
        let scrolled = pageWithVideo(top: 60, width: width, height: height, videoX: videoX, videoY: videoY, videoColor: (20, 40, 200))
        let onScroll = ScrollingCaptureMotionDetector.detect(from: f0, to: scrolled, offset: 0, width: width, height: height,
                                                             ignoredTrailingColumns: 0)
        #expect(onScroll.isEmpty)
    }

    @Test("Stitcher rescues a wide playing video covering most of the frame via motion masking without accepting jumps")
    func stitcherMasksLargePlayingVideo() async throws {
        let width = 200, height = 400
        // 1. Wide video with 16 px margins and static rows inside `band` (y = 152..<320):
        // static rows inside `band` immediately confirm offset 0 and prime the mask.
        let marginedX = 16..<184, marginedY = 152..<320
        let m0 = pageWithVideo(top: 0, width: width, height: height, videoX: marginedX, videoY: marginedY, videoColor: (10, 30, 180))
        let m0Playing = pageWithVideo(top: 0, width: width, height: height, videoX: marginedX, videoY: marginedY, videoColor: (190, 60, 20))
        let m1 = pageWithVideo(top: 50, width: width, height: height, videoX: marginedX, videoY: marginedY, videoColor: (40, 200, 90))
        let marginedStitcher = try #require(ScrollingCaptureFrameStitcher(firstFrame: m0, width: width, height: height,
                                                                          ignoredTrailingColumns: 0))
        #expect(await marginedStitcher.add(m0Playing).placement == .redrawn)
        #expect(await marginedStitcher.add(m1).placement == .appended(50))

        // 2. Edge-to-edge full-width video covering 100% of `unmovedEdges`'s band (0..<200, 80..<320):
        // stationary frame stays tentative (`.skipped`) so a sticky-chrome jump is never accepted at 0,
        // and the tentative mask rescues the real scroll steps cleanly.
        let fullX = 0..<200, videoY = 80..<320
        let f0 = pageWithVideo(top: 0, width: width, height: height, videoX: fullX, videoY: videoY, videoColor: (10, 30, 180))
        let f0Playing = pageWithVideo(top: 0, width: width, height: height, videoX: fullX, videoY: videoY, videoColor: (190, 60, 20))
        let f1 = pageWithVideo(top: 50, width: width, height: height, videoX: fullX, videoY: videoY, videoColor: (40, 200, 90))
        let f2 = pageWithVideo(top: 100, width: width, height: height, videoX: fullX, videoY: videoY, videoColor: (220, 20, 140))

        let stitcher = try #require(ScrollingCaptureFrameStitcher(firstFrame: f0, width: width, height: height,
                                                                  ignoredTrailingColumns: 0))
        #expect(await stitcher.add(f0Playing).placement == .skipped)
        #expect(await stitcher.add(f1).placement == .appended(50))
        #expect(await stitcher.add(f2).placement == .appended(50))
        #expect(await stitcher.stitchedHeight == height + 100)

        // A jump past overlap must still be refused even with an active motion mask.
        let jumped = pageWithVideo(top: 1000, width: width, height: height, videoX: fullX, videoY: videoY, videoColor: (99, 99, 99))
        #expect(await stitcher.add(jumped).placement == .skipped)
    }

    @Test("A large jump between a sticky header and sticky footer is never misclassified as a playing video")
    func stickyChromeJumpIsRefused() async throws {
        let width = 200, height = 400
        func stickyFrame(top: Int) -> [UInt8] {
            var pixels = [UInt8](repeating: 255, count: width * height * 4)
            for y in 0..<height {
                let row = (y < 80 || y >= 320) ? y : top + y
                let stride = (row % 11) + 3
                let hi = row / 256
                for x in 0..<width {
                    let i = (y * width + x) * 4
                    pixels[i] = UInt8(truncatingIfNeeded: row &* 37 &+ x &* stride &+ hi &* 71)
                    pixels[i + 1] = UInt8(truncatingIfNeeded: (row &* 19 ^ (x &* 11)) &+ hi &* 113)
                    pixels[i + 2] = UInt8(truncatingIfNeeded: row &* 43 &+ x &* (stride + 2) &+ hi &* 29)
                }
            }
            return pixels
        }
        let stitcher = try #require(ScrollingCaptureFrameStitcher(firstFrame: stickyFrame(top: 0), width: width, height: height,
                                                                  ignoredTrailingColumns: 0))
        #expect(await stitcher.add(stickyFrame(top: 1000)).placement == .skipped)
        #expect(await stitcher.add(stickyFrame(top: 1000)).placement == .skipped)
        #expect(await stitcher.add(stickyFrame(top: 1050)).placement == .skipped)
        #expect(await stitcher.add(stickyFrame(top: 2000)).placement == .skipped)
        #expect(await stitcher.stitchedHeight == height)
    }

    @Test("Stitcher composites a playing video rectangle intact from a single frame instead of shearing across steps")
    func stitcherStampsPlayingVideoIntact() async throws {
        let width = 200, height = 400
        // Video sits at page rows 220..<348 (128 px tall), which crosses `cut = 300` over multiple steps.
        let videoX = 32..<160, videoY = 220..<348
        let colors: [(UInt8, UInt8, UInt8)] = [(20, 60, 220), (220, 40, 40), (30, 200, 60), (210, 180, 20)]
        let frames = (0..<4).map { step in
            pageWithVideo(top: step * 60, width: width, height: height, videoX: videoX, videoY: videoY, videoColor: colors[step])
        }
        let stitcher = try #require(ScrollingCaptureFrameStitcher(firstFrame: frames[0], width: width, height: height,
                                                                  ignoredTrailingColumns: 0))
        for step in 1..<frames.count {
            #expect(await stitcher.add(frames[step]).placement == .appended(60))
        }
        let stitched = await stitcher.makeImage()
        #expect(await stitcher.stitchedHeight == height + 180)

        // Every row inside the video rectangle in the final image must come from ONE single frame's color
        // (no horizontal seam tear mixing two timestamps across row 300).
        let topSampleIndex = (videoY.lowerBound * width + videoX.lowerBound) * 4
        let bottomSampleIndex = ((videoY.upperBound - 1) * width + videoX.lowerBound) * 4
        let topBlue = stitched[topSampleIndex + 2]
        let bottomBlue = stitched[bottomSampleIndex + 2]
        #expect(topBlue == bottomBlue, "video top blue (\(topBlue)) and bottom blue (\(bottomBlue)) must come from one intact frame")
        #expect(colors.map(\.2).contains(topBlue))

        // Upward trim back above the stamped video's bottom prunes stale stamps cleanly without overflowing.
        let back1 = pageWithVideo(top: 120, width: width, height: height, videoX: videoX, videoY: videoY, videoColor: (15, 90, 140))
        let back2 = pageWithVideo(top: 120, width: width, height: height, videoX: videoX, videoY: videoY, videoColor: (15, 90, 140))
        #expect(await stitcher.add(back1).placement == .upward(-60))
        #expect(await stitcher.add(back2).placement == .trimmed(-60))
        #expect(await stitcher.stitchedHeight == height + 120)
        #expect(await stitcher.makeImage().count == width * (height + 120) * 4)
    }

    @Test("Static fixed overlay pinned during scrolling is not stamped mid-page")
    func staticFixedOverlayIsNotStamped() async throws {
        let width = 200, height = 400
        let badgeX = 144..<184, badgeY = 40..<80
        func frameWithBadge(top: Int) -> [UInt8] {
            var pixels = pageWithVideo(top: top, width: width, height: height, videoX: 0..<0, videoY: 0..<0, videoColor: (0, 0, 0))
            for y in badgeY {
                for x in badgeX {
                    let i = (y * width + x) * 4
                    pixels[i] = 250; pixels[i + 1] = 10; pixels[i + 2] = 240
                }
            }
            return pixels
        }
        let stitcher = try #require(ScrollingCaptureFrameStitcher(firstFrame: frameWithBadge(top: 0), width: width, height: height,
                                                                  ignoredTrailingColumns: 0))
        #expect(await stitcher.add(frameWithBadge(top: 50)).placement == .appended(50))
        #expect(await stitcher.add(frameWithBadge(top: 100)).placement == .appended(50))
        let image = await stitcher.makeImage()
        // At page row 110 (where the badge sat in screen coords during step 1: 50 + 60),
        // the clean page from `first` must remain intact rather than being overwritten by the magenta badge.
        let sample = (110 * width + 160) * 4
        #expect(!(image[sample] == 250 && image[sample + 1] == 10 && image[sample + 2] == 240))
    }

    @Test("A refused jump beside a pinned sidebar stays skipped instead of locking into redrawn")
    func pinnedSidebarJumpDoesNotLockRedrawn() async throws {
        // Opus review finding 1: a 30% pinned sidebar leaves the scrolled content under 72% of the frame.
        // One refused jump (350 px) must stay `.skipped` rather than arming a motion mask over the content.
        let width = 200, height = 400, sidebarWidth = 60
        func frame(top: Int) -> [UInt8] {
            var pixels = [UInt8](repeating: 255, count: width * height * 4)
            for y in 0..<height {
                for x in 0..<width {
                    let row = x < sidebarWidth ? y : top + y
                    let stride = (row % 11) + 3
                    let hi = row / 256
                    let i = (y * width + x) * 4
                    pixels[i] = UInt8(truncatingIfNeeded: row &* 31 &+ x &* stride &+ hi &* 71)
                    pixels[i + 1] = UInt8(truncatingIfNeeded: (row &* 17 ^ (x &* 13)) &+ hi &* 113)
                    pixels[i + 2] = UInt8(truncatingIfNeeded: row &* 43 &+ x &* (stride + 2) &+ hi &* 29)
                }
            }
            return pixels
        }
        let stitcher = try #require(ScrollingCaptureFrameStitcher(firstFrame: frame(top: 0), width: width, height: height,
                                                                  ignoredTrailingColumns: 0))
        for top in [350, 400, 450, 500, 550] {
            #expect(await stitcher.add(frame(top: top)).placement == .skipped)
        }
        #expect(await stitcher.stitchedHeight == height)
    }

    @Test("Expanded matching never pulls changing toolbar rows above outputRows into the stitched output")
    func expandedMatchingNeverAppendsAboveOutputRows() async throws {
        // Opus review finding 2: translucent/changing toolbar rows 0..<40 above selection 60..<260 (cut 210).
        // A 190 px scroll would pull rows 20..<60 (including toolbar pixels) if unbounded by outputRows.lowerBound.
        let width = 200, height = 400
        func frame(top: Int, toolbarTint: UInt8) -> [UInt8] {
            var pixels = pageWithVideo(top: top, width: width, height: height, videoX: 0..<0, videoY: 0..<0, videoColor: (0, 0, 0))
            for y in 0..<40 {
                for x in 0..<width {
                    let i = (y * width + x) * 4
                    pixels[i] = toolbarTint; pixels[i + 1] = toolbarTint &+ 10; pixels[i + 2] = toolbarTint &+ 20
                }
            }
            return pixels
        }
        let stitcher = try #require(ScrollingCaptureFrameStitcher(firstFrame: frame(top: 0, toolbarTint: 40),
                                                                  width: width, height: height, outputRows: 60..<260,
                                                                  ignoredTrailingColumns: 0))
        #expect(await stitcher.add(frame(top: 190, toolbarTint: 90)).placement == .skipped)
        #expect(await stitcher.stitchedHeight == 200)
        // A normal step within `cut - outputRows.lowerBound` (150 px) still appends strictly from inside outputRows.
        #expect(await stitcher.add(frame(top: 100, toolbarTint: 120)).placement == .appended(100))
        #expect(await stitcher.stitchedHeight == 300)
    }

    @Test("Animation below a short selection near the top of the window stays redrawn at rest")
    func animationBelowShortSelectionStaysRedrawn() async throws {
        // Opus review finding 3: selection 20..<100 (cut 80) in a 400-row expanded frame while a block
        // at rows 300..<360 animates at rest (`unmovedTop == 133 > cut`). Must return `.redrawn`, not `.skipped`.
        let width = 200, height = 400
        let f0 = pageWithVideo(top: 0, width: width, height: height, videoX: 32..<168, videoY: 300..<360, videoColor: (20, 40, 200))
        let f1 = pageWithVideo(top: 0, width: width, height: height, videoX: 32..<168, videoY: 300..<360, videoColor: (200, 60, 30))
        let f2 = pageWithVideo(top: 0, width: width, height: height, videoX: 32..<168, videoY: 300..<360, videoColor: (40, 210, 80))
        let stitcher = try #require(ScrollingCaptureFrameStitcher(firstFrame: f0, width: width, height: height,
                                                                  outputRows: 20..<100, ignoredTrailingColumns: 0))
        #expect(await stitcher.add(f1).placement == .redrawn)
        #expect(await stitcher.add(f2).placement == .redrawn)
        #expect(await stitcher.stitchedHeight == 80)
    }

    @Test("An inner scroller below a tall static upper pane grows normally instead of locking at redrawn")
    func innerScrollerBelowStaticUpperPaneGrows() async throws {
        // Opus review 2 finding 1: 600-row expanded window with a 250-row static upper pane (exceeding
        // unmovedEdges's 200-row cap) and a 180-row inner scroller below it (`outputRows = 250..<430`).
        // Selection-only matching must place every 30 px scroll step without the static upper pane
        // pulling Vision/verifier to offset 0.
        let width = 200, height = 600
        func frame(scroll: Int, promoTick: Int = 0) -> [UInt8] {
            var pixels = [UInt8](repeating: 255, count: width * height * 4)
            for y in 0..<height {
                let row: Int
                if (250..<430).contains(y) {
                    row = 1000 + scroll + (y - 250)
                } else if (20..<22).contains(y) {
                    row = 5000 + promoTick * 17 + y
                } else {
                    row = y
                }
                let stride = (row % 11) + 3
                let hi = row / 256
                for x in 0..<width {
                    let i = (y * width + x) * 4
                    pixels[i] = UInt8(truncatingIfNeeded: row &* 31 &+ x &* stride &+ hi &* 71)
                    pixels[i + 1] = UInt8(truncatingIfNeeded: (row &* 17 ^ (x &* 13)) &+ hi &* 113)
                    pixels[i + 2] = UInt8(truncatingIfNeeded: row &* 43 &+ x &* (stride + 2) &+ hi &* 29)
                }
            }
            return pixels
        }
        let stitcher = try #require(ScrollingCaptureFrameStitcher(firstFrame: frame(scroll: 0, promoTick: 0),
                                                                  width: width, height: height, outputRows: 250..<430,
                                                                  ignoredTrailingColumns: 0))
        for step in 1...5 {
            #expect(await stitcher.add(frame(scroll: step * 30, promoTick: step)).placement == .appended(30))
        }
        #expect(await stitcher.stitchedHeight == 180 + 150)
    }

    @Test("A pinned playing video or animated sticky ad is never tiled down the page")
    func pinnedPlayingVideoIsNotTiledDownPage() async throws {
        // Opus review 2 finding 2: a fixed playing video sitting at screen rows 150..<230 while the
        // page scrolls in 40 px steps (with rest frames interspersed). Must never be stamped over
        // lower page rows.
        let width = 200, height = 400
        let pinX = 120..<184, pinY = 150..<230
        func frame(top: Int, tick: Int) -> [UInt8] {
            var pixels = pageWithVideo(top: top, width: width, height: height, videoX: 0..<0, videoY: 0..<0, videoColor: (0, 0, 0))
            let b: UInt8 = 250
            let g: UInt8 = UInt8(truncatingIfNeeded: 10 + (tick * 29) % 100)
            let r: UInt8 = 240
            for y in pinY {
                for x in pinX {
                    let i = (y * width + x) * 4
                    pixels[i] = b; pixels[i + 1] = g; pixels[i + 2] = r
                }
            }
            return pixels
        }
        let stitcher = try #require(ScrollingCaptureFrameStitcher(firstFrame: frame(top: 0, tick: 0),
                                                                  width: width, height: height,
                                                                  ignoredTrailingColumns: 0))
        var tick = 1
        for step in 1...8 {
            #expect(await stitcher.add(frame(top: step * 40, tick: tick)).placement == .appended(40))
            tick += 1
            // Rest frame while the pinned video keeps animating in place.
            #expect(await stitcher.add(frame(top: step * 40, tick: tick)).placement == .redrawn)
            tick += 1
        }
        let image = await stitcher.makeImage()
        // Check page rows 250..<500 inside `pinX`: none should have the pinned video's signature (B=250, R=240).
        var markerRows = 0
        for y in 250..<500 {
            let i = (y * width + 150) * 4
            if image[i] == 250 && image[i + 2] == 240 { markerRows += 1 }
        }
        #expect(markerRows == 0, "pinned playing video must not be stamped onto lower page rows (found \(markerRows))")
    }

    @Test("Expanded fallback never pastes a sticky header inside the selection into the middle of the image on large steps")
    func expandedFallbackRespectsStickyHeaderInsideSelection() async throws {
        // Opus review 3 finding 1 (N1): 600-row expanded column, 40 rows of static window chrome,
        // selection 40..<440 (height 400, cut 340) with a 60-row sticky header at its top (40..<100).
        // Steps 250..300 exceed the selection path's safe reach (`300 - 60 - 8 = 232`) and must stay
        // `.skipped` instead of letting the expanded fallback paste sticky header rows mid-page.
        let width = 200, height = 600
        func frame(top: Int) -> [UInt8] {
            var pixels = [UInt8](repeating: 255, count: width * height * 4)
            for y in 0..<height {
                let row: Int
                if y < 40 {
                    row = 9000 + y // window chrome
                } else if y < 100 {
                    row = 8000 + y // 60-row sticky header inside selection
                } else {
                    row = top + y
                }
                let stride = (row % 11) + 3
                let hi = row / 256
                for x in 0..<width {
                    let i = (y * width + x) * 4
                    pixels[i] = UInt8(truncatingIfNeeded: row &* 31 &+ x &* stride &+ hi &* 71)
                    pixels[i + 1] = UInt8(truncatingIfNeeded: (row &* 17 ^ (x &* 13)) &+ hi &* 113)
                    pixels[i + 2] = UInt8(truncatingIfNeeded: row &* 43 &+ x &* (stride + 2) &+ hi &* 29)
                }
            }
            return pixels
        }
        let first = frame(top: 0)
        for largeStep in [250, 260, 280, 300] {
            let stitcher = try #require(ScrollingCaptureFrameStitcher(firstFrame: first, width: width, height: height,
                                                                      outputRows: 40..<440, ignoredTrailingColumns: 0))
            #expect(await stitcher.add(frame(top: largeStep)).placement == .skipped,
                    "step \(largeStep) must stay skipped so sticky header rows aren't pasted mid-page")
        }
        let okStitcher = try #require(ScrollingCaptureFrameStitcher(firstFrame: first, width: width, height: height,
                                                                    outputRows: 40..<440, ignoredTrailingColumns: 0))
        #expect(await okStitcher.add(frame(top: 200)).placement == .appended(200))
        #expect(await okStitcher.stitchedHeight == 600)
    }

    @Test("A jump beside a static rail with an animated block stays skipped and recovers when scrolling back")
    func jumpBesideAnimatedRailDoesNotLockRedrawn() async throws {
        // Opus review 4 finding 1 (R & B): sticky header 0..<40 (selection 40..<440 in 500-row window),
        // scrolling content x = 0..<110, rail x = 140..<190 with animated block at rows 100..<240 and
        // static list at 260..<420. A jump from 120 to 470 must stay skipped (not lock into redrawn)
        // and scrolling back must recover.
        let width = 200, height = 500
        func frame(top: Int, tick: Int) -> [UInt8] {
            var pixels = [UInt8](repeating: 255, count: width * height * 4)
            for y in 0..<height {
                for x in 0..<width {
                    let i = (y * width + x) * 4
                    if y < 40 {
                        let v = UInt8(truncatingIfNeeded: y &* 13 &+ x &* 5)
                        pixels[i] = v; pixels[i + 1] = v; pixels[i + 2] = v
                    } else if x < 110 {
                        let row = top + (y - 40)
                        let stride = (row % 11) + 3, hi = row / 256
                        pixels[i] = UInt8(truncatingIfNeeded: row &* 31 &+ x &* stride &+ hi &* 71)
                        pixels[i + 1] = UInt8(truncatingIfNeeded: (row &* 17 ^ (x &* 13)) &+ hi &* 113)
                        pixels[i + 2] = UInt8(truncatingIfNeeded: row &* 43 &+ x &* (stride + 2) &+ hi &* 29)
                    } else if (140..<190).contains(x), (100..<240).contains(y) {
                        pixels[i] = UInt8(truncatingIfNeeded: tick &* 41 &+ x)
                        pixels[i + 1] = UInt8(truncatingIfNeeded: tick &* 29 &+ y)
                        pixels[i + 2] = 200
                    } else if (140..<190).contains(x), (260..<420).contains(y) {
                        let stride = (y % 7) + 3
                        pixels[i] = UInt8(truncatingIfNeeded: y &* 23 &+ x &* stride)
                        pixels[i + 1] = UInt8(truncatingIfNeeded: y &* 19 ^ x)
                        pixels[i + 2] = 120
                    }
                }
            }
            return pixels
        }
        let stitcher = try #require(ScrollingCaptureFrameStitcher(firstFrame: frame(top: 0, tick: 0),
                                                                  width: width, height: height, outputRows: 40..<440,
                                                                  ignoredTrailingColumns: 0))
        var tick = 1
        for top in [40, 80, 120] {
            #expect(await stitcher.add(frame(top: top, tick: tick)).placement == .appended(40))
            tick += 1
        }
        // Jump past overlap: must stay skipped, never redrawn!
        for top in [470, 510, 550, 590, 630] {
            #expect(await stitcher.add(frame(top: top, tick: tick)).placement == .skipped)
            tick += 1
        }
        // Scroll back into overlap and continue: must recover and grow!
        #expect(await stitcher.add(frame(top: 160, tick: tick)).placement == .appended(40))
        tick += 1
        #expect(await stitcher.add(frame(top: 200, tick: tick)).placement == .appended(40))
        #expect(await stitcher.stitchedHeight == 400 + 200)
    }

    @Test("Docs page with pinned nav and sticky header recovers after a large jump instead of locking out")
    func docsNavAndStickyHeaderRecoversAfterJump() async throws {
        // Opus review 4 finding 2 (D & B): pinned nav x = 0..<60, sticky header rows 40..<80
        // (selection 40..<440 in 500-row window), scrolling content x = 80..<200.
        // After a jump past overlap, continuing to scroll must keep growing rather than locking skipped.
        let width = 200, height = 500
        func frame(top: Int) -> [UInt8] {
            var pixels = [UInt8](repeating: 255, count: width * height * 4)
            for y in 0..<height {
                for x in 0..<width {
                    let row: Int
                    if y < 80 {
                        row = 9000 + y
                    } else if x < 60 {
                        row = 7000 + y
                    } else if x >= 80 {
                        row = top + y
                    } else {
                        continue
                    }
                    let stride = (row % 11) + 3, hi = row / 256
                    let i = (y * width + x) * 4
                    pixels[i] = UInt8(truncatingIfNeeded: row &* 31 &+ x &* stride &+ hi &* 71)
                    pixels[i + 1] = UInt8(truncatingIfNeeded: (row &* 17 ^ (x &* 13)) &+ hi &* 113)
                    pixels[i + 2] = UInt8(truncatingIfNeeded: row &* 43 &+ x &* (stride + 2) &+ hi &* 29)
                }
            }
            return pixels
        }
        let stitcher = try #require(ScrollingCaptureFrameStitcher(firstFrame: frame(top: 0),
                                                                  width: width, height: height, outputRows: 40..<440,
                                                                  ignoredTrailingColumns: 0))
        for top in [40, 80, 120] {
            #expect(await stitcher.add(frame(top: top)).placement == .appended(40))
        }
        // Jump past overlap, then continue scrolling in 40 px steps (or scroll back): must not lock out.
        for top in [520, 560, 600, 640, 680] {
            _ = await stitcher.add(frame(top: top))
        }
        // Scroll back into overlap with the current reference (either 120 or 560/600) and verify progress resumes.
        let heightBefore = await stitcher.stitchedHeight
        var grew = false
        for top in [160, 200, 240, 720, 760] {
            if case .appended(40) = await stitcher.add(frame(top: top)).placement { grew = true }
        }
        #expect(grew && heightBefore >= 520, "docs page must keep growing or recover after a jump")
    }

    @Test("A tall playing video spanning the middle third stays intact across rest-frame pauses")
    func tallVideoStaysIntactAcrossRestFrames() async throws {
        // Opus review 5 finding 1 (E): 200x400 selection under a 40-row sticky header, 180 px tall
        // video at x = 40..<160 scrolled in 40 px steps with a rest frame after each step. A rest
        // frame classified as sidesOnly must preserve the active motion mask so the next scroll
        // confirms movement and stamps the video intact.
        let width = 200, height = 500
        let videoX = 40..<160, videoY = 260..<440 // 180 px tall in page coords (selection starts at 40)
        func frame(top: Int, shade: UInt8) -> [UInt8] {
            var pixels = [UInt8](repeating: 255, count: width * height * 4)
            for y in 0..<height {
                for x in 0..<width {
                    let i = (y * width + x) * 4
                    if y < 80 {
                        let v = UInt8(truncatingIfNeeded: y &* 13 &+ x &* 5)
                        pixels[i] = v; pixels[i + 1] = v; pixels[i + 2] = v
                    } else {
                        let pageRow = top + (y - 40)
                        if videoY.contains(pageRow) && videoX.contains(x) {
                            pixels[i] = shade; pixels[i + 1] = shade ^ 0x20; pixels[i + 2] = shade
                        } else {
                            let stride = (pageRow % 11) + 3, hi = pageRow / 256
                            pixels[i] = UInt8(truncatingIfNeeded: pageRow &* 31 &+ x &* stride &+ hi &* 71)
                            pixels[i + 1] = UInt8(truncatingIfNeeded: (pageRow &* 17 ^ (x &* 13)) &+ hi &* 113)
                            pixels[i + 2] = UInt8(truncatingIfNeeded: pageRow &* 43 &+ x &* (stride + 2) &+ hi &* 29)
                        }
                    }
                }
            }
            return pixels
        }
        let stitcher = try #require(ScrollingCaptureFrameStitcher(firstFrame: frame(top: 0, shade: 20),
                                                                  width: width, height: height, outputRows: 40..<440,
                                                                  ignoredTrailingColumns: 0))
        var shade: UInt8 = 40
        for step in 1...10 {
            let top = step * 40
            #expect(await stitcher.add(frame(top: top, shade: shade)).placement == .appended(40))
            shade &+= 19
            // Rest frame while the video keeps playing across the middle third.
            _ = await stitcher.add(frame(top: top, shade: shade))
            shade &+= 19
        }
        let image = await stitcher.makeImage()
        let firstShade = image[(videoY.lowerBound * width + 100) * 4]
        var transitions = 0
        var prev = firstShade
        for y in (videoY.lowerBound + 1)..<videoY.upperBound {
            let current = image[(y * width + 100) * 4]
            if current != prev { transitions += 1; prev = current }
        }
        #expect(transitions == 0, "tall playing video should come from one intact frame, saw \(transitions + 1) slices")
    }
}

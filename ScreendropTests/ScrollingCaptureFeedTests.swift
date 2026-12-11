import CoreGraphics
import Foundation
import ImageIO
import Testing

private final class FeedFixtureBundle: NSObject {}

/// The feed on the Wikipedia crops `ScrollingOffsetTests` uses (600x400, CC BY-SA 4.0): frame 4 is
/// frame 3 scrolled 180 px. The selection is the top 360 rows, so 40 rows of each frame lie below it.
@Suite struct ScrollingCaptureFeedTests {
    private let selection = ScrollingCaptureOutputRect(columns: 0..<600, rows: 0..<360)

    private func frame(_ index: Int) throws -> CGImage {
        let url = try #require(Bundle(for: FeedFixtureBundle.self).url(forResource: "wikipedia-scroll-\(index)", withExtension: "png"))
        return try #require(CGImageSourceCreateWithURL(url as CFURL, nil).flatMap { CGImageSourceCreateImageAtIndex($0, 0, nil) })
    }

    private func pixels(_ image: CGImage, rows: Range<Int>) throws -> [UInt8] {
        let crop = try #require(image.cropping(to: CGRect(x: 0, y: rows.lowerBound, width: image.width, height: rows.count)))
        return try #require(ScrollingCapturePixels.bytes(of: crop, in: ScrollingCapturePixels.colorSpace(of: image)))
    }

    @Test("The live preview is the capture so far, every few pixels of every few rows")
    func previewIsTheCaptureShrunk() async throws {
        let top = try frame(3), lower = try frame(4)
        let feed = try #require(ScrollingCaptureFeed(firstFrame: top, at: 0, selection: selection, ignoredTrailingColumns: 0))
        #expect(await feed.add(lower, at: 1)?.placement == .appended(180))
        let full = try #require(await feed.makeImage())
        let preview = try #require(await feed.makePreview(maxWidth: 150))
        // 600 px across fits 150 at every fourth pixel; 540 rows give 135.
        #expect(preview.width == 150 && preview.height == 135)
        let all = try pixels(full, rows: 0..<full.height), small = try pixels(preview, rows: 0..<preview.height)
        for (x, y) in [(0, 0), (149, 0), (37, 60), (80, 100), (149, 134)] {
            let from = (y * 4 * 600 + x * 4) * 4, to = (y * 150 + x) * 4
            #expect(Array(all[from..<from + 4]) == Array(small[to..<to + 4]), "pixel \(x),\(y)")
        }
        #expect(try #require(await feed.makePreview(maxWidth: 4000)).width == 600, "never enlarged")
    }

    @Test("The preview strip sits right of the region, else left, and keeps clear of the bar")
    func previewPlacement() {
        let visible = CGRect(x: 0, y: 0, width: 1440, height: 900)
        func frame(_ rect: CGRect, bar: CGRect? = nil) -> CGRect? {
            ScrollingCapturePreviewPlacement.frame(beside: rect, visible: visible, avoiding: bar, width: 156)
        }
        #expect(frame(CGRect(x: 200, y: 100, width: 800, height: 600)) == CGRect(x: 1004, y: 100, width: 156, height: 600))
        #expect(frame(CGRect(x: 500, y: 100, width: 900, height: 600)) == CGRect(x: 340, y: 100, width: 156, height: 600))
        #expect(frame(CGRect(x: 100, y: 100, width: 1300, height: 600)) == nil)
        // A short region gets a taller strip, upward, unless the bar is in the way there.
        let short = CGRect(x: 200, y: 300, width: 300, height: 200)
        #expect(frame(short)?.height == 420 && frame(short)?.minY == 300)
        #expect(frame(short, bar: CGRect(x: 100, y: 500, width: 524, height: 76))?.height == 200)
    }

    @Test("At the end of the page the reference frame's rows below the selection go on under the capture")
    func rowsBelowComeFromTheReference() async throws {
        let top = try frame(3), lower = try frame(4)
        let feed = try #require(ScrollingCaptureFeed(firstFrame: top, at: 0, selection: selection, ignoredTrailingColumns: 0))
        #expect(await feed.add(lower, at: 1)?.placement == .appended(180))
        let plain = try #require(await feed.makeImage())
        #expect(plain.height == 360 + 180)
        let image = try #require(await feed.makeImage(rowsBelow: 360..<400))
        #expect(image.height == 360 + 180 + 40)
        #expect(try pixels(image, rows: 0..<540) == pixels(plain, rows: 0..<540))
        #expect(try pixels(image, rows: 540..<580) == pixels(lower, rows: 360..<400))
    }

    /// The frame under a grey veil: the selection's dimming caught mid-fade.
    private func veiled(_ image: CGImage) throws -> CGImage {
        let context = try #require(CGContext(data: nil, width: image.width, height: image.height, bitsPerComponent: 8,
            bytesPerRow: 0, space: ScrollingCapturePixels.colorSpace(of: image),
            bitmapInfo: CGImageAlphaInfo.noneSkipFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue))
        let all = CGRect(x: 0, y: 0, width: image.width, height: image.height)
        context.draw(image, in: all)
        context.setFillColor(gray: 0, alpha: 0.1)
        context.fill(all)
        return try #require(context.makeImage())
    }

    @Test("Before any input, a newer frame takes a stale first frame's place")
    func staleFirstFrameIsReplaced() async throws {
        let top = try frame(3), lower = try frame(4)
        // Matched against the stale frame, the scrolled one is refused.
        let stale = try #require(ScrollingCaptureFeed(firstFrame: veiled(top), at: 0, selection: selection,
                                                      ignoredTrailingColumns: 0))
        #expect(await stale.add(lower, at: 2)?.placement == .skipped)
        let feed = try #require(ScrollingCaptureFeed(firstFrame: veiled(top), at: 0, selection: selection,
                                                     ignoredTrailingColumns: 0))
        #expect(await feed.add(top, at: 1, mayReplaceFirst: true) == nil)
        #expect(await feed.add(lower, at: 2)?.placement == .appended(180))
        let image = try #require(await feed.makeImage())
        #expect(image.height == 360 + 180)
        #expect(try pixels(image, rows: 0..<360) == pixels(top, rows: 0..<360))
    }

    @Test("Before any input, a frame that moved is placed as always, and once rows are appended one that doesn't fit is refused")
    func onlyAnUnfittingFirstIsReplaced() async throws {
        let top = try frame(3), lower = try frame(4)
        // A page that scrolls itself, or a scroll the input check missed, still stitches.
        let feed = try #require(ScrollingCaptureFeed(firstFrame: top, at: 0, selection: selection, ignoredTrailingColumns: 0))
        #expect(await feed.add(lower, at: 1, mayReplaceFirst: true)?.placement == .appended(180))
        // A frame that doesn't fit then waits for one that does, as without the flag.
        let unfitting = try veiled(lower)
        #expect(await feed.add(unfitting, at: 2, mayReplaceFirst: true)?.placement == .skipped)
        #expect(try #require(await feed.makeImage()).height == 360 + 180)
    }

    @Test("A repeat of an upward frame trims, as one notch back up needs; later repeats are dropped")
    func upwardRepeatTrims() async throws {
        let top = try frame(3), lower = try frame(4)
        let feed = try #require(ScrollingCaptureFeed(firstFrame: top, at: 0, selection: selection, ignoredTrailingColumns: 0))
        #expect(await feed.add(lower, at: 1)?.placement == .appended(180))
        #expect(await feed.add(top, at: 2)?.placement == .upward(-180))
        #expect(await feed.add(top, at: 3)?.placement == .trimmed(-180))
        #expect(await feed.add(top, at: 4) == nil)
        #expect(try #require(await feed.makeImage()).height == 360)
    }

    @Test("Frame dump finish metadata records reason, clock times, and height without altering frames.jsonl")
    func frameDumpWritesFinishMetadata() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("scroll-dump-\(UUID())")
        defer { try? FileManager.default.removeItem(at: folder) }
        let dump = try #require(ScrollingCaptureFrameDump(folder: folder, width: 600, height: 360, ignoredTrailingColumns: 0))
        dump.write(index: 0, time: 12.5, frame: nil, verifiedOffset: 0, action: "first")
        dump.writeFinish(reason: "endOfPage", at: 15.25, wallTime: 1_700_000_000, height: 1080)
        await dump.flushForTesting()
        let frames = try String(contentsOf: folder.appendingPathComponent("frames.jsonl"), encoding: .utf8)
        #expect(frames.split(separator: "\n").count == 1)
        let finishData = try Data(contentsOf: folder.appendingPathComponent("finish.json"))
        let finish = try #require(try JSONSerialization.jsonObject(with: finishData) as? [String: Any])
        #expect(finish["reason"] as? String == "endOfPage")
        #expect(finish["machTime"] as? Double == 15.25)
        #expect(finish["wallTime"] as? Double == 1_700_000_000)
        #expect(finish["height"] as? Int == 1080)
    }

    @Test("Bridge ignores evicted frames older than the last placed frame, preserves newer ones, and stops on upward")
    func bridgeIgnoresStaleAndUpwardFrames() async throws {
        let top = try frame(3), lower = try frame(4), far = try frame(25)
        let stream = ScrollingCaptureStream()
        // Slot + evicted frames older than lastPlacedTime (t=1.0), plus one newer frame (t=2.5).
        stream.enqueue(.init(image: top, time: 0.5))
        stream.enqueue(.init(image: top, time: 0.6))
        stream.enqueue(.init(image: far, time: 2.5))
        stream.enqueue(.init(image: far, time: 3.0)) // pushes t=2.5 into ring while t=3.0 sits in slot

        let feed = try #require(ScrollingCaptureFeed(firstFrame: top, at: 0, selection: selection, ignoredTrailingColumns: 0))
        var lastPlacedTime = 0.0
        let placed = try #require(await ScrollingCaptureFeed.addWithBridge(
            frame: .init(image: lower, time: 1.0), to: feed, stream: stream,
            lastPlacedTime: &lastPlacedTime, mayReplaceFirst: false, maximumHeight: 16_384))
        #expect(placed.update.placement == .appended(180))
        #expect(lastPlacedTime == 1.0)

        // Skipping frame at t=2.0 must NOT replay t=0.5/0.6 (which would trim height back to 360)
        // and must NOT discard the newer frame at t=2.5.
        let skipped = try #require(await ScrollingCaptureFeed.addWithBridge(
            frame: .init(image: far, time: 2.0), to: feed, stream: stream,
            lastPlacedTime: &lastPlacedTime, mayReplaceFirst: false, maximumHeight: 16_384))
        #expect(skipped.update.placement == .skipped)
        #expect(skipped.time == 2.0)
        #expect(try #require(await feed.makeImage()).height == 540)
        #expect(stream.drainDroppedFrames(after: 1.0, before: 3.0).map(\.time) == [2.5])

        // A bridged frame between lastPlacedTime and frame.time that moves upward is refused
        // without mutating stitcher state, so a following real upward frame does not trim.
        stream.enqueue(.init(image: top, time: 2.2))
        stream.enqueue(.init(image: far, time: 2.4))
        let veiledFar = try veiled(far)
        let upward = try #require(await ScrollingCaptureFeed.addWithBridge(
            frame: .init(image: veiledFar, time: 2.5), to: feed, stream: stream,
            lastPlacedTime: &lastPlacedTime, mayReplaceFirst: false, maximumHeight: 16_384))
        #expect(upward.update.placement == .skipped)
        #expect(upward.update.height == 540)
        #expect(upward.time == 2.5)
        #expect(try #require(await feed.makeImage()).height == 540)

        let nextUpward = try #require(await ScrollingCaptureFeed.addWithBridge(
            frame: .init(image: top, time: 2.6), to: feed, stream: stream,
            lastPlacedTime: &lastPlacedTime, mayReplaceFirst: false, maximumHeight: 16_384))
        #expect(nextUpward.update.placement == .upward(-180))
        #expect(nextUpward.update.height == 540)
        #expect(try #require(await feed.makeImage()).height == 540)
    }

    @Test("Skipped frames report skippedUnmoved only when Vision's bands agree on zero shift")
    func skippedUnmovedDistinguishesStationaryAnimationFromScroll() async throws {
        let top = try frame(3), lower = try frame(4), far = try frame(25)
        let feed = try #require(ScrollingCaptureFeed(firstFrame: top, at: 0, selection: selection, ignoredTrailingColumns: 0))

        // Stationary content veiled (simulates an overlay/animation defeating exact pixel verification):
        // Vision's bands still agree on offset 0 -> skippedUnmoved is true.
        let unmoved = try #require(await feed.add(try veiled(top), at: 1))
        #expect(unmoved.placement == .skipped)
        #expect(unmoved.keepsChanging)
        #expect(unmoved.skippedUnmoved)

        // Scrolled content veiled (offset 180 != 0): keepsChanging is true, but skippedUnmoved is false.
        let moved = try #require(await feed.add(try veiled(lower), at: 2))
        #expect(moved.placement == .skipped)
        #expect(moved.keepsChanging)
        #expect(!moved.skippedUnmoved)

        // Jumped past overlap: neither keepsChanging nor skippedUnmoved.
        let jumped = try #require(await feed.add(far, at: 3))
        #expect(jumped.placement == .skipped)
        #expect(!jumped.keepsChanging)
        #expect(!jumped.skippedUnmoved)
    }

    @Test("Expanded vertical matching aligns a video-filled selection while outputting only the selection")
    func expandedVerticalMatchingAlignsVideoFilledSelection() async throws {
        // Synthetic 600x400 window scrolling 60 px down; the user drew a short selection (rows 80..<220,
        // height 140, cut 185) and a changing video covers 100% of it. Cropped to the selection alone,
        // nothing matches (`.skipped`); with matchingRows = 0..<400, the static rows above and below
        // lock onto offset 60 while the stitched output keeps only the selection height (140 + 60)
        // and appends strictly from inside outputRows (125..<185).
        func windowFrame(top: Int, videoGray: UInt8) throws -> CGImage {
            let width = 600, height = 400
            var pixels = [UInt8](repeating: 255, count: width * height * 4)
            for y in 0..<height {
                let pageRow = top + y
                let inVideo = (80..<220).contains(pageRow)
                for x in 0..<width {
                    let i = (y * width + x) * 4
                    if inVideo {
                        let gx = UInt8(truncatingIfNeeded: videoGray &+ UInt8(truncatingIfNeeded: x &* 3))
                        pixels[i] = gx; pixels[i + 1] = videoGray; pixels[i + 2] = videoGray ^ 0x40
                    } else if pageRow % 6 < 5 {
                        let stride = (pageRow % 11) + 3
                        let hi = pageRow / 256
                        pixels[i] = UInt8(truncatingIfNeeded: pageRow &* 31 &+ x &* stride &+ hi &* 71)
                        pixels[i + 1] = UInt8(truncatingIfNeeded: (pageRow &* 17 ^ (x &* 13)) &+ hi &* 113)
                        pixels[i + 2] = UInt8(truncatingIfNeeded: pageRow &* 43 &+ x &* (stride + 2) &+ hi &* 29)
                    }
                }
            }
            return try #require(ScrollingCapturePixels.image(pixels, width: width, height: height,
                                                             colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!))
        }
        let top = try windowFrame(top: 0, videoGray: 40)
        let lower = try windowFrame(top: 60, videoGray: 200)
        let shortSelection = ScrollingCaptureOutputRect(columns: 0..<600, rows: 80..<220)

        let unexpanded = try #require(ScrollingCaptureFeed(firstFrame: top, at: 0, selection: shortSelection,
                                                           ignoredTrailingColumns: 0))
        let unexpandedUpdate = try #require(await unexpanded.add(lower, at: 1))
        #expect(unexpandedUpdate.placement == .skipped)

        let feed = try #require(ScrollingCaptureFeed(firstFrame: top, at: 0, selection: shortSelection,
                                                     matchingRows: 0..<400, ignoredTrailingColumns: 0))
        let update = try #require(await feed.add(lower, at: 1))
        #expect(update.placement == .appended(60))
        let stitched = try #require(await feed.makeImage())
        #expect(stitched.width == 600)
        #expect(stitched.height == 140 + 60)
    }

    @Test("Oversized jump on a short expanded selection does not report keepsChanging video advice")
    func oversizedJumpOnShortExpandedSelectionDoesNotReportKeepsChanging() async throws {
        // Opus review 2 finding 3: 200-row selection in a 600-row expanded column with a 250 px jump.
        // `canConfirm` must measure against `outputRows.count` (200), not `captureRect.height` (600),
        // so the bar shows "This view doesn't line up yet" instead of bogus video advice.
        func tallFrame(top: Int) throws -> CGImage {
            let width = 200, height = 600
            var pixels = [UInt8](repeating: 255, count: width * height * 4)
            for y in 0..<height {
                let row = top + y
                let stride = (row % 11) + 3
                let hi = row / 256
                for x in 0..<width {
                    let i = (y * width + x) * 4
                    pixels[i] = UInt8(truncatingIfNeeded: row &* 31 &+ x &* stride &+ hi &* 71)
                    pixels[i + 1] = UInt8(truncatingIfNeeded: (row &* 17 ^ (x &* 13)) &+ hi &* 113)
                    pixels[i + 2] = UInt8(truncatingIfNeeded: row &* 43 &+ x &* (stride + 2) &+ hi &* 29)
                }
            }
            return try #require(ScrollingCapturePixels.image(pixels, width: width, height: height,
                                                             colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!))
        }
        let shortSelection = ScrollingCaptureOutputRect(columns: 0..<200, rows: 100..<300)
        let feed = try #require(ScrollingCaptureFeed(firstFrame: try tallFrame(top: 0), at: 0,
                                                     selection: shortSelection, matchingRows: 0..<600,
                                                     ignoredTrailingColumns: 0))
        let update = try #require(await feed.add(try tallFrame(top: 250), at: 1))
        #expect(update.placement == .skipped)
        #expect(!update.keepsChanging)
    }
}

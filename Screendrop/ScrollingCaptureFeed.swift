import CoreGraphics
import Foundation

/// Scrolling Capture's frames on their way to the stitcher: each stream frame
/// is cropped to the selection, placed (Vision proposes, exact pixels confirm,
/// the stitcher skips what doesn't fit) and written to the frame dump when it's
/// on. The presenter drives it, and so does the corpus replay
/// (scripts/scroll-corpus-replay.swift), so both take this one path.
actor ScrollingCaptureFeed {
    struct Update: Sendable {
        let placement: ScrollingCaptureFrameStitcher.Placement
        /// The stitched height so far, in pixels.
        let height: Int
        /// The frame was skipped, though Vision's bands agree on an offset the
        /// verifier could confirm: the view still overlaps the reference, so
        /// something on the page changed (a video, an animation, a hover)
        /// rather than the view scrolling past what fits. Over the corpus's
        /// 277 refused frames this says 78 changing and 117 not at 1 s
        /// (no-overlap jumps say not); Vision's candidate alone said
        /// changing for all but 6, jumps included (scroll-corpus-run).
        let keepsChanging: Bool
        /// The frame was skipped, yet Vision's bands agree the view did not move
        /// (`offset == 0`): something inside the region is animating while the page
        /// itself is stationary.
        let skippedUnmoved: Bool
    }

    private var stitcher: ScrollingCaptureFrameStitcher
    private let dump: ScrollingCaptureFrameDump?
    /// Vertically expanded matching rect (selection columns, expanded rows) cropped out of each stream frame.
    private let captureRect: CGRect
    /// Selection rows inside `captureRect` that belong to the exported output.
    private let outputRows: Range<Int>
    private let frameSize: CGSize
    private let colorSpace: CGColorSpace
    private let ignoredTrailingColumns: Int
    private var index = 0
    private var reference = 0
    /// The reference frame as captured, uncropped: what lies below the selection at the end of the page.
    private var referenceFrame: CGImage
    /// The last frame added, placed or not.
    private var previous: [UInt8]?
    /// The last frame was placed `.upward`: a repeat of it is the second look that trims.
    private var previousWasUpward = false

    init?(firstFrame: CGImage, at time: TimeInterval = ScrollingCaptureSampleTiming.now(),
          selection rect: ScrollingCaptureOutputRect, matchingRows: Range<Int>? = nil, ignoredTrailingColumns: Int) {
        let matchRows = matchingRows.flatMap {
            let lower = max(0, min($0.lowerBound, rect.rows.lowerBound))
            let upper = min(firstFrame.height, max($0.upperBound, rect.rows.upperBound))
            return lower < upper ? lower..<upper : nil
        } ?? rect.rows
        let captureRect = CGRect(x: rect.columns.lowerBound, y: matchRows.lowerBound,
                                 width: rect.columns.count, height: matchRows.count)
        let outRows = (rect.rows.lowerBound - matchRows.lowerBound)..<(rect.rows.upperBound - matchRows.lowerBound)
        let space = ScrollingCapturePixels.colorSpace(of: firstFrame)
        guard let cropped = Self.crop(firstFrame, to: captureRect),
              let pixels = ScrollingCapturePixels.bytes(of: cropped, in: space),
              let stitcher = ScrollingCaptureFrameStitcher(firstFrame: pixels, width: cropped.width,
                  height: cropped.height, outputRows: outRows, ignoredTrailingColumns: ignoredTrailingColumns) else { return nil }
        self.stitcher = stitcher
        self.captureRect = captureRect
        self.outputRows = outRows
        frameSize = CGSize(width: firstFrame.width, height: firstFrame.height)
        colorSpace = space
        self.ignoredTrailingColumns = ignoredTrailingColumns
        referenceFrame = firstFrame
        previous = pixels
        dump = ScrollingCaptureFrameDump(width: cropped.width, height: cropped.height,
                                         ignoredTrailingColumns: ignoredTrailingColumns)
        dump?.write(index: 0, time: time, frame: cropped, verifiedOffset: 0, action: "first")
    }

    /// Nil when the frame repeats the one before over the compared columns: nothing new to
    /// place, and auto-scroll mustn't take it for the view still moving. A repeat of a frame
    /// placed `.upward` still goes through: one notch back up gives a single distinct frame,
    /// and its repeat at rest is what confirms it and trims, as on main.
    ///
    /// With `mayReplaceFirst` (no input that could scroll the view yet), a frame that didn't move,
    /// or doesn't fit, takes the first frame's place while nothing is appended, and is nil too: the
    /// first can be stale (the selection's dimming caught mid-fade) and would refuse every frame
    /// after it. A frame that moved is placed as always (a page that scrolls itself).
    func add(_ frame: CGImage, at time: TimeInterval, mayReplaceFirst: Bool = false, allowUpward: Bool = true) async -> Update? {
        let cropped = CGSize(width: frame.width, height: frame.height) == frameSize ? Self.crop(frame, to: captureRect) : nil
        let pixels = cropped.flatMap { ScrollingCapturePixels.bytes(of: $0, in: colorSpace) }
        if !previousWasUpward, let pixels, let previous, ScrollingCaptureOffsetVerifier.sameView(pixels, previous,
               width: Int(captureRect.width), height: Int(captureRect.height),
               ignoredTrailingColumns: ignoredTrailingColumns, rows: outputRows) {
            return nil
        }
        let oldPrevious = previous
        previous = pixels
        index += 1
        // A frame that can't be read goes to the stitcher as one that doesn't
        // fit, so it also breaks a run of upward frames.
        let (placement, candidate) = await stitcher.add(pixels ?? [], allowUpward: allowUpward)
        if !allowUpward, placement == .skipped { previous = oldPrevious }
        if placement == .skipped || placement == .redrawn, mayReplaceFirst, let pixels, let cropped,
           await stitcher.stitchedHeight == outputRows.count,
           let restarted = ScrollingCaptureFrameStitcher(firstFrame: pixels, width: cropped.width,
               height: cropped.height, outputRows: outputRows, ignoredTrailingColumns: ignoredTrailingColumns) {
            stitcher = restarted
            reference = index
            referenceFrame = frame
            previousWasUpward = false
            dump?.write(index: index, time: time, frame: cropped, verifiedOffset: 0, action: "first")
            return nil
        }
        let keepsChanging = placement == .skipped && candidate.map {
            $0.bandsAgree && ScrollingCaptureOffsetVerifier.canConfirm($0.offset, height: outputRows.count)
        } ?? false
        let skippedUnmoved = placement == .skipped && candidate.map {
            $0.bandsAgree && $0.offset == 0
        } ?? false
        dump?.write(index: index, time: time, frame: cropped, reference: reference, candidateOffset: candidate?.offset,
                    verifiedOffset: placement.offset, action: String(String(describing: placement).prefix { $0 != "(" }))
        if placement.isReference {
            reference = index
            referenceFrame = frame
        }
        if case .upward = placement { previousWasUpward = true } else { previousWasUpward = false }
        return Update(placement: placement, height: await stitcher.stitchedHeight, keepsChanging: keepsChanging,
                      skippedUnmoved: skippedUnmoved)
    }

    /// Records when and why the session finished in the frame dump, if tracing is enabled.
    func finishTrace(reason: String, at time: TimeInterval) async {
        let height = await stitcher.stitchedHeight
        dump?.writeFinish(reason: reason, at: time, height: height)
    }

    /// Adds `frame` to `feed`, bridging across any intermediate frames evicted from `stream`
    /// strictly after `lastPlacedTime` and before `frame.time` when `frame` is skipped.
    /// Stale frames (`<= lastPlacedTime`) are dropped, newer frames (`>= frame.time`) are kept,
    /// and bridged frames pass `allowUpward: false` so an upward offset stays `.skipped`
    /// without mutating stitcher or feed state.
    @MainActor
    static func addWithBridge(
        frame: ScrollingCaptureStream.Frame,
        to feed: ScrollingCaptureFeed,
        stream: ScrollingCaptureStream,
        lastPlacedTime: inout TimeInterval,
        mayReplaceFirst: Bool,
        maximumHeight: Int,
        shouldContinue: () -> Bool = { true }
    ) async -> (update: Update, time: TimeInterval)? {
        guard var update = await feed.add(frame.image, at: frame.time, mayReplaceFirst: mayReplaceFirst) else {
            return nil
        }
        if update.placement != .skipped {
            lastPlacedTime = max(lastPlacedTime, frame.time)
            stream.dropFrames(through: frame.time)
            return (update, frame.time)
        }
        guard !mayReplaceFirst else { return (update, frame.time) }
        let dropped = stream.drainDroppedFrames(after: lastPlacedTime, before: frame.time)
        var bridged = false
        var latestTime = frame.time
        for mid in dropped {
            guard shouldContinue() else { break }
            guard let midUpdate = await feed.add(mid.image, at: mid.time, mayReplaceFirst: false, allowUpward: false) else { continue }
            switch midUpdate.placement {
            case .appended, .redrawn:
                bridged = true
                update = midUpdate
                latestTime = mid.time
                lastPlacedTime = max(lastPlacedTime, mid.time)
                stream.dropFrames(through: mid.time)
                if midUpdate.height >= maximumHeight { return (update, latestTime) }
            case .upward, .trimmed, .restarted, .skipped:
                continue
            }
        }
        if bridged, update.height < maximumHeight,
           let retried = await feed.add(frame.image, at: frame.time, mayReplaceFirst: false) {
            update = retried
            latestTime = frame.time
            if retried.placement != .skipped {
                lastPlacedTime = max(lastPlacedTime, frame.time)
                stream.dropFrames(through: frame.time)
            }
        }
        return (update, latestTime)
    }

    /// The stitched capture; with `rowsBelow` (frame rows), the reference frame's rows there go on under
    /// it, over the selection's columns: the window below the selection at the end of the page.
    func makeImage(rowsBelow: Range<Int>? = nil) async -> CGImage? {
        let width = Int(captureRect.width)
        let below = rowsBelow.flatMap { rows in
            referenceFrame.cropping(to: CGRect(x: Int(captureRect.minX), y: rows.lowerBound, width: width, height: rows.count))
        }.flatMap { ScrollingCapturePixels.bytes(of: $0, in: colorSpace) } ?? []
        let data = await stitcher.makeImageData(appending: below)
        return ScrollingCapturePixels.image(data: data, width: width, height: data.count / (width * 4), colorSpace: colorSpace)
    }

    /// The capture so far, no wider than `maxWidth` pixels, for the live preview beside the region.
    func makePreview(maxWidth: Int) async -> CGImage? {
        let preview = await stitcher.preview(maxWidth: maxWidth)
        return ScrollingCapturePixels.image(preview.pixels, width: preview.width, height: preview.height, colorSpace: colorSpace)
    }

    private static func crop(_ frame: CGImage, to selection: CGRect) -> CGImage? {
        guard CGRect(x: 0, y: 0, width: frame.width, height: frame.height).contains(selection) else { return nil }
        return frame.cropping(to: selection)
    }
}

import Foundation

/// Vision proposes, exact pixels confirm, no frame is lost: each frame is
/// placed against the last reference frame, or skipped until one fits.
/// Frames are tightly packed BGRA, all the size of the first.
///
/// The output is the first frame down to the cut, every row appended since,
/// then the last reference frame from the cut down: the rows below the cut are
/// held back (see `ScrollingCaptureOffsetVerifier.heldBackFraction`). Every
/// output pixel comes from a captured row; repeated sticky content stays visible.
actor ScrollingCaptureFrameStitcher {
    enum Placement: Equatable, Sendable {
        /// Moved up by this many rows; they were appended.
        case appended(Int)
        /// Didn't move: the page redrew in place, nothing appended.
        case redrawn
        /// Moved back down this far (negative), the first frame in a row to
        /// do so: nothing changes yet, so one stray frame can't trim.
        case upward(Int)
        /// Moved back down again: the output was cut back to end with it.
        case trimmed(Int)
        /// Moved back down again, above where the output began: it starts
        /// over from this frame.
        case restarted(Int)
        /// Not verified: the reference stays, and the next frame is compared
        /// with it.
        case skipped

        var offset: Int? {
            switch self {
            case .appended(let k), .upward(let k), .trimmed(let k), .restarted(let k): k
            case .redrawn: 0
            case .skipped: nil
            }
        }

        /// The frame became the reference the next one is compared with.
        var isReference: Bool {
            switch self {
            case .appended, .redrawn, .trimmed, .restarted: true
            case .upward, .skipped: false
            }
        }
    }

    private struct VideoStamp {
        let x: Range<Int>
        let pageY: Range<Int>
        let margin: Int
        let pixels: [UInt8]
    }

    private let width: Int
    private let height: Int
    /// Rows of each frame that belong to the exported selection (`0..<height` when unexpanded).
    private let outputRows: Range<Int>
    private let ignoredTrailingColumns: Int
    /// Rows above it are appended; rows below it are held back.
    // ponytail: a sticky footer taller than the held-back quarter is appended
    // into every slice; cut at the top of the footer (`ScrollingCaptureOffsetVerifier.unmovedEdges`) when
    // a capture shows one.
    private let cut: Int
    private var first: [UInt8]
    private var appended: [UInt8] = []
    private var last: [UInt8]
    /// The last frame was verified moving back down: the next one that does trims.
    private var lastWasUpward = false
    /// The last offset appended: tried when Vision's candidate doesn't verify.
    private var lastStep: Int?
    /// Live-changing rectangles (video/GIF/animation) in `last`'s frame coordinates.
    private var activeMotionRects: [ScrollingCaptureMotionRect] = []
    /// Single-frame stationary change rects that covered the entire unmoved-edges band (not yet
    /// distinguished from a jump between sticky chrome). Used only to verify non-zero scrolls.
    private var tentativeMotionRects: [ScrollingCaptureMotionRect] = []
    /// Most recent skipped frame, used to detect stationary motion on a scrolled screen.
    private var previousSkipped: [UInt8]?
    /// Intact single-frame pixel snapshots for page-attached playing videos.
    private var stamps: [VideoStamp] = []

    init?(firstFrame: [UInt8], width: Int, height: Int, outputRows: Range<Int>? = nil, ignoredTrailingColumns: Int) {
        let rows = outputRows ?? 0..<height
        guard width > 0, height > 0, firstFrame.count == width * height * 4,
              rows.lowerBound >= 0, rows.upperBound <= height, !rows.isEmpty else { return nil }
        self.width = width
        self.height = height
        self.outputRows = rows
        self.ignoredTrailingColumns = ignoredTrailingColumns
        cut = ScrollingCaptureOffsetVerifier.cut(in: rows)
        first = firstFrame
        last = firstFrame
    }

    var stitchedHeight: Int { outputRows.count + appended.count / (width * 4) }

    /// Where the frame went, and Vision's candidate against the reference
    /// (nil when it had none), for the frame dump and the bar's message.
    func add(_ frame: [UInt8], allowUpward: Bool = true) -> (placement: Placement, candidate: ScrollingCaptureOffsetEstimator.Candidate?) {
        guard frame.count == last.count else { lastWasUpward = false; return (.skipped, nil) }
        let candidate = ScrollingCaptureOffsetEstimator.candidate(from: last, to: frame,
            width: width, height: height, ignoredTrailingColumns: ignoredTrailingColumns,
            maskedRects: activeMotionRects)
        let wasUpward = lastWasUpward
        let placement = place(frame, candidate: candidate?.offset, alternatives: candidate?.alternatives ?? [],
                              bands: candidate?.bands ?? [], allowUpward: allowUpward,
                              maskedRects: activeMotionRects)
        if placement != .skipped {
            return (placement, candidate)
        }
        if let fallback = ScrollingCaptureOffsetVerifier.uniqueLineUpCandidate(from: last, to: frame, width: width,
               height: height, ignoredTrailingColumns: ignoredTrailingColumns, maskedRects: activeMotionRects),
           let found = ScrollingCaptureOffsetVerifier.verifiedOffset(candidates: [fallback],
               votes: candidate?.bands ?? [], from: last, to: frame, width: width, height: height,
               ignoredTrailingColumns: ignoredTrailingColumns, maskedRects: activeMotionRects),
           found.offset != 0, abs(found.offset - fallback) <= ScrollingCaptureOffsetVerifier.search {
            lastWasUpward = wasUpward
            return (apply(found, to: frame, allowUpward: allowUpward), candidate)
        }
        // If a prior stationary frame left a tentative full-band mask, try verifying a non-zero
        // scroll against `last` with it (never offset 0, so a sticky-chrome jump still refuses).
        if !tentativeMotionRects.isEmpty {
            let maskedCandidate = ScrollingCaptureOffsetEstimator.candidate(from: last, to: frame,
                width: width, height: height, ignoredTrailingColumns: ignoredTrailingColumns,
                maskedRects: tentativeMotionRects)
            let lineUp = ScrollingCaptureOffsetVerifier.uniqueLineUpCandidate(from: last, to: frame,
                width: width, height: height, ignoredTrailingColumns: ignoredTrailingColumns,
                maskedRects: tentativeMotionRects)
            let candidates = Array(Set([maskedCandidate?.offset, lineUp, lastStep].compactMap { $0 }
                + (maskedCandidate?.alternatives ?? [])).filter { $0 != 0 })
            if !candidates.isEmpty,
               let found = ScrollingCaptureOffsetVerifier.verifiedOffset(candidates: candidates,
                   votes: maskedCandidate?.bands ?? [], from: last, to: frame, width: width, height: height,
                   ignoredTrailingColumns: ignoredTrailingColumns, maskedRects: tentativeMotionRects),
               found.offset != 0 {
                lastWasUpward = wasUpward
                activeMotionRects = tentativeMotionRects
                return (apply(found, to: frame, allowUpward: allowUpward), maskedCandidate ?? candidate)
            }
        }
        // Stationary motion rescue: a wide playing video on an unmoved screen can push exact
        // agreement below 0.30 before any mask exists. Detecting it at offset 0 primes the mask.
        let stationary = ScrollingCaptureMotionDetector.detect(from: last, to: frame, offset: 0,
            width: width, height: height, ignoredTrailingColumns: ignoredTrailingColumns)
        if !stationary.isEmpty {
            if let found = ScrollingCaptureOffsetVerifier.verifiedOffset(candidates: [0],
                votes: candidate?.bands ?? [], from: last, to: frame, width: width, height: height,
                ignoredTrailingColumns: ignoredTrailingColumns, maskedRects: stationary) {
                if found.offset == 0 && !found.sidesOnly {
                    lastWasUpward = wasUpward
                    activeMotionRects = stationary
                    return (apply(found, to: frame, allowUpward: allowUpward, detectedMotion: stationary), candidate)
                }
                // A sides-only 0 means only a pinned sidebar matched while everything between moved:
                // never accept it as redrawn or arm an active mask. Only hold as tentative if the
                // changed region is vertically bounded (not a full-height scrolled content column).
                if stationary.allSatisfy({ $0.y.lowerBound > 0 || $0.y.upperBound < height }) {
                    tentativeMotionRects = stationary
                }
                previousSkipped = frame
                return (.skipped, candidate)
            }
            // `stationary` covered the entire unmoved-edges band (indistinguishable from a jump
            // between a sticky header and sticky footer at offset 0). Keep `last` unchanged and
            // hold it as tentative so the next non-zero scroll can still verify against `last`.
            tentativeMotionRects = stationary
            previousSkipped = frame
            return (.skipped, candidate)
        }
        // Scrolled-onto-video rescue: two consecutive skipped frames on the new view reveal the
        // video's rect in `frame`, letting us match the static pixels around it against `last`.
        if let skippedPrev = previousSkipped {
            let newMask = ScrollingCaptureMotionDetector.detect(from: skippedPrev, to: frame, offset: 0,
                width: width, height: height, ignoredTrailingColumns: ignoredTrailingColumns)
            if !newMask.isEmpty {
                let maskedCandidate = ScrollingCaptureOffsetEstimator.candidate(from: last, to: frame,
                    width: width, height: height, ignoredTrailingColumns: ignoredTrailingColumns,
                    maskedRects: activeMotionRects, maskedNewRects: newMask)
                let lineUp = ScrollingCaptureOffsetVerifier.uniqueLineUpCandidate(from: last, to: frame,
                    width: width, height: height, ignoredTrailingColumns: ignoredTrailingColumns,
                    maskedRects: activeMotionRects, maskedNewRects: newMask)
                let candidates = Array(Set([maskedCandidate?.offset, lineUp, lastStep].compactMap { $0 }
                    + (maskedCandidate?.alternatives ?? [])))
                if let found = ScrollingCaptureOffsetVerifier.verifiedOffset(candidates: candidates,
                    votes: maskedCandidate?.bands ?? [], from: last, to: frame, width: width, height: height,
                    ignoredTrailingColumns: ignoredTrailingColumns,
                    maskedRects: activeMotionRects, maskedNewRects: newMask),
                   !found.sidesOnly {
                    lastWasUpward = wasUpward
                    return (apply(found, to: frame, allowUpward: allowUpward, detectedMotion: newMask), maskedCandidate ?? candidate)
                }
            }
        }
        previousSkipped = frame
        return (.skipped, candidate)
    }

    /// Places a frame against the reference at Vision's candidate.
    /// - It says the view didn't move: a shift two of Vision's bands agree on, confirmed exactly,
    ///   wins instead. With a sidebar pinned on each side, the pinned columns alone confirm 0.
    /// - It doesn't verify: the last step appended and those shifts are tried. On repeating rows
    ///   (log lines, table rows) Vision can land a whole repeat off, and steady scrolling
    ///   (auto-scroll's equal steps) repeats the last step.
    /// The last step never overrides a confirmed 0 (at rest, rows repeating at that distance would
    /// confirm it too), unless still side columns alone confirmed it: then the content between them
    /// moved, and the last step and each band's own shift are tried there. Of two shifts far apart that
    /// both verify, the one most of Vision's bands saw wins (`ScrollingCaptureOffsetVerifier`'s votes).
    func place(_ frame: [UInt8], candidate: Int?, alternatives: [Int] = [], bands: [Int] = [],
               allowUpward: Bool = true, maskedRects: [ScrollingCaptureMotionRect] = []) -> Placement {
        func verified(_ candidates: [Int]) -> ScrollingCaptureOffsetVerifier.Verified? {
            ScrollingCaptureOffsetVerifier.verifiedOffset(candidates: candidates, votes: bands, from: last, to: frame,
                width: width, height: height, ignoredTrailingColumns: ignoredTrailingColumns, maskedRects: maskedRects)
        }
        let moved = alternatives.filter { $0 != 0 && $0 != candidate }
        var found = candidate.flatMap { verified([$0]) }
        if found?.sidesOnly == true {
            let retried = verified(Array(Set(moved + bands + [lastStep].compactMap { $0 }).filter { $0 != 0 }))
            found = maskedRects.isEmpty ? (retried ?? found) : retried
        } else if found?.offset == 0, !moved.isEmpty {
            found = verified(moved) ?? found
        } else if found == nil {
            found = verified(Array(Set(moved + [lastStep].compactMap { $0 }.filter { $0 != candidate })))
        }
        guard frame.count == last.count, let found else {
            // A skipped frame breaks a run of upward frames.
            lastWasUpward = false
            return .skipped
        }
        return apply(found, to: frame, allowUpward: allowUpward)
    }

    private func apply(_ found: ScrollingCaptureOffsetVerifier.Verified, to frame: [UInt8],
                       allowUpward: Bool = true, detectedMotion: [ScrollingCaptureMotionRect]? = nil) -> Placement {
        let k = found.offset, rowBytes = width * 4
        if k < 0 {
            guard allowUpward else {
                lastWasUpward = false
                return .skipped
            }
            defer { lastWasUpward = true }
            guard lastWasUpward else { return .upward(k) }
            last = frame
            previousSkipped = nil
            activeMotionRects = []
            tentativeMotionRects = []
            guard -k * rowBytes <= appended.count else {
                first = frame
                appended = []
                stamps = []
                return .restarted(k)
            }
            appended.removeLast(-k * rowBytes)
            let newHeight = stitchedHeight
            stamps.removeAll { $0.pageY.upperBound > newHeight }
            return .trimmed(k)
        }
        lastWasUpward = false
        // When appending rows (`k > 0`), never pull from above `outputRows.lowerBound` (which
        // may hold window toolbars, translucent blur chrome, or an upper split pane when
        // matching uses vertically expanded frames). At `k == 0`, nothing is appended.
        if k > 0 {
            guard k < cut, cut - k >= outputRows.lowerBound else { return .skipped }
        }
        let oldLast = last
        last = frame
        previousSkipped = nil
        tentativeMotionRects = []
        if k > 0 {
            appended.append(contentsOf: frame[((cut - k) * rowBytes)..<(cut * rowBytes)])
            lastStep = k
        }
        updateMotionAndStamps(oldLast: oldLast, frame: frame, offset: k,
                              hadDisagreement: found.hadDisagreement, predetected: detectedMotion)
        return k > 0 ? .appended(k) : .redrawn
    }

    /// Updates active motion masks and captures intact single-frame video stamps when localized
    /// animation is present (0 ms on static pages where `hadDisagreement` is false and no mask exists).
    private func updateMotionAndStamps(oldLast: [UInt8], frame: [UInt8], offset k: Int,
                                       hadDisagreement: Bool, predetected: [ScrollingCaptureMotionRect]?) {
        guard hadDisagreement || !activeMotionRects.isEmpty || predetected != nil else { return }
        let detected = predetected ?? ScrollingCaptureMotionDetector.detect(
            from: oldLast, to: frame, offset: k, width: width, height: height,
            ignoredTrailingColumns: ignoredTrailingColumns)
        let appendedRows = appended.count / (width * 4)
        for rect in detected {
            // Only stamp page-attached motion rects wholly visible inside the committed output band
            // (`outputRows.lowerBound..<cut`): never clipped at frame edges, and never reaching into
            // the held-back bottom quarter where floating corner widgets or hover controls sit.
            guard rect.y.lowerBound >= outputRows.lowerBound,
                  rect.y.upperBound <= cut,
                  rect.y.lowerBound > 0, rect.y.upperBound < height else { continue }
            if k > 0 && isStaticOverlay(rect, oldLast: oldLast, new: frame) { continue }
            let pageY = (appendedRows + rect.y.lowerBound - outputRows.lowerBound)
                ..< (appendedRows + rect.y.upperBound - outputRows.lowerBound)
            let margin = min(rect.y.lowerBound - outputRows.lowerBound, cut - rect.y.upperBound)
            recordStamp(rect: rect, pageY: pageY, margin: margin, from: frame)
        }
        if !detected.isEmpty {
            activeMotionRects = detected
        } else if k > 0 {
            activeMotionRects = activeMotionRects.compactMap { $0.shifted(dy: -k).clamped(toHeight: height) }
        } else {
            activeMotionRects = []
        }
    }

    /// True if pixels inside `rect` match at offset 0 between `oldLast` and `new` (a static fixed
    /// element that stayed pinned on screen rather than scrolling with the page).
    private func isStaticOverlay(_ rect: ScrollingCaptureMotionRect, oldLast: [UInt8], new: [UInt8]) -> Bool {
        let byteCount = rect.x.count * 4
        var sameRows = 0, totalRows = 0
        oldLast.withUnsafeBytes { old in new.withUnsafeBytes { now in
            var y = rect.y.lowerBound
            while y < rect.y.upperBound {
                totalRows += 1
                let pos = (y * width + rect.x.lowerBound) * 4
                if memcmp(now.baseAddress! + pos, old.baseAddress! + pos, byteCount) == 0 { sameRows += 1 }
                y += 4
            }
        } }
        return totalRows > 0 && sameRows * 2 >= totalRows
    }

    private func recordStamp(rect: ScrollingCaptureMotionRect, pageY: Range<Int>, margin: Int, from frame: [UInt8]) {
        let overlapping = stamps.indices.filter { idx in
            let existing = stamps[idx]
            return existing.x.lowerBound < rect.x.upperBound && rect.x.lowerBound < existing.x.upperBound
                && existing.pageY.lowerBound < pageY.upperBound && pageY.lowerBound < existing.pageY.upperBound
        }
        if let bestExisting = overlapping.map({ stamps[$0] }).max(by: { $0.margin < $1.margin }),
           bestExisting.margin >= margin && bestExisting.pageY.count >= pageY.count {
            return
        }
        let stampRowBytes = rect.x.count * 4
        var pixels = [UInt8](repeating: 0, count: rect.y.count * stampRowBytes)
        frame.withUnsafeBytes { src in pixels.withUnsafeMutableBytes { dst in
            for row in 0..<rect.y.count {
                let srcPos = ((rect.y.lowerBound + row) * width + rect.x.lowerBound) * 4
                dst.baseAddress!.advanced(by: row * stampRowBytes)
                    .copyMemory(from: src.baseAddress!.advanced(by: srcPos), byteCount: stampRowBytes)
            }
        } }
        for idx in overlapping.reversed() { stamps.remove(at: idx) }
        stamps.append(VideoStamp(x: rect.x, pageY: pageY, margin: margin, pixels: pixels))
    }

    private func applyStamps(to buffer: UnsafeMutableRawPointer, totalHeight: Int) {
        let rowBytes = width * 4
        for stamp in stamps {
            let y0 = max(0, stamp.pageY.lowerBound)
            let y1 = min(totalHeight, stamp.pageY.upperBound)
            guard y0 < y1 else { continue }
            let stampRowBytes = stamp.x.count * 4
            stamp.pixels.withUnsafeBytes { src in
                for y in y0..<y1 {
                    let srcRow = y - stamp.pageY.lowerBound
                    buffer.advanced(by: (y * rowBytes) + stamp.x.lowerBound * 4)
                        .copyMemory(from: src.baseAddress!.advanced(by: srcRow * stampRowBytes), byteCount: stampRowBytes)
                }
            }
        }
    }

    /// The capture so far, shrunk for the live preview: every `step`th pixel of every `step`th
    /// row, packed like `makeImage`, with `step` the smallest that fits `maxWidth`.
    // shortcut: nearest-neighbour reads fine at thumbnail size and costs nothing per frame;
    // average the pixels if the preview ever gets large.
    func preview(maxWidth: Int) -> (pixels: [UInt8], width: Int, height: Int) {
        let step = Swift.max(1, (width + Swift.max(1, maxWidth) - 1) / Swift.max(1, maxWidth))
        let outWidth = (width + step - 1) / step, outHeight = (stitchedHeight + step - 1) / step
        let rowBytes = width * 4, appendedRows = appended.count / rowBytes
        let topRows = cut - outputRows.lowerBound
        var out = [UInt8](repeating: 0, count: outWidth * outHeight * 4)
        out.withUnsafeMutableBytes { out in
            first.withUnsafeBytes { first in
                appended.withUnsafeBytes { appended in
                    last.withUnsafeBytes { last in
                        for outY in 0..<outHeight {
                            let y = outY * step
                            // The same three pieces `makeImage` joins: the first frame down to the
                            // cut, what was appended, the last frame from the cut.
                            let (source, base) = y < topRows ? (first, (outputRows.lowerBound + y) * rowBytes)
                                : y < topRows + appendedRows ? (appended, (y - topRows) * rowBytes)
                                : (last, (cut + y - topRows - appendedRows) * rowBytes)
                            for outX in 0..<outWidth {
                                out.storeBytes(of: source.loadUnaligned(fromByteOffset: base + outX * step * 4, as: UInt32.self),
                                               toByteOffset: (outY * outWidth + outX) * 4, as: UInt32.self)
                            }
                        }
                    }
                }
            }
        }
        return (out, outWidth, outHeight)
    }

    /// Packed BGRA, `stitchedHeight` rows, then `below`: more rows, the same width, that go on under
    /// the last frame. Intact single-frame video stamps are composited over their detected rects.
    func makeImage(appending below: [UInt8] = []) -> [UInt8] {
        let rowBytes = width * 4
        let topStart = outputRows.lowerBound * rowBytes
        let split = cut * rowBytes
        let bottomEnd = outputRows.upperBound * rowBytes
        var image: [UInt8] = []
        image.reserveCapacity((split - topStart) + appended.count + (bottomEnd - split) + below.count)
        image.append(contentsOf: first[topStart..<split])
        image.append(contentsOf: appended)
        image.append(contentsOf: last[split..<bottomEnd])
        image.append(contentsOf: below)
        if !stamps.isEmpty {
            let totalHeight = image.count / rowBytes
            image.withUnsafeMutableBytes { applyStamps(to: $0.baseAddress!, totalHeight: totalHeight) }
        }
        return image
    }

    /// Same pixels as `makeImage(appending:)`, built directly into `Data` so `CGDataProvider`
    /// takes it without a second full-image copy.
    func makeImageData(appending below: [UInt8] = []) -> Data {
        let rowBytes = width * 4
        let topStart = outputRows.lowerBound * rowBytes
        let split = cut * rowBytes
        let bottomEnd = outputRows.upperBound * rowBytes
        var data = Data()
        data.reserveCapacity((split - topStart) + appended.count + (bottomEnd - split) + below.count)
        if split > topStart {
            first.withUnsafeBytes {
                data.append($0.baseAddress!.advanced(by: topStart).assumingMemoryBound(to: UInt8.self), count: split - topStart)
            }
        }
        data.append(contentsOf: appended)
        if bottomEnd > split {
            last.withUnsafeBytes {
                data.append($0.baseAddress!.advanced(by: split).assumingMemoryBound(to: UInt8.self), count: bottomEnd - split)
            }
        }
        data.append(contentsOf: below)
        if !stamps.isEmpty {
            let totalHeight = data.count / rowBytes
            data.withUnsafeMutableBytes { applyStamps(to: $0.baseAddress!, totalHeight: totalHeight) }
        }
        return data
    }
}

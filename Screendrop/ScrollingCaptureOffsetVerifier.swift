import Foundation

/// Confirms a candidate offset with exact pixels, cut down from R7 (the
/// stitcher before this one, now only the corpus baseline): rows of the
/// new frame are compared byte for byte with the last frame's rows `offset`
/// lower (`new[y] == last[y + offset]`), strip by strip. Frames are tightly
/// packed BGRA, both the same size.
nonisolated enum ScrollingCaptureOffsetVerifier {
    /// Side-by-side strips per row, so a narrow column that changes (a hover,
    /// a gutter line) costs one strip of a row rather than the whole row.
    static let strips = 8
    /// Share of compared strips that must be identical at the offset. Low, so
    /// a hover, overlay or video over part of the frame doesn't refuse it: the
    /// distinct exact rows and the refusal of ties keep it from guessing
    /// (corpus sweep 0.7 to 0.3: correct 355 to 390, wrong 0 throughout).
    // ponytail: inner scrollers, and a video or hover the bands don't agree
    // past, still refuse; step 5's "scroll back a little" hint covers them.
    // ponytail: 0.3 is the sweep's edge and wrong was 0 at every value, so the
    // corpus can't show false positives here; raise it when one appears.
    static let agreement = 0.3
    /// Fewer distinct fully matching rows than this is a coincidence.
    static let minimumMatchedRows = 8
    /// Rows enough to stand in for the share where Vision's bands agree on the offset: a video or
    /// GIF over most of the frame changes every strip it covers between any two frames, so the
    /// share stays low even where the rows around it all match (X with a playing video: 0.23 at
    /// the true offset, with 104 rows there and 1-2 at its neighbours). Over the corpus's frame
    /// pairs, 4 agreeing bands and twice the minimum rows placed 126 more X frames and no wrong one.
    static let consensusMatchedRows = 2 * minimumMatchedRows
    /// Distinct exactly matching strips of a row (any strip, any row) that place a frame no row
    /// matches whole in, where Vision's bands agree: as many as `consensusMatchedRows` whole rows
    /// have. Over the corpus's frame pairs, the true offset had a median of 942 and the wrong ones
    /// tried beside it at most 394; with the margin and peak rules of `segmentPeak`, 251 more X
    /// frames placed and no wrong one, none either with the true offset taken out of the window.
    static let consensusMatchedSegments = consensusMatchedRows * strips
    /// An offset matched repeated content only when fewer than 1 in this many of the rows it matched occur once in
    /// the new frame. Over the corpus the aliases had 0 of 14 and 1 of 173; correct offsets with another offset
    /// lining up rows a repeat away had at least 79 of 113 (0.70).
    static let repeatedFraction = 8
    /// The candidate can be this far off; every offset within it is tried.
    static let search = 2
    /// The bottom quarter of the band is held back rather than appended, so a
    /// floating button or chat bubble that sits there - covering the content
    /// scrolling under it - isn't copied into every slice. That content is
    /// taken from higher up the frame once it has scrolled clear, and the held
    /// rows are added once, from the last frame, at the end. Verifying leaves
    /// it out for the same reason.
    static let heldBackFraction = 4
    /// A pinned side column may change in up to this fraction of the band's rows (1/8).
    static let pinnedChangeFraction = 8

    struct Verified: Equatable, Sendable {
        let offset: Int
        /// Columns at the left and right edges that stayed put over the band while the rest moved
        /// by `offset`, and don't fit it: a sidebar pinned on either side. Zero at rest, and for
        /// columns that fit both (blank, or repeating at the offset, such as a list's icons).
        var pinnedLeft = 0, pinnedRight = 0
        /// Zero passed over the whole width, but not over the columns between the still sides: a
        /// sidebar pinned on each side confirmed it while the content between them moved.
        var sidesOnly = false
        /// True when any compared strip differed at the winning offset, telling the stitcher
        /// that localized animation may be present and residual detection should run.
        var hadDisagreement = false

        static func == (lhs: Verified, rhs: Verified) -> Bool {
            lhs.offset == rhs.offset && lhs.pinnedLeft == rhs.pinnedLeft
                && lhs.pinnedRight == rhs.pinnedRight && lhs.sidesOnly == rhs.sidesOnly
        }
    }

    /// The passing offset within `search` of `candidate` with the most
    /// distinct matching rows; nil when none passes, or when two tie: content
    /// that lines up equally well at two offsets doesn't say which it is.
    static func verifiedOffset(candidate: Int, from last: [UInt8], to new: [UInt8], width: Int, height: Int,
                               ignoredTrailingColumns: Int,
                               maskedRects: [ScrollingCaptureMotionRect] = [],
                               maskedNewRects: [ScrollingCaptureMotionRect] = []) -> Verified? {
        verifiedOffset(candidates: [candidate], from: last, to: new, width: width, height: height,
                       ignoredTrailingColumns: ignoredTrailingColumns,
                       maskedRects: maskedRects, maskedNewRects: maskedNewRects)
    }

    /// As above, over every offset within `search` of any of the candidates, and past them where the best lies at
    /// the edge of those; when every row the best matched repeats in the new frame and rows that occur once in
    /// each frame line up a repeat away (over the columns that moved, pinned sides left out), over that offset instead.
    /// When none passes over the whole width, a non-zero one may pass with pinned side columns left out: with a sidebar
    /// pinned on each side, few rows match whole at the offset the content between them moved.
    /// `votes` are Vision's band shifts: when two shifts far apart both pass (a footer pushing a dense
    /// sidebar up at another rate than the article beside it), the one most of the bands saw wins over
    /// the one with the most matching rows; and at an offset `consensusBands` of them saw,
    /// `consensusMatchedRows` rows pass without the share.
    static func verifiedOffset(candidates: [Int], votes: [Int] = [], from last: [UInt8], to new: [UInt8], width: Int,
                               height: Int, ignoredTrailingColumns: Int,
                               maskedRects: [ScrollingCaptureMotionRect] = [],
                               maskedNewRects: [ScrollingCaptureMotionRect] = []) -> Verified? {
        guard !candidates.isEmpty, last.count == width * height * 4, new.count == last.count else { return nil }
        let usable = hashedWidth(width: width, ignoredTrailingColumns: ignoredTrailingColumns)
        let hasMask = !maskedRects.isEmpty || !maskedNewRects.isEmpty
        return last.withUnsafeBytes { old in new.withUnsafeBytes { now in
            func same(_ y: Int, _ oldY: Int, _ x: Range<Int>) -> Bool {
                memcmp(now.baseAddress! + (y * width + x.lowerBound) * 4,
                       old.baseAddress! + (oldY * width + x.lowerBound) * 4, x.count * 4) == 0
            }
            func blank(_ y: Int, _ x: Range<Int>) -> Bool {
                let start = now.baseAddress! + (y * width + x.lowerBound) * 4
                return memcmp(start, start + 4, (x.count - 1) * 4) == 0
            }
            func isMasked(_ x: Range<Int>, y: Int, oldY: Int) -> Bool {
                guard hasMask else { return false }
                return maskedRects.contains { $0.intersects(x: x, y: oldY) }
                    || maskedNewRects.contains { $0.intersects(x: x, y: y) }
            }
            let edges = unmovedEdges(height: height) { same($0, $0, 0..<usable) }
            let band = edges.top..<(height - edges.bottom)
            let committed = band.lowerBound..<cut(in: band)
            /// How many of Vision's bands saw `k`.
            func saw(_ k: Int) -> Int {
                votes.filter { Double(abs($0 - k)) <= ScrollingCaptureOffsetEstimator.consensusSpread }.count
            }
            // Scoring, the repeat check and the unique-row census hash many of the very same rows.
            // Keep only the new frame's current strip; a narrower check starts its own hashes.
            var hashRange = 0..<usable
            var newRowHashes = [Int?](repeating: nil, count: height)
            func rowHash(_ bytes: UnsafeRawBufferPointer, _ y: Int, over range: Range<Int>) -> Int {
                let isNew = bytes.baseAddress == now.baseAddress
                if isNew {
                    if hashRange != range {
                        hashRange = range
                        newRowHashes = [Int?](repeating: nil, count: height)
                    }
                    if let hash = newRowHashes[y] { return hash }
                }
                var hasher = Hasher()
                hasher.combine(bytes: UnsafeRawBufferPointer(start: bytes.baseAddress! + (y * width + range.lowerBound) * 4,
                                                             count: range.count * 4))
                let hash = hasher.finalize()
                if isNew { newRowHashes[y] = hash }
                return hash
            }
            /// The rows of the new frame each offset that passed matched whole, one per distinct row over the columns it
            /// passed over.
            var matchedRows: [Int: [Int]] = [:]
            var offsetDisagreed: [Int: Bool] = [:]
            /// Offsets that pass over `range`'s columns, the most distinct matching rows first.
            func passing(_ offsets: Set<Int>, over range: Range<Int>) -> [(offset: Int, rows: Int)] {
                let columns: [Range<Int>]
                if hasMask {
                    var cuts: Set<Int> = [range.lowerBound, range.upperBound]
                    for i in 1..<strips { cuts.insert(range.lowerBound + i * range.count / strips) }
                    for mask in maskedRects + maskedNewRects {
                        if range.contains(mask.x.lowerBound) { cuts.insert(mask.x.lowerBound) }
                        if range.contains(mask.x.upperBound) { cuts.insert(mask.x.upperBound) }
                    }
                    let sorted = cuts.sorted()
                    columns = zip(sorted, sorted.dropFirst()).map { $0..<$1 }.filter { $0.count >= 4 }
                } else {
                    columns = (0..<strips).map {
                        (range.lowerBound + $0 * range.count / strips)..<(range.lowerBound + ($0 + 1) * range.count / strips)
                    }.filter { !$0.isEmpty }
                }
                func score(_ k: Int) -> Int? {
                    var compared = 0, agreed = 0
                    var matched: [Int: Int] = [:]
                    let rowRange = (k == 0 && hasMask) ? band : committed
                    for y in rowRange where rowRange.contains(y + k) {
                        var whole = true, isBlank = true, maskedAny = false
                        var rowHasher = Hasher()
                        for x in columns {
                            if isMasked(x, y: y, oldY: y + k) {
                                maskedAny = true
                                continue
                            }
                            guard !blank(y, x) else { continue }
                            isBlank = false
                            compared += 1
                            if same(y, y + k, x) {
                                agreed += 1
                                if hasMask {
                                    rowHasher.combine(x.lowerBound)
                                    rowHasher.combine(bytes: UnsafeRawBufferPointer(
                                        start: now.baseAddress! + (y * width + x.lowerBound) * 4,
                                        count: x.count * 4))
                                }
                            } else {
                                whole = false
                            }
                        }
                        if whole && !isBlank {
                            let hash = maskedAny ? rowHasher.finalize() : rowHash(now, y, over: range)
                            matched[hash] = y
                        }
                    }
                    guard compared > 0, matched.count >= minimumMatchedRows else { return nil }
                    // Both neighbours tried too, so `k` is a peak rather than the edge of a window that
                    // missed the true offset (27 rows matched 2 px off it on X).
                    let agrees = Double(agreed) / Double(compared) >= agreement
                        || matched.count >= consensusMatchedRows && saw(k) >= ScrollingCaptureOffsetEstimator.consensusBands
                            && offsets.contains(k - 1) && offsets.contains(k + 1)
                    guard agrees else { return nil }
                    matchedRows[k] = Array(matched.values)
                    offsetDisagreed[k] = agreed < compared
                    return matched.count
                }
                return offsets.compactMap { k in score(k).map { (k, $0) } }.sorted { $0.1 > $1.1 }
            }
            /// The offset, not upward, `consensusBands` of Vision's bands saw, when the most distinct strips of a
            /// row match there exactly: at least `consensusMatchedSegments`, twice as many as at any other offset
            /// tried, with both neighbours tried. For a hover that recolours most of the frame (X greys the
            /// post under the pointer, and moves the grey when the scrolling pauses): no row matches whole
            /// across a grey post's edges, but the strips inside it, its picture or video, do. Zero too, or a
            /// frame placed mid-hover would refuse every frame at rest after it; upward stays out, as it trims.
            func segmentPeak(_ offsets: Set<Int>) -> Int? {
                guard offsets.contains(where: { $0 >= 0 && saw($0) >= ScrollingCaptureOffsetEstimator.consensusBands })
                else { return nil }
                let columns = (0..<strips).map { ($0 * usable / strips)..<(($0 + 1) * usable / strips) }.filter { !$0.isEmpty }
                let counts = offsets.map { k -> (offset: Int, segments: Int) in
                    var matched = Set<Int>()
                    for y in committed where committed.contains(y + k) {
                        for x in columns where !blank(y, x) && same(y, y + k, x) {
                            var hasher = Hasher()
                            hasher.combine(x.lowerBound)
                            hasher.combine(bytes: UnsafeRawBufferPointer(start: now.baseAddress! + (y * width + x.lowerBound) * 4,
                                                                         count: x.count * 4))
                            matched.insert(hasher.finalize())
                        }
                    }
                    return (k, matched.count)
                }
                guard let best = counts.max(by: { $0.segments < $1.segments }), best.offset >= 0,
                      best.segments >= consensusMatchedSegments, offsets.contains(best.offset - 1),
                      offsets.contains(best.offset + 1), saw(best.offset) >= ScrollingCaptureOffsetEstimator.consensusBands,
                      counts.allSatisfy({ $0.offset == best.offset || 2 * $0.segments <= best.segments }) else { return nil }
                return best.offset
            }
            /// Columns from each edge inward that stayed put at offset zero over the band, up to the last
            /// one that didn't change at all. A sidebar may change in a few rows (a highlight that follows
            /// the content, as MDN's table of contents does: 64-128 of 1,542 rows); content beside it that
            /// moved changes in many.
            func stillSides() -> (left: Int, right: Int) {
                let left = stillRun(old, now, width: width, usable: usable, band: band, fromRight: false)
                let right = stillRun(old, now, width: width, usable: usable, band: band, fromRight: true)
                return left + right < usable ? (left, right) : (0, 0)
            }
            /// The rows of a frame that occur once in it, over `range`'s columns and not blank there: hash to row.
            func rowsOnce(_ bytes: UnsafeRawBufferPointer, over range: Range<Int>) -> [Int: Int] {
                var row: [Int: Int] = [:], repeated = Set<Int>()
                for y in 0..<height {
                    let start = bytes.baseAddress! + (y * width + range.lowerBound) * 4
                    guard memcmp(start, start + 4, (range.count - 1) * 4) != 0 else { continue }
                    let hash = rowHash(bytes, y, over: range)
                    if repeated.contains(hash) { continue }
                    if row.removeValue(forKey: hash) != nil { repeated.insert(hash) } else { row[hash] = y }
                }
                return row
            }
            var offsets = Set(candidates.flatMap { ($0 - search)...($0 + search) })
            var passed = passing(offsets, over: 0..<usable)
            var sides: (left: Int, right: Int)?
            var range = 0..<usable
            if passed.isEmpty {
                // Only while the stitcher's cut lies in the band: an inner scroller that moves above it
                // while the page stands still would have rows that didn't move appended as if they had.
                guard height - edges.bottom >= cut(in: 0..<height) else { return nil }
                let still = stillSides()
                if still.left + still.right > 0 {
                    sides = still
                    range = still.left..<(usable - still.right)
                    passed = passing(offsets.filter { $0 != 0 }, over: range)
                }
                if passed.isEmpty, let k = segmentPeak(offsets) { passed = [(offset: k, rows: 0)] }
            }
            // The best at the window's edge isn't shown to be a peak: the window may stop short of the offset the view
            // moved (log lines on the Air: 68 matched 2 px off the true 66, at the edge of the last step's window, and
            // a 32 px line came out 34). It grows past the edge by `search` at a time, at most 4 times, until the best
            // has both neighbours.
            for _ in 0..<4 {
                guard let best = passed.first, best.rows > 0,
                      !offsets.contains(best.offset - 1) || !offsets.contains(best.offset + 1) else { break }
                offsets.formUnion((best.offset - search)...(best.offset + search))
                passed = passing(sides == nil ? offsets : offsets.filter { $0 != 0 }, over: range)
            }
            guard !passed.isEmpty else { return nil }
            let still = sides ?? stillSides()
            /// A still side counts as pinned at `k` when it doesn't fit `k` too.
            func pinned(_ x: Range<Int>, at k: Int) -> Bool {
                !x.isEmpty && committed.contains { committed.contains($0 + k) && !same($0, $0 + k, x) }
            }
            // Repeating content lines up a whole repeat off too, on rows the frame shows more than once (MDN's code
            // examples: -138 or 1,059 passed where the view moved 366, and Vision proposed them). When nearly every row
            // the best matched occurs more than once in the new frame, rows that occur once in each frame say where the
            // view moved: if at least `minimumMatchedRows` of them line up a repeat away, the frame is placed there,
            // or refused if that doesn't pass. Not at 0: a still part (a sidebar beside blank lines) makes rows that
            // occur once and line up there whatever the page did. Over the columns that moved: a sidebar pinned beside
            // them makes nearly every row occur once (MDN's examples between both sidebars: 43 of the 54 rows -1,042
            // matched where the view moved 470; none of 86 between them).
            if let best = passed.first, best.rows > 0, let rows = matchedRows[best.offset] {
                let moved = (pinned(0..<still.left, at: best.offset) ? still.left : 0)
                    ..< (usable - (pinned((usable - still.right)..<usable, at: best.offset) ? still.right : 0))
                let onceNow = rowsOnce(now, over: moved)
                let matched = Set(rows.map { rowHash(now, $0, over: moved) })
                if matched.filter({ onceNow[$0] != nil }).count * repeatedFraction < matched.count {
                    let onceOld = rowsOnce(old, over: moved)
                    var lineUp: [Int: Int] = [:]
                    for (hash, y) in onceNow where committed.contains(y) {
                        if let oldY = onceOld[hash], committed.contains(oldY), oldY != y { lineUp[oldY - y, default: 0] += 1 }
                    }
                    if let (k, n) = lineUp.max(by: { $0.value < $1.value }), n >= minimumMatchedRows,
                       abs(k - best.offset) > 2 * search {
                        offsets = Set((k - search)...(k + search))
                        passed = passing(sides == nil ? offsets : offsets.filter { $0 != 0 }, over: range)
                        guard let there = passed.first, lineUp[there.offset, default: 0] > 0 else { return nil }
                    }
                }
            }
            if let best = passed.first, let rival = passed.first(where: { abs($0.offset - best.offset) > 2 * search }) {
                if saw(rival.offset) * 2 > votes.count, saw(rival.offset) > saw(best.offset) {
                    passed = passed.filter { abs($0.offset - rival.offset) < abs($0.offset - best.offset) }
                }
            }
            guard let best = passed.first, passed.dropFirst().first?.rows != best.rows else { return nil }
            let k = best.offset
            let disagreed = offsetDisagreed[k] ?? true
            guard k != 0 else {
                // Did only the still sides say so? Then the content between them moved.
                return Verified(offset: 0, sidesOnly: still.left + still.right > 0
                    && passing([0], over: still.left..<(usable - still.right)).isEmpty,
                    hadDisagreement: disagreed)
            }
            return Verified(offset: k, pinnedLeft: pinned(0..<still.left, at: k) ? still.left : 0,
                            pinnedRight: pinned((usable - still.right)..<usable, at: k) ? still.right : 0,
                            hadDisagreement: disagreed)
        } }
    }

    /// Exact unique-row line-up shift when Vision fails (e.g. regular line-height rhythm,
    /// sticky chrome, or large flicks still within `cut`): requires at least `2 * minimumMatchedRows`
    /// unique non-blank rows lining up at one shift, at least 3x any rival shift. Still verified
    /// byte-for-byte by `verifiedOffset` before placement.
    static func uniqueLineUpCandidate(from last: [UInt8], to new: [UInt8], width: Int, height: Int,
                                      ignoredTrailingColumns: Int,
                                      maskedRects: [ScrollingCaptureMotionRect] = [],
                                      maskedNewRects: [ScrollingCaptureMotionRect] = []) -> Int? {
        guard width > 0, height > 0, last.count == width * height * 4, new.count == last.count else { return nil }
        let usable = hashedWidth(width: width, ignoredTrailingColumns: ignoredTrailingColumns)
        return last.withUnsafeBytes { old in new.withUnsafeBytes { now in
            func same(_ y: Int, _ oldY: Int, _ x: Range<Int>) -> Bool {
                memcmp(now.baseAddress! + (y * width + x.lowerBound) * 4,
                       old.baseAddress! + (oldY * width + x.lowerBound) * 4, x.count * 4) == 0
            }
            let edges = unmovedEdges(height: height) { same($0, $0, 0..<usable) }
            let band = edges.top..<(height - edges.bottom)
            let committed = band.lowerBound..<cut(in: band)
            func rowHash(_ bytes: UnsafeRawBufferPointer, _ y: Int, over range: Range<Int>) -> Int {
                var hasher = Hasher()
                hasher.combine(bytes: UnsafeRawBufferPointer(start: bytes.baseAddress! + (y * width + range.lowerBound) * 4,
                                                             count: range.count * 4))
                return hasher.finalize()
            }
            func rowsOnce(_ bytes: UnsafeRawBufferPointer, over range: Range<Int>,
                          skipping masks: [ScrollingCaptureMotionRect]) -> [Int: Int] {
                var row: [Int: Int] = [:], repeated = Set<Int>()
                for y in 0..<height {
                    if masks.contains(where: { $0.intersects(x: range, y: y) }) { continue }
                    let start = bytes.baseAddress! + (y * width + range.lowerBound) * 4
                    guard memcmp(start, start + 4, (range.count - 1) * 4) != 0 else { continue }
                    let hash = rowHash(bytes, y, over: range)
                    if repeated.contains(hash) { continue }
                    if row.removeValue(forKey: hash) != nil { repeated.insert(hash) } else { row[hash] = y }
                }
                return row
            }
            func peak(over range: Range<Int>) -> Int? {
                guard range.count > 1 else { return nil }
                let onceNow = rowsOnce(now, over: range, skipping: maskedNewRects)
                let onceOld = rowsOnce(old, over: range, skipping: maskedRects)
                var lineUp: [Int: Int] = [:]
                for (hash, y) in onceNow where committed.contains(y) {
                    if let oldY = onceOld[hash], committed.contains(oldY), oldY != y { lineUp[oldY - y, default: 0] += 1 }
                }
                let sorted = lineUp.sorted { $0.value > $1.value }
                guard let best = sorted.first, best.value >= 2 * minimumMatchedRows else { return nil }
                let second = sorted.dropFirst().first?.value ?? 0
                guard best.value >= second * 3 else { return nil }
                return best.key
            }
            if let k = peak(over: 0..<usable) { return k }
            let left = stillRun(old, now, width: width, usable: usable, band: band, fromRight: false)
            let right = stillRun(old, now, width: width, usable: usable, band: band, fromRight: true)
            guard left + right > 0, left + right < usable else { return nil }
            return peak(over: left..<(usable - right))
        } }
    }

    /// Cross a strip of unchanged columns with contiguous row reads. A single different byte
    /// takes the original column-by-column path, including its tolerance for a sidebar redraw.
    private static func stillRun(_ old: UnsafeRawBufferPointer, _ now: UnsafeRawBufferPointer,
                                 width: Int, usable: Int, band: Range<Int>, fromRight: Bool) -> Int {
        var clean = 0
        for start in stride(from: 0, to: usable, by: 64) {
            let end = min(start + 64, usable), left = fromRight ? usable - end : start
            if band.allSatisfy({ y in
                let pos = (y * width + left) * 4
                return memcmp(now.baseAddress! + pos, old.baseAddress! + pos, (end - start) * 4) == 0
            }) {
                clean = end
                continue
            }
            for i in start..<end {
                let x = fromRight ? usable - 1 - i : i
                var changed = 0
                for y in band {
                    let pos = (y * width + x) * 4
                    if now.loadUnaligned(fromByteOffset: pos, as: UInt32.self) != old.loadUnaligned(fromByteOffset: pos, as: UInt32.self) {
                        changed += 1
                        if changed > band.count / pinnedChangeFraction { return clean }
                    }
                }
                if changed == 0 { clean = i + 1 }
            }
        }
        return clean
    }

    /// Whether `offset` leaves at least `minimumMatchedRows` rows of overlap
    /// above the cut, the most any frame of this height can: further, the
    /// view has scrolled past what can be confirmed. A sticky header or
    /// footer only shrinks the band.
    static func canConfirm(_ offset: Int, height: Int) -> Bool {
        abs(offset) + minimumMatchedRows <= cut(in: 0..<height)
    }

    /// Whether two frames are byte for byte the same over the compared columns (optionally restricted
    /// to `rows`). SCK sends a frame whenever anything on the display changes, so most frames at rest
    /// repeat the one before.
    static func sameView(_ a: [UInt8], _ b: [UInt8], width: Int, height: Int, ignoredTrailingColumns: Int,
                         rows: Range<Int>? = nil) -> Bool {
        guard a.count == width * height * 4, b.count == a.count else { return false }
        let range = rows ?? 0..<height
        guard range.lowerBound >= 0, range.upperBound <= height else { return false }
        let rowBytes = width * 4, compared = hashedWidth(width: width, ignoredTrailingColumns: ignoredTrailingColumns) * 4
        return a.withUnsafeBytes { a in b.withUnsafeBytes { b in
            range.allSatisfy { memcmp(a.baseAddress! + $0 * rowBytes, b.baseAddress! + $0 * rowBytes, compared) == 0 }
        } }
    }

    // MARK: - From R7

    /// Leading columns that are compared. The trailing ones are left out so
    /// the overlay scroll bar that appears while scrolling doesn't break
    /// otherwise identical rows.
    static func hashedWidth(width: Int, ignoredTrailingColumns: Int) -> Int {
        max(1, width - min(max(ignoredTrailingColumns, 0), width / 4))
    }

    /// Runs of rows at the top and bottom that are identical in both frames: a
    /// sticky header and footer. Capped at a third of the frame each, so a
    /// mostly blank page can't shrink the band that scrolling is matched in.
    /// Overcounting is harmless: the content passing through those rows is
    /// still kept, just later.
    static func unmovedEdges(height: Int, isUnmoved: (Int) -> Bool) -> (top: Int, bottom: Int) {
        let limit = height / 3
        var top = 0
        while top < limit, isUnmoved(top) { top += 1 }
        var bottom = 0
        while bottom < limit, isUnmoved(height - 1 - bottom) { bottom += 1 }
        return (top, bottom)
    }

    /// The row the band is appended up to; the rows below it are held back.
    static func cut(in band: Range<Int>) -> Int {
        band.upperBound - band.count / heldBackFraction
    }
}

/// An axis-aligned rectangle of live-changing pixels (video, GIF, animation) in frame pixel coordinates.
nonisolated struct ScrollingCaptureMotionRect: Equatable, Sendable {
    let x: Range<Int>
    let y: Range<Int>

    var area: Int { x.count * y.count }

    func shifted(dy: Int) -> ScrollingCaptureMotionRect {
        ScrollingCaptureMotionRect(x: x, y: (y.lowerBound + dy)..<(y.upperBound + dy))
    }

    func clamped(toHeight height: Int) -> ScrollingCaptureMotionRect? {
        let lower = max(0, y.lowerBound), upper = min(height, y.upperBound)
        guard lower < upper else { return nil }
        return ScrollingCaptureMotionRect(x: x, y: lower..<upper)
    }

    func intersects(x rangeX: Range<Int>, y row: Int) -> Bool {
        y.contains(row) && x.lowerBound < rangeX.upperBound && rangeX.lowerBound < x.upperBound
    }

    func overlaps(_ other: ScrollingCaptureMotionRect) -> Bool {
        x.lowerBound < other.x.upperBound && other.x.lowerBound < x.upperBound
            && y.lowerBound < other.y.upperBound && other.y.lowerBound < y.upperBound
    }

    func union(_ other: ScrollingCaptureMotionRect) -> ScrollingCaptureMotionRect {
        ScrollingCaptureMotionRect(
            x: min(x.lowerBound, other.x.lowerBound)..<max(x.upperBound, other.x.upperBound),
            y: min(y.lowerBound, other.y.lowerBound)..<max(y.upperBound, other.y.upperBound)
        )
    }
}

/// Locates localized live-changing rectangles (playing video, GIF, animation) between two frames
/// aligned at `offset` (`new[y]` vs `last[y + offset]`), returned in `new`'s pixel coordinates.
/// At `offset == 0`, requires at least `minimumMatchedRows` distinct non-blank static rows outside
/// the detected rectangles so a real scroll is never misclassified as stationary animation.
nonisolated enum ScrollingCaptureMotionDetector {
    static let cellSize = 16
    static let minimumRectSize = 32
    static let maximumMaskedFraction = 0.72

    static func detect(from last: [UInt8], to new: [UInt8], offset: Int, width: Int, height: Int,
                       ignoredTrailingColumns: Int) -> [ScrollingCaptureMotionRect] {
        guard width > 0, height > 0, last.count == width * height * 4, new.count == last.count else { return [] }
        let usable = ScrollingCaptureOffsetVerifier.hashedWidth(width: width, ignoredTrailingColumns: ignoredTrailingColumns)
        let validLower = max(0, -offset), validUpper = min(height, height - offset)
        guard validUpper - validLower >= minimumRectSize, usable >= minimumRectSize else { return [] }

        let cols = (usable + cellSize - 1) / cellSize
        let rows = (height + cellSize - 1) / cellSize
        var changed = [Bool](repeating: false, count: cols * rows)
        var anyChanged = false

        last.withUnsafeBytes { old in new.withUnsafeBytes { now in
            for cy in (validLower / cellSize)..<((validUpper + cellSize - 1) / cellSize) {
                let y0 = max(validLower, cy * cellSize)
                let y1 = min(validUpper, (cy + 1) * cellSize)
                for cx in 0..<cols {
                    let x0 = cx * cellSize
                    let x1 = min(usable, x0 + cellSize)
                    let byteCount = (x1 - x0) * 4
                    var differs = false
                    // Sample every 2nd row inside the 16x16 cell for speed while catching any real motion block.
                    var y = y0
                    while y < y1 {
                        let newPos = (y * width + x0) * 4
                        let oldPos = ((y + offset) * width + x0) * 4
                        if memcmp(now.baseAddress! + newPos, old.baseAddress! + oldPos, byteCount) != 0 {
                            differs = true
                            break
                        }
                        y += 2
                    }
                    if differs {
                        changed[cy * cols + cx] = true
                        anyChanged = true
                    }
                }
            }
        } }
        guard anyChanged else { return [] }

        // Group 8-connected changed cells into bounding boxes.
        var visited = [Bool](repeating: false, count: cols * rows)
        var rects: [ScrollingCaptureMotionRect] = []
        var stack: [(Int, Int)] = []
        for startY in 0..<rows {
            for startX in 0..<cols {
                let idx = startY * cols + startX
                guard changed[idx], !visited[idx] else { continue }
                visited[idx] = true
                stack.append((startX, startY))
                var minX = startX, maxX = startX, minY = startY, maxY = startY
                while let (cx, cy) = stack.popLast() {
                    if cx < minX { minX = cx }
                    if cx > maxX { maxX = cx }
                    if cy < minY { minY = cy }
                    if cy > maxY { maxY = cy }
                    for dy in -1...1 {
                        let ny = cy + dy
                        guard ny >= 0, ny < rows else { continue }
                        for dx in -1...1 where dx != 0 || dy != 0 {
                            let nx = cx + dx
                            guard nx >= 0, nx < cols else { continue }
                            let nIdx = ny * cols + nx
                            if changed[nIdx] && !visited[nIdx] {
                                visited[nIdx] = true
                                stack.append((nx, ny))
                            }
                        }
                    }
                }
                let rx = (minX * cellSize)..<min(usable, (maxX + 1) * cellSize)
                let ry = max(validLower, minY * cellSize)..<min(validUpper, (maxY + 1) * cellSize)
                if rx.count >= minimumRectSize && ry.count >= minimumRectSize {
                    rects.append(ScrollingCaptureMotionRect(x: rx, y: ry))
                }
            }
        }
        guard !rects.isEmpty else { return [] }

        // Merge any overlapping bounding boxes into clean disjoint rectangles.
        var merged: [ScrollingCaptureMotionRect] = []
        for var rect in rects {
            var didMerge = true
            while didMerge {
                didMerge = false
                for i in merged.indices.reversed() where rect.overlaps(merged[i]) {
                    rect = rect.union(merged.remove(at: i))
                    didMerge = true
                }
            }
            merged.append(rect)
        }

        // Tighten each cell-aligned box to exact changed pixel edges so static pixels
        // bordering a non-16-aligned video are neither masked nor over-stamped, and
        // thin lines (cursors, borders) that straddled two cells are dropped.
        var tightened: [ScrollingCaptureMotionRect] = []
        last.withUnsafeBytes { old in new.withUnsafeBytes { now in
            for rect in merged {
                var x0 = rect.x.lowerBound, x1 = rect.x.upperBound
                var y0 = rect.y.lowerBound, y1 = rect.y.upperBound
                func rowMatches(_ y: Int) -> Bool {
                    memcmp(now.baseAddress! + (y * width + x0) * 4,
                           old.baseAddress! + ((y + offset) * width + x0) * 4, (x1 - x0) * 4) == 0
                }
                while y0 < y1 && rowMatches(y0) { y0 += 1 }
                while y1 > y0 && rowMatches(y1 - 1) { y1 -= 1 }
                guard y1 - y0 >= minimumRectSize else { continue }
                func colMatches(_ x: Int) -> Bool {
                    for y in y0..<y1 {
                        let newPos = (y * width + x) * 4
                        let oldPos = ((y + offset) * width + x) * 4
                        if now.loadUnaligned(fromByteOffset: newPos, as: UInt32.self)
                            != old.loadUnaligned(fromByteOffset: oldPos, as: UInt32.self) {
                            return false
                        }
                    }
                    return true
                }
                while x0 < x1 && colMatches(x0) { x0 += 1 }
                while x1 > x0 && colMatches(x1 - 1) { x1 -= 1 }
                if x1 - x0 >= minimumRectSize {
                    tightened.append(ScrollingCaptureMotionRect(x: x0..<x1, y: y0..<y1))
                }
            }
        } }
        guard !tightened.isEmpty else { return [] }

        // At offset 0, a rect narrower than the usable width that spans the entire scrolling band
        // vertically (`edges.top..<(height - edges.bottom)`) is a moved content column beside a
        // pinned sidebar or static rail, never a localized playing video at rest.
        if offset == 0 {
            let edges = last.withUnsafeBytes { old in new.withUnsafeBytes { now in
                ScrollingCaptureOffsetVerifier.unmovedEdges(height: height) { y in
                    memcmp(now.baseAddress! + y * width * 4, old.baseAddress! + y * width * 4, usable * 4) == 0
                }
            } }
            let bandLower = edges.top, bandUpper = height - edges.bottom
            tightened.removeAll { rect in
                let touchesFrameEdge = rect.x.lowerBound == 0 || rect.x.upperBound == usable
                    || rect.y.lowerBound == 0 || rect.y.upperBound == height
                return touchesFrameEdge && rect.x.count < usable
                    && rect.y.lowerBound <= bandLower && rect.y.upperBound >= bandUpper
            }
            guard !tightened.isEmpty else { return [] }
        }

        let totalArea = tightened.reduce(0) { $0 + $1.area }
        let overlapArea = usable * (validUpper - validLower)
        guard totalArea > 0, Double(totalArea) / Double(overlapArea) < maximumMaskedFraction else { return [] }

        // At offset 0, verify the unmasked static region still contains at least `minimumMatchedRows`
        // distinct non-blank rows matching byte-for-byte, proving the page itself did not scroll.
        if offset == 0 {
            let staticRows = last.withUnsafeBytes { old in new.withUnsafeBytes { now -> Int in
                var distinct = Set<Int>()
                var cuts: Set<Int> = [0, usable]
                let strips = ScrollingCaptureOffsetVerifier.strips
                for i in 1..<strips { cuts.insert(i * usable / strips) }
                for rect in tightened {
                    if rect.x.lowerBound > 0 && rect.x.lowerBound < usable { cuts.insert(rect.x.lowerBound) }
                    if rect.x.upperBound > 0 && rect.x.upperBound < usable { cuts.insert(rect.x.upperBound) }
                }
                let sortedCuts = cuts.sorted()
                let columns = zip(sortedCuts, sortedCuts.dropFirst()).map { $0..<$1 }.filter { $0.count >= 4 }
                for y in validLower..<validUpper {
                    var whole = true, isBlank = true
                    var hasher = Hasher()
                    for x in columns {
                        if tightened.contains(where: { $0.intersects(x: x, y: y) }) { continue }
                        let start = now.baseAddress! + (y * width + x.lowerBound) * 4
                        if memcmp(start, start + 4, (x.count - 1) * 4) == 0 { continue }
                        isBlank = false
                        if memcmp(start, old.baseAddress! + (y * width + x.lowerBound) * 4, x.count * 4) == 0 {
                            hasher.combine(x.lowerBound)
                            hasher.combine(bytes: UnsafeRawBufferPointer(start: start, count: x.count * 4))
                        } else {
                            whole = false
                            break
                        }
                    }
                    if whole && !isBlank {
                        distinct.insert(hasher.finalize())
                        if distinct.count >= ScrollingCaptureOffsetVerifier.minimumMatchedRows { return distinct.count }
                    }
                }
                return distinct.count
            } }
            guard staticRows >= ScrollingCaptureOffsetVerifier.minimumMatchedRows else { return [] }
        }

        return tightened
    }
}

import CoreGraphics
import Foundation
import Vision
/// Proposes how far the content moved up between two frames, in device pixels
/// (`new[y] == last[y + offset]`), with Vision's translational registration.
/// Only a candidate: it can be a few pixels off, so OffsetVerifier confirms it
/// exactly. Frames are `ScrollingCapturePixels`.
nonisolated enum ScrollingCaptureOffsetEstimator {
    /// Side-by-side bands, each the full height: a pinned sidebar or a playing
    /// video spoils one or two of them, not the page's motion in the rest.
    static let bands = 5
    /// Bands that must agree, so one or two spoiled bands can't decide.
    static let consensusBands = 4
    /// How far apart agreeing bands may be: Vision's registration is subpixel
    /// but drifts a few pixels on text.
    static let consensusSpread = 3.0

    struct Candidate: Equatable, Sendable {
        let offset: Int
        /// The bands' consensus, not the whole frame's shift: the fallback
        /// proposes an offset for unrelated frames too, so only agreeing
        /// bands say the two frames still overlap.
        let bandsAgree: Bool
        /// Other shifts at least two bands agree on: with a sidebar pinned on
        /// each side, the content between can be what moved.
        var alternatives: [Int] = []
        /// Each band's own shift, rounded: what the content between pinned sidebars may have moved
        /// by when they alone confirm zero.
        var bands: [Int] = []
    }

    /// The candidate offset: the bands' consensus, else the whole frame's
    /// shift. Vision's confidence is no gate (1.0 for all 63 whole-frame
    /// results on the corpus, unrelated frames included); the verifier is.
    static func candidate(from last: [UInt8], to new: [UInt8], width: Int, height: Int,
                          ignoredTrailingColumns: Int,
                          maskedRects: [ScrollingCaptureMotionRect] = [],
                          maskedNewRects: [ScrollingCaptureMotionRect] = []) -> Candidate? {
        guard let images = images(last, new, width: width, height: height) else { return nil }
        let usable = ScrollingCaptureOffsetVerifier.hashedWidth(width: width, ignoredTrailingColumns: ignoredTrailingColumns)
        let bandRect = activeBand(from: last, to: new, width: width, height: height, usable: usable,
                                  maskedRects: maskedRects, maskedNewRects: maskedNewRects)
        let shifts = bandShifts(images, band: bandRect)
        let bands = shifts.map { Int($0.rounded()) }
        if let agreed = consensus(shifts) { return Candidate(offset: agreed, bandsAgree: true, bands: bands) }
        return translation(images, in: bandRect).map {
            let offset = Int($0.rounded())
            return Candidate(offset: offset, bandsAgree: false, alternatives: pairs(shifts).filter { $0 != offset }, bands: bands)
        }
    }

    /// The rounded mean of each run of two or more shifts within `consensusSpread` of each other.
    static func pairs(_ shifts: [Double]) -> [Int] {
        var runs: [[Double]] = []
        for shift in shifts.sorted() {
            if let first = runs.last?.first, shift - first <= consensusSpread { runs[runs.count - 1].append(shift) } else { runs.append([shift]) }
        }
        return runs.filter { $0.count >= 2 }.map { Int(($0.reduce(0, +) / Double($0.count)).rounded()) }
    }

    /// Each band's shift, nil-free, for the consensus.
    static func bandShifts(from last: [UInt8], to new: [UInt8], width: Int, height: Int,
                           ignoredTrailingColumns: Int) -> [Double] {
        guard let images = images(last, new, width: width, height: height) else { return [] }
        let usable = ScrollingCaptureOffsetVerifier.hashedWidth(width: width, ignoredTrailingColumns: ignoredTrailingColumns)
        return bandShifts(images, band: activeBand(from: last, to: new, width: width, height: height, usable: usable))
    }
    /// The mean of the tightest `consensusBands` shifts, rounded, when they lie
    /// within `consensusSpread` of each other.
    static func consensus(_ shifts: [Double]) -> Int? {
        let sorted = shifts.sorted()
        guard sorted.count >= consensusBands else { return nil }
        let run = (0...(sorted.count - consensusBands)).map { sorted[$0..<($0 + consensusBands)] }
            .min { $0.last! - $0.first! < $1.last! - $1.first! }!
        guard run.last! - run.first! <= consensusSpread else { return nil }
        return Int((run.reduce(0, +) / Double(run.count)).rounded())
    }

    private static func activeBand(from last: [UInt8], to new: [UInt8], width: Int, height: Int, usable: Int,
                                   maskedRects: [ScrollingCaptureMotionRect] = [],
                                   maskedNewRects: [ScrollingCaptureMotionRect] = []) -> CGRect {
        guard last.count == width * height * 4, new.count == last.count else {
            return CGRect(x: 0, y: 0, width: usable, height: height)
        }
        let edges = last.withUnsafeBytes { old in new.withUnsafeBytes { now in
            ScrollingCaptureOffsetVerifier.unmovedEdges(height: height) { y in
                memcmp(now.baseAddress! + y * width * 4, old.baseAddress! + y * width * 4, usable * 4) == 0
            }
        }}
        let top = edges.top, bottom = height - edges.bottom
        let baseBand = bottom - top >= 64
            ? CGRect(x: 0, y: top, width: usable, height: bottom - top)
            : CGRect(x: 0, y: 0, width: usable, height: height)
        let allMasks = maskedRects + maskedNewRects
        guard !allMasks.isEmpty else { return baseBand }
        // If a wide motion rect covers most of the active band horizontally, focus Vision on
        // the largest unmasked vertical strip above or below it (when at least 64 px tall).
        let wide = allMasks.filter { $0.x.count * 2 >= usable }
        guard !wide.isEmpty else { return baseBand }
        let maskTop = wide.map(\.y.lowerBound).min() ?? Int(baseBand.minY)
        let maskBottom = wide.map(\.y.upperBound).max() ?? Int(baseBand.maxY)
        let aboveHeight = maskTop - Int(baseBand.minY)
        let belowHeight = Int(baseBand.maxY) - maskBottom
        if aboveHeight >= 64 || belowHeight >= 64 {
            if aboveHeight >= belowHeight {
                return CGRect(x: 0, y: Int(baseBand.minY), width: usable, height: aboveHeight)
            } else {
                return CGRect(x: 0, y: maskBottom, width: usable, height: belowHeight)
            }
        }
        return baseBand
    }

    private static func bandShifts(_ images: (last: CGImage, new: CGImage), band: CGRect) -> [Double] {
        let usable = Int(band.width)
        return (0..<bands).compactMap { index in
            translation(images, in: CGRect(x: index * usable / bands, y: Int(band.minY),
                                           width: usable / bands, height: Int(band.height)))
        }
    }
    /// Vision's vertical translation from `last` to `new`, as an upward content
    /// offset: Vision's y axis points up, so content moving up reads negative.
    private static func translation(_ images: (last: CGImage, new: CGImage), in rect: CGRect) -> Double? {
        guard let last = images.last.cropping(to: rect), let new = images.new.cropping(to: rect) else { return nil }
        let request = VNTranslationalImageRegistrationRequest(targetedCGImage: new)
        guard (try? VNImageRequestHandler(cgImage: last).perform([request])) != nil,
              let result = request.results?.first else { return nil }
        return -Double(result.alignmentTransform.ty)
    }

    /// The edge to Vision: CGImages of the packed bytes.
    private static func images(_ last: [UInt8], _ new: [UInt8], width: Int, height: Int) -> (last: CGImage, new: CGImage)? {
        let space = CGColorSpace(name: CGColorSpace.sRGB)!
        guard let last = ScrollingCapturePixels.image(last, width: width, height: height, colorSpace: space),
              let new = ScrollingCapturePixels.image(new, width: width, height: height, colorSpace: space)
        else { return nil }
        return (last, new)
    }
}

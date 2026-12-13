import AppKit
import Foundation
import ImageIO
import Observation
import QuartzCore
import SwiftUI
import Synchronization

/// How the Library's grids lay out cards, Finder-style: cards keep one width and a wider window fits more
/// columns. The gaps grow with the cards, from a fifth to half a card's width, so cards breathe at every slider
/// size the way Finder's icon view does (owner, 2026-11-16: "how much better Finder spaces things out"); past
/// that the leftover goes to even side margins, never a strip on one side.
/// Shared by the captures and Cloud grid (`LibraryCollectionLayout`) and the clipboard grid, whose arrow keys
/// step by `columns`.
nonisolated struct LibraryGridMetrics: Equatable, Sendable {
    let cellWidth: CGFloat
    let columns: Int
    /// Between neighbouring cards in a row.
    let spacing: CGFloat
    /// Between rows.
    let lineSpacing: CGFloat
    let leftInset: CGFloat
    let rightInset: CGFloat

    /// The narrowest margin at either side, and above and below the grid.
    static let edgeMargin: CGFloat = 24
    static let captionTopPadding: CGFloat = 8
    /// The original two-row caption plus the space above its title.
    static let captionHeight: CGFloat = 50 + captionTopPadding

    static func minimumGap(for cellWidth: CGFloat) -> CGFloat { max(20, (cellWidth * 0.2).rounded()) }
    static func maximumGap(for cellWidth: CGFloat) -> CGFloat { max(minimumGap(for: cellWidth), (cellWidth * 0.5).rounded()) }

    init(width: CGFloat, cardWidth: CGFloat) {
        let width = max(200, width)
        let edge = Self.edgeMargin
        cellWidth = max(1, min(cardWidth, width - 2 * edge))
        let gap = Self.minimumGap(for: cellWidth)
        let fitting = max(1, floor((width - 2 * edge + gap) / (cellWidth + gap)))
        spacing = min(Self.maximumGap(for: cellWidth), max(gap, floor((width - fitting * cellWidth) / (fitting + 1))))
        // The card's own gap, not the row's: with one column, `spacing` is mostly margin, and rows 110 pt apart at
        // the largest size read as unrelated (VM, 2026-11-16).
        lineSpacing = gap
        let rowWidth = fitting * cellWidth + (fitting - 1) * spacing
        columns = Int(fitting)
        leftInset = max(edge, floor((width - rowWidth) / 2))
        // Rounding goes to the right margin, less half a point of slack so the last column can't wrap.
        rightInset = max(edge, width - rowWidth - leftInset - 0.5)
    }

    // Preserve the picture and its top inset as the caption grows.
    var cardHeight: CGFloat { floor(cellWidth * 0.625) + 12 + Self.captionHeight }
    /// The picture's height inside a card: what the inset and the caption leave.
    var pictureHeight: CGFloat { cardHeight - LibraryCardDensity(width: cellWidth).pictureInset - Self.captionHeight }
}

/// Geometry from the Heavy stock mockup, in points. Shadow blur is the CSS diameter.
///
/// Every state has every layer (both shadows, both lips): a state only changes numbers, so `LibraryCardSurface`
/// glides between them instead of adding or removing a shadow mid-click, which read as a jerk (the owner,
/// 2026-12-10: "When you click the cards the animation it very rough"). A layer a state doesn't show has strength
/// or opacity 0. Insets stay the same in every state, because a shape's inset doesn't animate.
nonisolated enum LibraryCardDepth {
    /// Selected: raised above its neighbours, with a somewhat stronger shadow and a faint light edge
    /// `LibraryCardSurface` draws, with no ring (the owner, 2026-12-09: "keep the card raised, and maybe raise the
    /// shadow"; 2026-12-10: "I would prefer a animation with the rasied look though the shadow is a bit to dark").
    case resting, hovering, selected, pressed, deleting

    init(hovering: Bool, pressed: Bool, deleting: Bool, selected: Bool = false) {
        self = deleting ? .deleting : pressed ? .pressed : selected ? .selected : hovering ? .hovering : .resting
    }

    /// The face's vertical offset: up is negative.
    var lift: CGFloat {
        switch self {
        case .resting: 0
        case .hovering: -1
        case .selected: -2
        case .pressed: 0.5
        case .deleting: 1
        }
    }

    /// The stock card's lower lip: how far below the face it shows, and how much of it.
    var lowerLip: CGFloat { self == .pressed ? 0.5 : 2 }
    var lowerLipOpacity: Double { self == .deleting ? 0 : 1 }
    /// The stock card's upper lip, 1 pt under the face: gone while pressed, the face sitting down on it.
    var upperLipOpacity: Double { self == .pressed || self == .deleting ? 0 : 1 }

    struct Shadow: Equatable {
        let offset: CGFloat
        let blur: CGFloat
        let inset: CGFloat
        /// A multiple of the theme's shadow opacity: `shadow` at rest, `pressedShadow` while pressed.
        var strength: Double = 1
    }

    /// Whether the shadows' strengths multiply the theme's pressed opacity rather than its resting one.
    var usesPressedShadow: Bool { self == .pressed }

    /// How the surface moves into this state. A press answers at once and without overshoot; everything after it
    /// (the release into Selected, hover, deselection) is Motion's `morphQuick` spring, which picks up the press's
    /// velocity where the mouse-up caught it instead of restarting from rest as the old 0.12 s ease-out did.
    var arrival: Animation {
        self == .pressed ? .spring(duration: 0.16, bounce: 0) : .spring(duration: 0.22, bounce: 0.08)
    }

    var contact: Shadow {
        switch self {
        case .resting: Shadow(offset: 4, blur: 5, inset: 1)
        case .hovering: Shadow(offset: 5, blur: 6, inset: 1, strength: 1.05)
        case .selected: Shadow(offset: 6, blur: 7, inset: 1, strength: 1.2)
        case .pressed: Shadow(offset: 2, blur: 3, inset: 1)
        case .deleting: Shadow(offset: 4, blur: 5, inset: 1, strength: 0)
        }
    }

    var key: Shadow {
        switch self {
        case .resting: Shadow(offset: 16, blur: 28, inset: 8)
        case .hovering: Shadow(offset: 20, blur: 34, inset: 8, strength: 1.05)
        case .selected: Shadow(offset: 22, blur: 38, inset: 8, strength: 1.4)
        case .pressed: Shadow(offset: 10, blur: 20, inset: 8, strength: 0.6)
        case .deleting: Shadow(offset: 16, blur: 28, inset: 8, strength: 0)
        }
    }
}

/// Cells of a given size share the same shadow outline. Each inset keeps just its latest bounds.
nonisolated struct LibraryShadowShape: Shape {
    let inset: CGFloat
    let radius: CGFloat
    private static let paths = Mutex<[CGFloat: (bounds: CGRect, radius: CGFloat, path: Path)]>([:])

    func path(in rect: CGRect) -> Path {
        Self.paths.withLock { paths in
            if let cached = paths[inset], cached.bounds == rect, cached.radius == radius { return cached.path }
            let path = RoundedRectangle(cornerRadius: radius, style: .circular).inset(by: inset).path(in: rect)
            paths[inset] = (rect, radius, path)
            return path
        }
    }
}

/// Index paths and flat positions for the same ordered snapshot of cards.
nonisolated struct LibraryDisplayOrder {
    let paths: [IndexPath]
    private let starts: [Int]
    private let counts: [Int]

    init(sectionCounts: [Int]) {
        var paths: [IndexPath] = []
        var starts: [Int] = []
        for (section, count) in sectionCounts.enumerated() {
            starts.append(paths.count)
            paths += (0..<count).map { IndexPath(item: $0, section: section) }
        }
        self.starts = starts
        self.counts = sectionCounts
        self.paths = paths
    }

    static func selected<Entry: Identifiable>(_ entries: [Entry], ids: Set<Entry.ID>) -> [Entry] {
        entries.filter { ids.contains($0.id) }
    }

    func index(at path: IndexPath) -> Int? {
        guard path.count == 2, starts.indices.contains(path.section) else { return nil }
        let index = starts[path.section] + path.item
        return paths.indices.contains(index) && paths[index] == path ? index : nil
    }

    func sectionPosition(at path: IndexPath) -> LibraryListRowPosition {
        guard path.count == 2, counts.indices.contains(path.section) else { return .single }
        return LibraryListRowPosition(indexInSection: path.item, sectionCount: counts[path.section])
    }

    func previousIndexInSection(before path: IndexPath) -> Int? {
        guard path.count == 2, path.item > 0 else { return nil }
        return index(at: IndexPath(item: path.item - 1, section: path.section))
    }

    func sectionCount(for section: Int) -> Int {
        counts.indices.contains(section) ? counts[section] : 0
    }
}

/// Badge style B (owner’s choice, 2026-10-13) uses a near-opaque white ground,
/// a hairline and a small shadow to keep marks visible over thumbnails. The
/// ground and its ink are the theme's (`AppTheme.Marks`).
enum CardMark {
    /// #1E9E4A: 3.5:1 on the white ground, where systemGreen is 2.2:1.
    static let green = Color(red: 0x1E / 255, green: 0x9E / 255, blue: 0x4A / 255)

    static let kindSymbol = Color(nsColor: .secondaryLabelColor)
}

nonisolated enum LibraryClipKind: String, Sendable {
    case text, code, link

    var symbol: String {
        switch self {
        case .text: "textformat"
        case .code: "chevron.left.forwardslash.chevron.right"
        case .link: "link"
        }
    }
}

/// The pills read left to right within each corner of the picture.
nonisolated struct LibraryCardMarks: Sendable {
    enum CloudState: Equatable, Sendable { case unshared, shared, received }
    enum Pill: Equatable, Sendable {
        case encrypted, password, expiry(Date), comments(Int), likes(Int), tall, versions(Int)
        case duration(String), kind(LibraryClipKind), gallery(Int)
    }
    let cloud: CloudState?
    var settings: [Pill] = []
    var social: [Pill] = []
    var content: [Pill] = []

    init(cloud: CloudState?, upload: CloudUpload?, tall: Bool, versions: Int = 1, content last: Pill? = nil) {
        self.cloud = cloud
        if upload?.encrypted == true { settings.append(.encrypted) }
        if upload?.hasPassword == true { settings.append(.password) }
        if let expires = upload?.expiresAt { settings.append(.expiry(expires)) }
        if let n = upload?.commentCount, n > 0 { social.append(.comments(n)) }
        if let n = upload?.likeCount, n > 0 { social.append(.likes(n)) }
        if tall { content.append(.tall) }
        if versions > 1 { content.append(.versions(versions)) }
        if let last { content.append(last) }
    }

    init(captureLink: String?, upload: CloudUpload?, tall: Bool, recordingLength: String?) {
        self.init(cloud: captureLink == nil ? .unshared : .shared, upload: upload,
                  tall: tall, content: recordingLength.map(Pill.duration))
    }

    init(upload: CloudUpload, tall: Bool, localLength: String?) {
        let last: Pill?
        if let ids = upload.galleryItemIDs { last = .gallery(ids.count) }
        else if upload.isVideo { last = .duration(upload.duration.map(Self.duration) ?? localLength ?? "—") }
        else { last = nil }
        self.init(cloud: upload.isReceived ? .received : .shared, upload: upload, tall: tall, content: last)
    }

    static func duration(_ seconds: Double) -> String {
        guard seconds.isFinite, seconds >= 0 else { return "—" }
        let whole = Int(min(seconds.rounded(), Double(Int.max / 2)))
        if whole >= 3600 { return String(format: "%d:%02d:%02d", whole / 3600, whole / 60 % 60, whole % 60) }
        return String(format: "%d:%02d", whole / 60, whole % 60)
    }

    init(clip: ClipboardEntry, upload: CloudUpload?) {
        self.init(cloud: clip.cloudLinks.isEmpty ? nil : .shared, upload: upload,
                  tall: clip.kind == .image && TallCapture.isTall(width: clip.pixelWidth, height: clip.pixelHeight),
                  versions: clip.earlierVersions.count + 1, content: ClipboardList.clipKind(of: clip).map(Pill.kind))
    }
}

nonisolated enum TallCapture {
    static func isTall(width: Int, height: Int) -> Bool {
        width >= 350 && Double(height) > Double(width) * 2.5
    }

    /// The image's top square, `width` px wide where the image is, redrawn so the cached square doesn't keep the rest.
    /// ImageIO reads all of a PNG for any part of it, so the whole image is read at every 2nd, 4th or 8th pixel, blended:
    /// the coarsest step still `width` px wide, or coarser until it holds at most 10 million pixels (40 MB; ImageIO still
    /// reads a few kinds whole, such as WebP and palette PNG). Change `:top2` in the thumbnail cache with the picture.
    static func topSquare(of source: CGImageSource, width: Int) -> CGImage? {
        guard let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let pixelWidth = properties[kCGImagePropertyPixelWidth] as? Int, pixelWidth > 0,
              let pixelHeight = properties[kCGImagePropertyPixelHeight] as? Int else { return nil }
        let image: CGImage?
        if (properties[kCGImagePropertyOrientation] as? Int ?? 1) == 1 {
            var step = [8, 4, 2].first { pixelWidth / $0 >= width } ?? 1
            while step < 8, pixelWidth * pixelHeight / (step * step) > 10_000_000 { step *= 2 }
            image = CGImageSourceCreateImageAtIndex(source, 0, [
                kCGImageSourceShouldCache: false,
                kCGImageSourceSubsampleFactor: step,
            ] as CFDictionary)
        } else {
            // Only a thumbnail comes out upright.
            image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: min(4096, max(width, width * pixelHeight / pixelWidth)),
            ] as CFDictionary)
        }
        guard let image else { return nil }
        let edge = min(image.width, image.height), side = min(width, edge)
        guard let top = image.cropping(to: CGRect(x: 0, y: 0, width: edge, height: edge)) else { return nil }
        let space = top.colorSpace.flatMap { $0.model == .rgb ? $0 : nil } ?? CGColorSpace(name: CGColorSpace.sRGB)!
        guard let context = CGContext(data: nil, width: side, height: side, bitsPerComponent: 8, bytesPerRow: 0, space: space,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
        else { return nil }
        context.interpolationQuality = .high
        context.draw(top, in: CGRect(x: 0, y: 0, width: side, height: side))
        return context.makeImage()
    }
}

nonisolated struct LibraryCardDensity {
    let width: CGFloat
    /// The theme's picture inset and corner radius on the 220 pt card (Classic's 6 and 16; Chip's 8 and 0).
    var inset: CGFloat = 6
    var radius: CGFloat = 16
    // The mockup is 220 pt wide. Smaller cards retain its minimum edge and corner sizes.
    private var scale: CGFloat { max(1, width / 220) }
    var pictureInset: CGFloat { inset * scale }
    var cornerRadius: CGFloat { radius * scale }
    /// Square when the inset is as big as the card's corner, as on Chip's square card.
    var pictureRadius: CGFloat { max(0, cornerRadius - pictureInset) }
    var showsSocial: Bool { width >= 200 }
    var showsPillText: Bool { width >= 180 }
    var separatesLocks: Bool { width >= 165 }
    var showsFullDate: Bool { width >= 165 }
}

/// Glass Sheet list layout metrics, per-page row heights, and per-theme sheet/outline radii (sd-an2y).
nonisolated enum LibraryListMetrics {
    static let clipRowHeight: CGFloat = 48
    static let captureRowHeight: CGFloat = 58
    static let fileRowHeight: CGFloat = 52
    static let commentRowHeight: CGFloat = 76
    static let likeRowHeight: CGFloat = 52

    static let sheetHorizontalMargin: CGFloat = 16
    static let sheetVerticalPadding: CGFloat = 4
    static let sheetBottomFadeHeight: CGFloat = 54
    static let floatingFooterInset: CGFloat = 56
    static let rowHorizontalInset: CGFloat = 4
    static let rowVerticalInset: CGFloat = 1

    /// Outer corner radius of a grouped list sheet for the active theme.
    static func sheetRadius(for theme: AppTheme) -> CGFloat {
        switch theme.card.recipe {
        case .flat: 0
        case .stock: theme.card.radius
        case .frost: 14
        }
    }

    /// Concentric selection outline radius for a row inset inside its sheet.
    static func outlineRadius(for theme: AppTheme) -> CGFloat {
        max(0, sheetRadius(for: theme) - rowHorizontalInset)
    }

    static func thumbnailRadius(for theme: AppTheme) -> CGFloat {
        theme.card.recipe.flatEdge != nil ? 0 : 6
    }

    static func tileRadius(for theme: AppTheme) -> CGFloat {
        theme.card.recipe.flatEdge != nil ? 0 : 7
    }

    /// Total cell height including the sheet's top/bottom padding on end rows.
    static func cellHeight(contentHeight: CGFloat, position: LibraryListRowPosition) -> CGFloat {
        contentHeight + position.topSheetPadding + position.bottomSheetPadding
    }

    /// Compact date text used at Tier 4 (< 460 pt): "2:05 PM" -> "2:05", "Nov 28, 5:31 PM" -> "Nov 28".
    static func compactDate(
        _ date: Date,
        now: Date = .now,
        calendar: Calendar = .current,
        locale: Locale = .current
    ) -> String {
        if calendar.isDate(date, inSameDayAs: now) {
            var style = Date.FormatStyle.dateTime.hour(.defaultDigits(amPM: .omitted)).minute(.twoDigits).locale(locale)
            style.calendar = calendar
            style.timeZone = calendar.timeZone
            return stripLeadingHourZero(date.formatted(style))
        }
        let sameYear = calendar.isDate(date, equalTo: now, toGranularity: .year)
        var style: Date.FormatStyle = sameYear ? .dateTime.month(.abbreviated).day() : .dateTime.month(.abbreviated).day().year()
        style.locale = locale
        style.calendar = calendar
        style.timeZone = calendar.timeZone
        return date.formatted(style)
    }

    /// Drops a leading zero before a single-digit hour ("02:05" -> "2:05", "00:05" -> "0:05")
    /// that ICU can emit when AM/PM is omitted, while leaving "0:05" and "10:03" intact.
    static func stripLeadingHourZero(_ text: String) -> String {
        guard text.hasPrefix("0"), let second = text.dropFirst().first, second.isASCII, second.isNumber else {
            return text
        }
        return String(text.dropFirst())
    }

    /// Short relative time for Comments & Likes at Tier 4 (< 460 pt): "8m", "2h", "3d".
    static func compactRelative(_ date: Date, now: Date = .now) -> String {
        let seconds = max(0, Int(now.timeIntervalSince(date)))
        if seconds < 60 { return "now" }
        if seconds < 3600 { return "\(seconds / 60)m" }
        if seconds < 86_400 { return "\(seconds / 3600)h" }
        if seconds < 86_400 * 30 { return "\(seconds / 86_400)d" }
        return compactDate(date, now: now)
    }
}

/// Where a row sits inside its section's grouped sheet.
nonisolated enum LibraryListRowPosition: Equatable, Sendable {
    case single, first, middle, last

    init(indexInSection: Int, sectionCount: Int) {
        if sectionCount <= 1 { self = .single }
        else if indexInSection <= 0 { self = .first }
        else if indexInSection >= sectionCount - 1 { self = .last }
        else { self = .middle }
    }

    var isFirst: Bool { self == .single || self == .first }
    var isLast: Bool { self == .single || self == .last }
    var topSheetPadding: CGFloat { isFirst ? LibraryListMetrics.sheetVerticalPadding : 0 }
    var bottomSheetPadding: CGFloat { isLast ? LibraryListMetrics.sheetVerticalPadding : 0 }
}

/// The 5-tier narrowing collapse ladder shared across every Library list page (sd-an2y).
/// `detailWidth` is the collection's available width (420 pt minimum with the inspector open).
nonisolated struct LibraryListRowDensity: Equatable, Sendable {
    let detailWidth: CGFloat

    /// Tier 1 (< 600 pt): tags drop from 2 to 1 (560..<600), then hide (< 560).
    var maxVisibleTags: Int {
        if detailWidth >= 600 { return 2 }
        if detailWidth >= 560 { return 1 }
        return 0
    }
    /// Tier 1 (< 600 pt): views, "Cloud only", "Another device" text, and "file request" suffix hide.
    var showsExtraMeta: Bool { detailWidth >= 600 }
    /// Tier 1 (< 600 pt): "Edited" shortens to "Ed".
    var usesShortEditedLabel: Bool { detailWidth < 600 }

    /// Tier 2 (< 540 pt): social counts hide; expiry text collapses to the hourglass glyph.
    var showsSocialCounts: Bool { detailWidth >= 540 }
    var showsExpiryText: Bool { detailWidth >= 540 }

    /// Tier 3 (< 500 pt): dual locks merge into the E2EE shield; Line 2 drops specs.
    var separatesLocks: Bool { detailWidth >= 500 }
    var showsLine2Specs: Bool { detailWidth >= 500 }

    /// Tier 4 (< 460 pt): dates/moments shorten, hover actions defer to the context menu, comment avatar hides.
    var usesCompactDate: Bool { detailWidth < 460 }
    var showsHoverActions: Bool { detailWidth >= 460 }
    var showsCommentAvatar: Bool { detailWidth >= 460 }
}

/// Fixed-zone mark placement for one list row, derived from `LibraryCardMarks` and the active narrowing tier (sd-an2y).
nonisolated struct LibraryListRowMarks: Equatable, Sendable {
    enum Line1Status: Equatable, Sendable {
        case draft
        case edited(short: Bool)
    }

    /// Zone A: at most one corner badge on the leading tile/thumbnail (gallery > duration > tall).
    let cornerPill: LibraryCardMarks.Pill?
    /// Zone B: Draft supersedes Edited (recordings with an unsaved draft never show Edited).
    let line1Status: Line1Status?
    /// Zone C: up to `density.maxVisibleTags` tags plus `+N` overflow count.
    let visibleTags: [String]
    let overflowTagCount: Int
    /// Zone C: clip earlier-version count (> 1) when present.
    let versionsCount: Int?
    /// Zone D-Top: persistent cloud/download state and hover action availability.
    let showsSharedCloud: Bool
    let showsReceivedDownload: Bool
    let showsHoverSave: Bool
    /// A saved row's filled star, shown without hovering and at every width, as the shared cloud is.
    let showsSavedStar: Bool
    let showsHoverShare: Bool
    /// Zone D-Bottom: fixed order [Comments, Likes] | [Encrypted, Password, Expiry].
    let social: [LibraryCardMarks.Pill]
    let security: [LibraryCardMarks.Pill]
    var showsSocialSecurityDivider: Bool { !social.isEmpty && !security.isEmpty }

    init(
        cardMarks: LibraryCardMarks,
        hasDraft: Bool = false,
        hasEdits: Bool = false,
        canMoveToSaved: Bool = false,
        isSaved: Bool = false,
        canShareToCloud: Bool = false,
        tags: [String] = [],
        density: LibraryListRowDensity
    ) {
        if let gallery = cardMarks.content.first(where: { if case .gallery = $0 { true } else { false } }) {
            cornerPill = gallery
        } else if let duration = cardMarks.content.first(where: { if case .duration = $0 { true } else { false } }) {
            cornerPill = duration
        } else if cardMarks.content.contains(.tall) {
            cornerPill = .tall
        } else {
            cornerPill = nil
        }

        if hasDraft {
            line1Status = .draft
        } else if hasEdits {
            line1Status = .edited(short: density.usesShortEditedLabel)
        } else {
            line1Status = nil
        }

        let maxTags = density.maxVisibleTags
        if maxTags > 0, !tags.isEmpty {
            visibleTags = Array(tags.prefix(maxTags))
            overflowTagCount = max(0, tags.count - visibleTags.count)
        } else {
            visibleTags = []
            overflowTagCount = 0
        }

        versionsCount = cardMarks.content.compactMap { pill -> Int? in
            if case .versions(let count) = pill, count > 1 { return count }
            return nil
        }.first

        showsSharedCloud = cardMarks.cloud == .shared
        showsReceivedDownload = cardMarks.cloud == .received
        showsHoverSave = density.showsHoverActions && canMoveToSaved
        showsSavedStar = isSaved
        showsHoverShare = density.showsHoverActions && canShareToCloud && !showsSharedCloud && !showsReceivedDownload

        social = density.showsSocialCounts ? cardMarks.social : []
        if !density.separatesLocks && cardMarks.settings.contains(.encrypted) && cardMarks.settings.contains(.password) {
            security = cardMarks.settings.filter { $0 != .password }
        } else {
            security = cardMarks.settings
        }
    }
}

/// Scroll view that softly fades the bottom `54 pt` of the list above the floating footer pills (sd-an2y)
/// and reports viewport width changes so list rows step through the 5-tier narrowing ladder.
final class LibraryFadingScrollView: NSScrollView {
    var fadesBottom = false {
        didSet {
            guard oldValue != fadesBottom else { return }
            updateFadeMask()
        }
    }
    var onWidthChange: ((CGFloat) -> Void)?
    private var lastReportedWidth: CGFloat = 0
    private let fadeMask = CAGradientLayer()

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        // NSScrollView's backing layer is already flipped (y = 0 at top, y = 1 at bottom),
        // so leaving fadeMask.isGeometryFlipped at its default (false) runs the gradient top-to-bottom.
        fadeMask.colors = [
            NSColor.black.cgColor,
            NSColor.black.cgColor,
            NSColor.black.withAlphaComponent(0.12).cgColor,
            NSColor.clear.cgColor,
        ]
        fadeMask.startPoint = CGPoint(x: 0.5, y: 0)
        fadeMask.endPoint = CGPoint(x: 0.5, y: 1)
    }

    required init?(coder: NSCoder) { nil }

    override func layout() {
        super.layout()
        updateFadeMask()
        let width = contentSize.width
        if width > 0, abs(width - lastReportedWidth) > 0.5 {
            lastReportedWidth = width
            let notify = onWidthChange
            DispatchQueue.main.async { notify?(width) }
        }
    }

    private func updateFadeMask() {
        let h = bounds.height
        guard fadesBottom, h > LibraryListMetrics.sheetBottomFadeHeight else {
            layer?.mask = nil
            return
        }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        fadeMask.frame = bounds
        let fadeStart = max(0, (h - LibraryListMetrics.sheetBottomFadeHeight) / h)
        let fadeKnee = max(fadeStart, (h - 14) / h)
        fadeMask.locations = [0, NSNumber(value: fadeStart), NSNumber(value: fadeKnee), 1]
        layer?.mask = fadeMask
        CATransaction.commit()
    }
}

nonisolated enum CaptureLibraryFilter: String, CaseIterable, Identifiable {
    case all, screenshots, recordings
    var id: Self { self }
    var title: String {
        switch self {
        case .all: "All Captures"
        case .screenshots: "Screenshots"
        case .recordings: "Recordings"
        }
    }
    var symbol: String {
        switch self {
        case .all: "square.stack.3d.up"
        case .screenshots: "photo.on.rectangle"
        case .recordings: "video"
        }
    }
    var searchPrompt: String {
        self == .recordings ? "Search recordings" : "Search captures"
    }
    func countLabel(for count: Int) -> String {
        if self == .recordings {
            return "\(count) \(count == 1 ? "recording" : "recordings")"
        }
        return "\(count) \(count == 1 ? "capture" : "captures")"
    }
}

/// Keeps the Grid/List choice per Library page, seeding pages not yet switched
/// from the legacy single setting (`clipboard.libraryShowsList`).
@Observable
final class LibraryPageLayoutStore {
    static let shared = LibraryPageLayoutStore()
    static let storageKey = "captureLibrary.showsListByPage"
    static let legacyKey = "clipboard.libraryShowsList"

    @ObservationIgnored private let defaults: UserDefaults
    private var overrides: [String: Bool]

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        self.overrides = (defaults.dictionary(forKey: Self.storageKey) ?? [:]).compactMapValues { $0 as? Bool }
    }

    func showsList(for pageKey: String) -> Bool {
        if let saved = overrides[pageKey] { return saved }
        return defaults.bool(forKey: Self.legacyKey)
    }

    func setShowsList(_ showsList: Bool, for pageKey: String) {
        guard self.showsList(for: pageKey) != showsList else { return }
        overrides[pageKey] = showsList
        defaults.set(overrides, forKey: Self.storageKey)
    }
}

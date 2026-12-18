import AppKit
import Observation
import SwiftUI

/// Shared live state for one Library list collection so adjacent rows hide hairlines next to selected or hovered rows
/// and adapt to the 5-tier narrowing ladder without reloading `NSCollectionView`.
@MainActor
@Observable
final class LibraryListSheetState {
    var selectedIDs: Set<String> = []
    var hoveredID: String? = nil
    var detailWidth: CGFloat = 800
}

/// Per-row sheet context provided by `CaptureLibraryCollection` in list mode.
struct LibraryListRowContext {
    var position: LibraryListRowPosition = .single
    var entryID: String = ""
    var previousID: String? = nil
    /// Vertical offset (pt) from the top of this section's sheet, used to align Chip's paper grain seamlessly across rows.
    var rowYOffset: CGFloat = 0
    var sheetState: LibraryListSheetState? = nil

    var density: LibraryListRowDensity {
        LibraryListRowDensity(detailWidth: sheetState?.detailWidth ?? 800)
    }
}

extension EnvironmentValues {
    @Entry var libraryListRowContext = LibraryListRowContext()
}

/// Seamless sheet slice chrome for Glass Sheet list rows (sd-an2y):
/// - Glass: `.regularMaterial` + theme tint + 14 pt sheet radius + 10 pt outline radius;
/// - Classic: stock face + 1 pt top gloss on `.first` + neutral double bottom lips on `.last` + 16 pt / 12 pt radius;
/// - Chip: square 0 pt flat sheet + hairline edge + continuous 2× `PaperGrain` behind rows + 0 pt square outline;
/// - Selection: `LibraryCardBorder` 2 pt accent `strokeBorder` (grey when unfocused), no blue fill;
/// - Reduce Transparency / Increase Contrast: Glass falls back to Classic's opaque face with a 1 pt high-contrast border.
struct LibraryListRowChrome: ViewModifier {
    let selected: Bool
    let hovering: Bool
    var dividerLeadingInset: CGFloat = 52
    var deleting: Bool = false

    @CurrentTheme private var theme
    @Environment(\.colorScheme) private var scheme
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.libraryListRowContext) private var context

    private var isDark: Bool { scheme == .dark }

    func body(content: Content) -> some View {
        let pos = context.position
        let sheetRadius = LibraryListMetrics.sheetRadius(for: theme)
        let sliceShape = UnevenRoundedRectangle(
            topLeadingRadius: pos.isFirst ? sheetRadius : 0,
            bottomLeadingRadius: pos.isLast ? sheetRadius : 0,
            bottomTrailingRadius: pos.isLast ? sheetRadius : 0,
            topTrailingRadius: pos.isFirst ? sheetRadius : 0,
            style: .continuous
        )
        let rowShape = RoundedRectangle(cornerRadius: LibraryListMetrics.outlineRadius(for: theme), style: .continuous)
        let hidesTopDivider = pos.isFirst || selected || hovering || previousRowIsHighlighted

        content
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background {
                if hovering && !selected {
                    rowShape.fill(Color.primary.opacity(isDark ? 0.055 : 0.038))
                        .allowsHitTesting(false)
                }
            }
            .overlay {
                if selected {
                    LibraryCardBorder(selected: true, shape: rowShape)
                        .allowsHitTesting(false)
                }
            }
            .padding(.horizontal, LibraryListMetrics.rowHorizontalInset)
            .padding(.vertical, LibraryListMetrics.rowVerticalInset)
            .padding(.top, pos.topSheetPadding)
            .padding(.bottom, pos.bottomSheetPadding)
            .background {
                sheetSliceBackground(pos: pos, sheetRadius: sheetRadius, sliceShape: sliceShape)
                    .allowsHitTesting(false)
            }
            .overlay(alignment: .top) {
                if !hidesTopDivider {
                    Rectangle()
                        .fill(dividerColor)
                        .frame(height: 0.5)
                        .padding(.leading, dividerLeadingInset)
                        .padding(.trailing, 16)
                        .allowsHitTesting(false)
                }
            }
            .opacity(deleting ? 0.5 : 1)
            .onChange(of: hovering, initial: true) { _, isNowHovering in
                guard let state = context.sheetState else { return }
                if isNowHovering { state.hoveredID = context.entryID }
                else if state.hoveredID == context.entryID { state.hoveredID = nil }
            }
            .onChange(of: context.entryID) { oldID, _ in
                if let state = context.sheetState, state.hoveredID == oldID {
                    state.hoveredID = nil
                }
            }
            .onDisappear {
                if let state = context.sheetState, state.hoveredID == context.entryID {
                    state.hoveredID = nil
                }
            }
    }

    private var previousRowIsHighlighted: Bool {
        guard let prev = context.previousID, let state = context.sheetState else { return false }
        return state.selectedIDs.contains(prev) || state.hoveredID == prev
    }

    private var dividerColor: Color {
        if let edge = theme.card.pictureEdge { return edge.color }
        return Color.primary.opacity(isDark ? 0.085 : 0.075)
    }

    /// Seamless solid face midpoint so multi-row Classic and Chip sheets show zero banding across slices.
    private var solidFaceColor: Color {
        let colors = theme.card.face.map(\.color)
        guard let first = colors.first else { return WorkspaceChrome.background }
        guard let last = colors.last, colors.count > 1 else { return first }
        return first.mix(with: last, by: 0.5)
    }

    @ViewBuilder
    private func sheetSliceBackground(pos: LibraryListRowPosition, sheetRadius: CGFloat, sliceShape: UnevenRoundedRectangle) -> some View {
        let frost = (reduceTransparency || contrast == .increased) ? nil : theme.card.recipe.frost
        let shadowAlpha = theme.card.shadow

        ZStack {
            // Outer sheet shadow, masked out of the slice and never bleeding into adjacent rows.
            ZStack {
                let key = LibraryCardDepth.resting.key, contact = LibraryCardDepth.resting.contact
                sliceShape.fill(.black)
                    .padding(.horizontal, key.inset)
                    .shadow(color: .black.opacity(shadowAlpha * 0.85), radius: key.blur / 2, y: pos.isLast ? key.offset : 4)
                sliceShape.fill(.black)
                    .padding(.horizontal, contact.inset)
                    .shadow(color: .black.opacity(shadowAlpha * 0.7), radius: contact.blur / 2, y: pos.isLast ? contact.offset : 2)
            }
            .mask {
                Rectangle()
                    .padding(.horizontal, -36)
                    .padding(.top, pos.isFirst ? -12 : 0)
                    .padding(.bottom, pos.isLast ? -36 : 0)
                    .overlay { sliceShape.fill(.black).blendMode(.destinationOut) }
                    .compositingGroup()
            }

            // Classic's neutral double bottom lips on the last slice of each sheet (owner approved).
            if pos.isLast, case .stock(let stock) = theme.card.recipe {
                sliceShape.fill(stock.lowerLip.color).offset(y: 2)
                sliceShape.fill(stock.upperLip.color).offset(y: 1)
            }

            // Face: Glass frost when transparency is on, else solid face.
            if let frost {
                sliceShape.fill(frost.material.material)
                sliceShape.fill(frost.tint.color)
            } else {
                sliceShape.fill(solidFaceColor)
            }

            // Classic's 1 pt top gloss along the sheet's top edge.
            if pos.isFirst, case .stock(let stock) = theme.card.recipe {
                Canvas { ctx, size in
                    let path = sliceShape.path(in: CGRect(origin: .zero, size: size))
                    ctx.clip(to: path)
                    ctx.clip(to: path.offsetBy(dx: 0, dy: 1), options: .inverse)
                    ctx.fill(path, with: .color(stock.gloss.color))
                }
            }

            // Chip's kraft paper grain behind the row's content, Y-aligned continuously across rows.
            if theme.card.paper > 0 && contrast != .increased {
                GeometryReader { geo in
                    let offset = context.rowYOffset.truncatingRemainder(dividingBy: 256)
                    CardPaperGrain()
                        .opacity(theme.card.paper)
                        .frame(width: geo.size.width, height: geo.size.height + 256)
                        .offset(y: -offset)
                }
                .clipShape(sliceShape)
            }

            // Outer perimeter hairline only: extend seamless top/bottom edges past the clip rect so no seam draws between rows.
            sheetPerimeterBorder(pos: pos, sheetRadius: sheetRadius, frost: frost)
                .clipShape(sliceShape)
        }
    }

    private func sheetPerimeterBorder(pos: LibraryListRowPosition, sheetRadius: CGFloat, frost: AppTheme.Frost?) -> some View {
        let strokeColor: Color
        let lineWidth: CGFloat
        if contrast == .increased {
            strokeColor = Color.primary.opacity(0.65)
            lineWidth = 1
        } else if let edge = theme.card.recipe.flatEdge {
            strokeColor = edge.color
            lineWidth = 0.5
        } else if let frost {
            strokeColor = frost.rim.color
            lineWidth = 0.5
        } else {
            strokeColor = Color.primary.opacity(0.08)
            lineWidth = 0.5
        }

        let extendedShape = UnevenRoundedRectangle(
            topLeadingRadius: pos.isFirst ? sheetRadius : 0,
            bottomLeadingRadius: pos.isLast ? sheetRadius : 0,
            bottomTrailingRadius: pos.isLast ? sheetRadius : 0,
            topTrailingRadius: pos.isFirst ? sheetRadius : 0,
            style: .continuous
        )
        return extendedShape
            .strokeBorder(strokeColor, lineWidth: lineWidth)
            .padding(.top, pos.isFirst ? 0 : -2)
            .padding(.bottom, pos.isLast ? 0 : -2)
    }
}

/// Reusable 4-zone Glass Sheet list row skeleton (Zones A, B, C, D + optional `extraLine` reserved for search highlights).
struct LibraryListRowLayout<Leading: View, Line1: View, Line2: View, ExtraLine: View, Trailing: View>: View {
    let leadingWidth: CGFloat
    @ViewBuilder let leading: () -> Leading
    @ViewBuilder let line1: () -> Line1
    @ViewBuilder let line2: () -> Line2
    @ViewBuilder let extraLine: () -> ExtraLine
    @ViewBuilder let trailing: () -> Trailing

    init(
        leadingWidth: CGFloat,
        @ViewBuilder leading: @escaping () -> Leading,
        @ViewBuilder line1: @escaping () -> Line1,
        @ViewBuilder line2: @escaping () -> Line2,
        @ViewBuilder extraLine: @escaping () -> ExtraLine = { EmptyView() },
        @ViewBuilder trailing: @escaping () -> Trailing
    ) {
        self.leadingWidth = leadingWidth
        self.leading = leading
        self.line1 = line1
        self.line2 = line2
        self.extraLine = extraLine
        self.trailing = trailing
    }

    var body: some View {
        HStack(spacing: 11) {
            leading()
                .frame(width: leadingWidth, alignment: .center)
            VStack(alignment: .leading, spacing: 2.5) {
                line1()
                line2()
                extraLine()
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .layoutPriority(1)
            trailing()
        }
        .padding(.horizontal, 12)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// Framed thumbnail container for list rows (opaque above Chip's paper grain, square with `pictureEdge` in Chip).
struct LibraryListThumbnailFrame<Content: View>: View {
    let width: CGFloat
    let height: CGFloat
    var cornerPill: LibraryCardMarks.Pill? = nil
    var showsVideoGlyph: Bool = false
    @ViewBuilder let content: () -> Content
    @CurrentTheme private var theme
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let radius = LibraryListMetrics.thumbnailRadius(for: theme)
        let isChip = theme.card.recipe.flatEdge != nil
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        let borderColor = theme.card.pictureEdge?.color ?? Color.primary.opacity(scheme == .dark ? 0.16 : 0.12)

        ZStack {
            theme.card.well.color
            content()
        }
        .frame(width: width, height: height)
        .clipShape(shape)
        .overlay { shape.strokeBorder(borderColor, lineWidth: 0.5) }
        .shadow(color: isChip ? .clear : .black.opacity(scheme == .dark ? 0.30 : 0.12), radius: 2, y: 1)
        .overlay(alignment: .bottomTrailing) {
            if let cornerPill {
                LibraryListCornerPill(pill: cornerPill)
                    .padding(2)
            } else if showsVideoGlyph {
                Image(systemName: "play.fill")
                    .font(.system(size: 7, weight: .bold))
                    .foregroundStyle(theme.marks.ink.color)
                    .padding(.horizontal, 3.5)
                    .padding(.vertical, 2)
                    .background(theme.marks.fill.color, in: RoundedRectangle(cornerRadius: 3.5, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 3.5, style: .continuous).strokeBorder(Color.primary.opacity(0.16), lineWidth: 0.5))
                    .padding(2)
            }
        }
        .accessibilityHidden(true)
    }
}

/// At most one micro-badge on the bottom-right corner of a list thumbnail/tile (`▶ 0:42`, `↕`, or `⧉ N`).
struct LibraryListCornerPill: View {
    let pill: LibraryCardMarks.Pill
    @CurrentTheme private var theme

    var body: some View {
        Group {
            switch pill {
            case .duration(let time):
                HStack(spacing: 2) {
                    Image(systemName: "play.fill").font(.system(size: 6.5, weight: .bold))
                    Text(time).monospacedDigit()
                }
                .padding(.horizontal, 3.5)
                .padding(.vertical, 1)
            case .tall:
                Image(systemName: "rectangle.expand.vertical")
                    .font(.system(size: 7.5, weight: .bold))
                    .padding(.horizontal, 2.5)
                    .padding(.vertical, 1.5)
            case .gallery(let count):
                HStack(spacing: 2) {
                    Image(systemName: "photo.stack").font(.system(size: 6.5, weight: .bold))
                    Text("\(count)").monospacedDigit()
                }
                .padding(.horizontal, 3.5)
                .padding(.vertical, 1)
            default:
                EmptyView()
            }
        }
        .font(.system(size: 8.5, weight: .semibold))
        .foregroundStyle(theme.marks.ink.color)
        .background(theme.marks.fill.color, in: RoundedRectangle(cornerRadius: 3.5, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 3.5, style: .continuous).strokeBorder(Color.primary.opacity(0.16), lineWidth: 0.5))
    }
}

/// Zone A 30×30 kind tile for Clipboard & Snippets list rows (opaque above Chip's paper grain).
struct LibraryListClipTile: View {
    let entry: ClipboardEntry
    var cornerPill: LibraryCardMarks.Pill? = nil
    @CurrentTheme private var theme
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let radius = LibraryListMetrics.tileRadius(for: theme)
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        let isDark = scheme == .dark

        ClipboardFilePreview(entry: entry, size: 64, mode: .fill) {
            let form = ClipboardList.textForm(of: entry)
            if entry.kind == .image, let url = entry.imageURL {
                ZStack {
                    theme.card.well.color
                    ClipboardThumbnail(url: url, maxPixelSize: 64)
                }
                .frame(width: 30, height: 30)
                .clipShape(shape)
                .overlay { shape.strokeBorder(theme.card.pictureEdge?.color ?? Color.primary.opacity(isDark ? 0.2 : 0.12), lineWidth: 0.5) }
                .overlay(alignment: .bottomTrailing) {
                    if let cornerPill {
                        LibraryListCornerPill(pill: cornerPill).padding(1.5)
                    }
                }
            } else if case .color(let hex) = form, let color = Color(clipboardHex: hex) {
                shape.fill(color)
                    .overlay { shape.strokeBorder(isDark ? Color.white.opacity(0.4) : Color.black.opacity(0.18), lineWidth: 1) }
            } else if case .palette(let hexes) = form {
                PaletteStripes(hexes: hexes)
                    .clipShape(shape)
                    .overlay { shape.strokeBorder(isDark ? Color.white.opacity(0.4) : Color.black.opacity(0.18), lineWidth: 1) }
            } else if entry.kind == .files, let path = entry.filePaths.first {
                Image(nsImage: NSWorkspace.shared.icon(forFile: path))
                    .resizable()
                    .scaledToFit()
            } else if entry.kind == .snippet {
                ZStack {
                    shape.fill(isDark ? Color.orange.opacity(0.16) : Color.orange.opacity(0.12))
                    Image(systemName: "text.badge.star")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(isDark ? Color(red: 1, green: 0.82, blue: 0.28) : Color(red: 0.78, green: 0.52, blue: 0.04))
                }
                .overlay { shape.strokeBorder(Color.orange.opacity(isDark ? 0.28 : 0.24), lineWidth: 0.5) }
            } else {
                let kind = ClipboardList.clipKind(of: entry) ?? .text
                ZStack {
                    shape.fill(tileFill(for: kind, isDark: isDark))
                    switch kind {
                    case .code:
                        Text("</>")
                            .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                            .foregroundStyle(isDark ? Color(red: 0.61, green: 0.78, blue: 1) : Color(red: 0, green: 0.4, blue: 0.84))
                    case .link:
                        Image(systemName: "link")
                            .font(.system(size: 12.5, weight: .semibold))
                            .foregroundStyle(isDark ? Color(red: 0.49, green: 0.78, blue: 1) : Color(red: 0, green: 0.44, blue: 0.88))
                    case .text:
                        Text("Aa")
                            .font(.system(size: 11.5, weight: .semibold))
                            .foregroundStyle(Color.primary.opacity(isDark ? 0.82 : 0.74))
                    }
                }
                .overlay { shape.strokeBorder(tileBorder(for: kind, isDark: isDark), lineWidth: 0.5) }
            }
        }
        .frame(width: 30, height: 30)
        .clipShape(shape)
        .overlay {
            if entry.referencedImage != nil {
                shape.strokeBorder(theme.card.pictureEdge?.color ?? Color.primary.opacity(isDark ? 0.2 : 0.12), lineWidth: 0.5)
            }
        }
        .accessibilityHidden(true)
    }

    private func tileFill(for kind: LibraryClipKind, isDark: Bool) -> Color {
        switch kind {
        case .code: isDark ? Color(red: 0.04, green: 0.52, blue: 1).opacity(0.16) : Color(red: 0.90, green: 0.94, blue: 0.98)
        case .link: isDark ? Color(red: 0.35, green: 0.78, blue: 0.98).opacity(0.16) : Color(red: 0.90, green: 0.95, blue: 0.98)
        case .text: theme.card.recipe.frost != nil ? Color.primary.opacity(isDark ? 0.08 : 0.06) : theme.card.textWell.color
        }
    }

    private func tileBorder(for kind: LibraryClipKind, isDark: Bool) -> Color {
        switch kind {
        case .code: Color.accentColor.opacity(isDark ? 0.30 : 0.24)
        case .link: Color(red: 0.35, green: 0.78, blue: 0.98).opacity(isDark ? 0.28 : 0.24)
        case .text: theme.card.pictureEdge?.color ?? Color.primary.opacity(isDark ? 0.14 : 0.09)
        }
    }
}

/// Zone B Line 1 status pill: orange draft dot or quiet "Edited" / "Ed" pill.
struct LibraryListLine1Status: View {
    let status: LibraryListRowMarks.Line1Status

    var body: some View {
        switch status {
        case .draft:
            Circle()
                .fill(.orange)
                .frame(width: 6.5, height: 6.5)
                .help("Unsaved draft")
        case .edited(let short):
            Text(short ? "Ed" : "Edited")
                .font(DS.TypeScale.badge)
                .foregroundStyle(.secondary)
                .padding(.horizontal, 5)
                .padding(.vertical, 1)
                .background(Palette.fill, in: Capsule())
                .help("Edited")
        }
    }
}

/// Zone C colored tag pills + optional `+N` overflow chip.
struct LibraryListTagChips: View {
    let visibleTags: [String]
    let overflowCount: Int
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        if !visibleTags.isEmpty {
            HStack(spacing: 4) {
                ForEach(visibleTags, id: \.self) { tag in
                    HStack(spacing: 3) {
                        Circle()
                            .fill(CaptureTagStyles.shared.color(for: tag) ?? .secondary)
                            .frame(width: 5, height: 5)
                        Text(tag).lineLimit(1)
                    }
                    .font(.system(size: 9.5, weight: .medium))
                    .foregroundStyle(Color.primary.opacity(scheme == .dark ? 0.74 : 0.70))
                    .padding(.horizontal, 5)
                    .padding(.vertical, 1)
                    .background(Color.primary.opacity(scheme == .dark ? 0.075 : 0.055), in: RoundedRectangle(cornerRadius: 4, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 4, style: .continuous).strokeBorder(Color.primary.opacity(0.10), lineWidth: 0.5))
                }
                if overflowCount > 0 {
                    Text("+\(overflowCount)")
                        .font(.system(size: 9.5, weight: .medium))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 4.5)
                        .padding(.vertical, 1)
                        .background(Color.primary.opacity(scheme == .dark ? 0.075 : 0.055), in: RoundedRectangle(cornerRadius: 4, style: .continuous))
                }
            }
            .fixedSize()
        }
    }
}

/// Zone C earlier-versions chip for image clips (`square.stack N`).
struct LibraryListVersionsChip: View {
    let count: Int
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        HStack(spacing: 2.5) {
            Image(systemName: "square.stack").font(.system(size: 8.5, weight: .semibold))
            Text("\(count)").monospacedDigit()
        }
        .font(.system(size: 9.5, weight: .semibold))
        .foregroundStyle(Color.primary.opacity(scheme == .dark ? 0.74 : 0.68))
        .padding(.horizontal, 5)
        .padding(.vertical, 1)
        .background(Color.primary.opacity(scheme == .dark ? 0.085 : 0.06), in: RoundedRectangle(cornerRadius: 4, style: .continuous))
        .help("\(count) versions")
        .fixedSize()
    }
}

/// Zone D 2-line right rail:
/// - Top: hover `☆`/`☁` or persistent green `checkmark.icloud.fill` (or Received `↓ Download` pill) + Date;
/// - Bottom: Comments · Likes | Encrypted · Password · Expiry.
struct LibraryListRightRail: View {
    let marks: LibraryListRowMarks
    let density: LibraryListRowDensity
    let hovering: Bool
    let dateText: String
    var isDownloadingReceived: Bool = false
    /// The star: adds to Saved, or takes a saved row out.
    var onMoveToSaved: (() -> Void)? = nil
    var onCloudAction: (() -> Void)? = nil

    @Environment(\.colorScheme) private var scheme
    @State private var hoveringStar = false
    @State private var hoveringCloud = false

    var body: some View {
        VStack(alignment: .trailing, spacing: 2.5) {
            HStack(spacing: 6) {
                if marks.showsReceivedDownload {
                    Button { onCloudAction?() } label: {
                        HStack(spacing: 3.5) {
                            Image(systemName: "tray.and.arrow.down")
                                .font(.system(size: 10.5, weight: .semibold))
                            if !density.usesCompactDate {
                                Text(isDownloadingReceived ? "Downloading…" : "Download")
                                    .font(.system(size: 10.5, weight: .medium))
                            }
                        }
                        .foregroundStyle(Color.primary.opacity(0.84))
                        .padding(.horizontal, density.usesCompactDate ? 6 : 8)
                        .padding(.vertical, 3)
                        .background(Color.primary.opacity(scheme == .dark ? 0.11 : 0.07), in: Capsule())
                        .overlay(Capsule().strokeBorder(Color.primary.opacity(0.14), lineWidth: 0.5))
                    }
                    .buttonStyle(.plain)
                    .disabled(isDownloadingReceived)
                    .help("Download received file")
                    .accessibilityLabel("Download received file")
                } else {
                    // A filled star stays while the Library is busy, dimmed, as on a grid card.
                    if (hovering && marks.showsHoverSave && onMoveToSaved != nil) || marks.showsSavedStar {
                        Button { onMoveToSaved?() } label: {
                            Image(systemName: LibrarySaveStar.symbol(isSaved: marks.showsSavedStar))
                                .font(.system(size: 12, weight: hoveringStar ? .semibold : .regular))
                                .foregroundStyle(LibrarySaveStar.tint(isSaved: marks.showsSavedStar) ?? (hoveringStar ? Color.primary : Color.secondary))
                                .frame(width: 20, height: 20)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .disabled(onMoveToSaved == nil)
                        .onHover { hoveringStar = $0 }
                        .help(LibrarySaveStar.title(isSaved: marks.showsSavedStar))
                        .accessibilityLabel(LibrarySaveStar.title(isSaved: marks.showsSavedStar))
                    }
                    if marks.showsSharedCloud {
                        Button { onCloudAction?() } label: {
                            Image(systemName: "checkmark.icloud.fill")
                                .font(.system(size: 12.5))
                                .foregroundStyle(CardMark.green)
                                .frame(width: 20, height: 20)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .help("Copy cloud link")
                        .accessibilityLabel("Copy cloud link")
                    } else if hovering && marks.showsHoverShare, let onCloudAction {
                        Button(action: onCloudAction) {
                            Image(systemName: "icloud.and.arrow.up")
                                .font(.system(size: 12, weight: hoveringCloud ? .semibold : .regular))
                                .foregroundStyle(hoveringCloud ? Color.primary : Color.secondary)
                                .frame(width: 20, height: 20)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .onHover { hoveringCloud = $0 }
                        .help("Share to Cloud")
                        .accessibilityLabel("Share to Cloud")
                    }
                }
                Text(dateText)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
                    .lineLimit(1)
            }

            if !marks.social.isEmpty || !marks.security.isEmpty {
                HStack(spacing: 5.5) {
                    if !marks.social.isEmpty {
                        HStack(spacing: 5.5) {
                            ForEach(Array(marks.social.enumerated()), id: \.offset) { _, pill in
                                socialMark(pill)
                            }
                        }
                    }
                    if marks.showsSocialSecurityDivider {
                        Rectangle()
                            .fill(Color.primary.opacity(0.16))
                            .frame(width: 0.5, height: 9)
                    }
                    if !marks.security.isEmpty {
                        HStack(spacing: 4) {
                            ForEach(Array(marks.security.enumerated()), id: \.offset) { _, pill in
                                securityMark(pill)
                            }
                        }
                    }
                }
                .font(.system(size: 10, weight: .medium))
                .monospacedDigit()
            }
        }
        .fixedSize(horizontal: true, vertical: false)
    }

    @ViewBuilder
    private func socialMark(_ pill: LibraryCardMarks.Pill) -> some View {
        switch pill {
        case .comments(let n):
            HStack(spacing: 2.5) {
                Image(systemName: "bubble.left.fill")
                    .font(.system(size: 9))
                    .foregroundStyle(scheme == .dark ? Color(red: 0.35, green: 0.78, blue: 0.98) : .blue)
                Text(n.formatted()).foregroundStyle(Color.primary.opacity(0.80))
            }
            .help(CloudUploadText.comments(n) ?? "")
        case .likes(let n):
            HStack(spacing: 2.5) {
                Image(systemName: "heart.fill")
                    .font(.system(size: 9))
                    .foregroundStyle(scheme == .dark ? Color(red: 1, green: 0.36, blue: 0.33) : .red)
                Text(n.formatted()).foregroundStyle(Color.primary.opacity(0.80))
            }
            .help(CloudUploadText.likes(n) ?? "")
        default:
            EmptyView()
        }
    }

    @ViewBuilder
    private func securityMark(_ pill: LibraryCardMarks.Pill) -> some View {
        switch pill {
        case .encrypted:
            Image(systemName: "lock.shield.fill")
                .font(.system(size: 9.5))
                .foregroundStyle(.secondary)
                .help("End-to-end encrypted")
        case .password:
            Image(systemName: "lock.fill")
                .font(.system(size: 9))
                .foregroundStyle(.secondary)
                .help("Password protected")
        case .expiry(let date):
            let expired = date <= .now
            if density.showsExpiryText {
                HStack(spacing: 2) {
                    Image(systemName: "hourglass").font(.system(size: 8.5))
                    Text(CloudUploadText.expiryShort(date))
                }
                .font(.system(size: 9, weight: .semibold))
                .foregroundStyle(expired ? (scheme == .dark ? Color(red: 1, green: 0.48, blue: 0.45) : Color(red: 0.80, green: 0.13, blue: 0.10)) : Color.primary.opacity(0.76))
                .padding(.horizontal, 4.5)
                .padding(.vertical, 0.5)
                .background(
                    expired ? Color.red.opacity(scheme == .dark ? 0.22 : 0.12) : Color.primary.opacity(scheme == .dark ? 0.09 : 0.065),
                    in: RoundedRectangle(cornerRadius: 3.5, style: .continuous)
                )
                .overlay {
                    if expired {
                        RoundedRectangle(cornerRadius: 3.5, style: .continuous)
                            .strokeBorder(Color.red.opacity(0.32), lineWidth: 0.5)
                    }
                }
                .help(CloudUploadText.expiryDate(date))
            } else {
                Image(systemName: "hourglass")
                    .font(.system(size: 9.5))
                    .foregroundStyle(expired ? Color.red : .secondary)
                    .help(CloudUploadText.expiryDate(date))
            }
        default:
            EmptyView()
        }
    }
}

/// Compact download progress ring over a list thumbnail while Quick Look or Received downloads an upload.
struct LibraryListFetchRing: View {
    let uploadID: String
    var isReceivedDownload: Bool = false

    var body: some View {
        let fetch = CloudLibraryModel.shared.previewFetch
        let previewIndex = fetch?.uploadIDs.firstIndex(of: uploadID)
        let activePreview = previewIndex.map { $0 >= (fetch?.index ?? .max) } ?? false
        if activePreview || isReceivedDownload {
            ZStack {
                Color.black.opacity(0.45)
                if activePreview, let fetch, previewIndex == fetch.index, fetch.fraction > 0 {
                    ProgressView(value: fetch.fraction)
                        .progressViewStyle(.circular)
                        .controlSize(.mini)
                        .tint(.white)
                } else {
                    ProgressView()
                        .controlSize(.mini)
                        .tint(.white)
                }
            }
            .environment(\.colorScheme, .dark)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("Downloading")
        }
    }
}

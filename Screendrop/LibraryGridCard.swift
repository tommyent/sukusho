import ImageIO
import SwiftUI

extension EnvironmentValues {
    @Entry var libraryCellPressed = false
    @Entry var libraryCardDensity = LibraryCardDensity(width: 220)
}

struct LibraryGridCard<Picture: View, Caption: View>: View {
    let marks: LibraryCardMarks
    let cloudAction: () -> Void
    var cloudEnabled = true
    var usesTextWell = false
    @ViewBuilder let picture: () -> Picture
    @ViewBuilder let caption: () -> Caption
    @CurrentTheme private var theme

    var body: some View {
        GeometryReader { geometry in
            let density = LibraryCardDensity(width: geometry.size.width, inset: theme.card.inset, radius: theme.card.radius)
            let pictureHeight = max(1, geometry.size.height - density.pictureInset - LibraryGridMetrics.captionHeight)
            VStack(alignment: .leading, spacing: 0) {
                picture()
                    .frame(width: max(1, geometry.size.width - 2 * density.pictureInset),
                           height: pictureHeight)
                    .libraryCardChip(radius: density.pictureRadius, height: pictureHeight, usesTextWell: usesTextWell)
                    .overlay(alignment: .topLeading) { pills(settings(for: density), density: density) }
                    .overlay(alignment: .topTrailing) { cloudButton.padding(6) }
                    .overlay(alignment: .bottomLeading) { if density.showsSocial { pills(marks.social, density: density) } }
                    .overlay(alignment: .bottomTrailing) { pills(marks.content, density: density) }
                caption()
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
                    // A theme's gutter is from the card's edge, and this stack already sits the picture's inset in.
                    .padding(.horizontal, theme.card.gutter.map { max(0, $0 - density.pictureInset) } ?? density.pictureInset)
                    .padding(.top, LibraryGridMetrics.captionTopPadding)
            }
            .environment(\.libraryCardDensity, density)
            .padding([.top, .horizontal], density.pictureInset)
        }
    }

    @ViewBuilder private var cloudButton: some View {
        switch marks.cloud {
        case .unshared, .shared:
            CardCloudBadge(isShared: marks.cloud == .shared, action: cloudAction).disabled(!cloudEnabled)
        case .received:
            Button(action: cloudAction) {
                Image(systemName: "tray.and.arrow.down").font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(theme.marks.idle.color).frame(width: 24, height: 24).cardMark(Circle())
            }
            .buttonStyle(.plain).help("Download received file").accessibilityLabel("Download received file")
        case nil: EmptyView()
        }
    }

    private func settings(for density: LibraryCardDensity) -> [LibraryCardMarks.Pill] {
        if !density.separatesLocks && marks.settings.contains(.encrypted) && marks.settings.contains(.password) {
            return marks.settings.filter { $0 != .password }
        }
        return marks.settings
    }

    private func pills(_ values: [LibraryCardMarks.Pill], density: LibraryCardDensity) -> some View {
        HStack(spacing: 3) {
            ForEach(Array(values.enumerated()), id: \.offset) { _, value in pill(value, density: density) }
        }
        .fixedSize().padding(6)
    }

    @ViewBuilder private func pill(_ mark: LibraryCardMarks.Pill, density: LibraryCardDensity) -> some View {
        switch mark {
        case .encrypted: Image(systemName: "lock.shield.fill").cardPill().help("End-to-end encrypted")
        case .password: Image(systemName: "lock.fill").cardPill().help("Password protected")
        case .expiry(let date):
            compactLabel(CloudUploadText.expiryShort(date), symbol: "hourglass", density: density)
                .cardPill(date <= .now ? .red : nil).help(CloudUploadText.expiryDate(date))
        case .comments(let n):
            Label { Text(n.formatted()) } icon: { Image(systemName: "bubble.left.fill").foregroundStyle(.blue) }
                .cardPill().help(CloudUploadText.comments(n) ?? "")
        case .likes(let n):
            Label { Text(n.formatted()) } icon: { Image(systemName: "heart.fill").foregroundStyle(.red) }
                .cardPill().help(CloudUploadText.likes(n) ?? "")
        case .tall: TallCapture.badge
        case .versions(let n): compactLabel("\(n)", symbol: "square.stack", density: density).cardPill().help("\(n) versions")
        case .duration(let time): Label(time, systemImage: "play.fill").cardPill().monospacedDigit()
        case .kind(let kind):
            Image(systemName: kind.symbol)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(CardMark.kindSymbol)
                .padding([.bottom, .trailing], 2)
                .accessibilityLabel(kind.rawValue).help(kind.rawValue.capitalized)
        case .gallery(let n): Label("\(n)", systemImage: "photo.stack").cardPill().help("\(n) images")
        }
    }
    @ViewBuilder private func compactLabel(_ text: String, symbol: String, density: LibraryCardDensity) -> some View {
        if density.showsPillText { Label(text, systemImage: symbol) }
        else { Image(systemName: symbol).accessibilityLabel(text) }
    }

}

/// Grid cards share one surface, drawn by the theme's card recipe. List rows retain their compact backing.
struct LibraryCardSurface: ViewModifier {
    let layout: CaptureLibraryLayout
    let selected: Bool
    let hovering: Bool
    var deleting = false

    @Environment(\.libraryCellPressed) private var pressed
    @Environment(\.colorScheme) private var scheme
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @CurrentTheme private var theme

    private var dark: Bool { scheme == .dark }
    private let shape = RoundedRectangle(cornerRadius: DS.Radius.sheet, style: .continuous)

    func body(content: Content) -> some View {
        if layout == .grid {
            let depth = LibraryCardDepth(hovering: hovering, pressed: pressed, deleting: deleting, selected: selected)
            let edge = theme.card.recipe.flatEdge
            GeometryReader { geometry in
                let density = LibraryCardDensity(width: geometry.size.width, inset: theme.card.inset, radius: theme.card.radius)
                let radius = density.cornerRadius
                let outline = RoundedRectangle(cornerRadius: radius, style: .circular)
                content
                    .background {
                        switch theme.card.recipe {
                        case .stock(let stock): self.stock(stock, depth, shape: outline, radius: radius).allowsHitTesting(false)
                        case .flat: flat(depth, shape: outline, radius: radius).allowsHitTesting(false)
                        case .frost(let frost): self.frost(frost, depth, shape: outline, radius: radius).allowsHitTesting(false)
                        }
                    }
                    .overlay {
                        // Paper only: the caption strip and any margin round the picture, so a capture is never textured.
                        if theme.card.paper > 0 && contrast != .increased {
                            CardPaperGrain().opacity(theme.card.paper)
                                .mask { CardPaper(inset: density.pictureInset).fill(style: FillStyle(eoFill: true)) }
                        }
                    }
                    .overlay(alignment: .bottom) {
                        // The picture's bottom edge: a line on its last half point, as wide as the picture and inside the
                        // card's outer edge.
                        if let pictureEdge = theme.card.pictureEdge {
                            Rectangle().fill(pictureEdge.color).frame(height: 0.5).padding(.horizontal, max(0.5, density.pictureInset))
                                .padding(.bottom, LibraryGridMetrics.captionHeight).allowsHitTesting(false)
                        }
                    }
                    .overlay {
                        if contrast == .increased {
                            // A shadow alone is too faint a mark of selection there: Increase Contrast keeps a ring.
                            outline.strokeBorder(Color.primary.opacity(selected ? 1 : 0.65), lineWidth: selected ? 2 : 1)
                        } else if let edge {
                            // Hover and selection firm the hairline up rather than lifting the card.
                            outline.strokeBorder(edge.color, lineWidth: hovering || selected ? 1 : 0.5).allowsHitTesting(false)
                        } else if theme.card.recipe.frost == nil || reduceTransparency {
                            // Reduce Transparency draws a frost card's opaque face, which needs its resting border.
                            LibraryCardBorder(selected: false, shape: outline)
                        }
                    }
                    .overlay {
                        // Selected: the faint light edge that goes with its stronger shadow, always there so it fades.
                        // Its own trigger: AppKit selects on mouse-down, while the depth still reads pressed.
                        if contrast != .increased {
                            outline.strokeBorder(.white.opacity(dark ? 0.3 : 0.75), lineWidth: 1)
                                .opacity(selected ? 1 : 0).allowsHitTesting(false)
                                .animation(reduceMotion ? nil : .morphQuick, value: selected)
                        }
                    }
                    // Every recipe rises and sinks, Chip too (it used to stay put and shade on a press). Reduce
                    // Motion keeps the face still and changes the shadows at once.
                    .offset(y: reduceMotion ? 0 : depth.lift)
                    .animation(reduceMotion ? nil : Self.motion(to: depth), value: depth)
            }
        } else {
            let frost = reduceTransparency || contrast == .increased ? nil : theme.card.recipe.frost
            content
                .background(Color.primary.opacity(selected ? 0.075 : hovering ? 0.035 : 0.012), in: shape)
                // Glass: the cards' whole frost, tint too; the material alone left text at 4:1 over a white picture in Dark.
                .background { if let frost { shape.fill(frost.tint.color) } }
                .background(frost.map { AnyShapeStyle($0.material.material) } ?? AnyShapeStyle(WorkspaceChrome.background), in: shape)
                .overlay {
                    if selected || frost == nil {
                        LibraryCardBorder(selected: selected)
                    }
                }
        }
    }

    /// A press answers at once and without overshoot; everything after it (the release into Selected, hover,
    /// deselection) is a spring that picks up the press's velocity where the mouse-up caught it, instead of
    /// restarting from rest as the old 0.12 s ease-out did.
    static func motion(to depth: LibraryCardDepth) -> Animation {
        depth == .pressed ? .spring(duration: 0.16, bounce: 0) : .morphQuick
    }

    private func stock(_ stock: AppTheme.Stock, _ depth: LibraryCardDepth, shape: RoundedRectangle, radius: CGFloat) -> some View {
        ZStack {
            shadow(depth.key, depth: depth, radius: radius)
            shadow(depth.contact, depth: depth, radius: radius)
            shape.fill(lip(stock, lower: true)).offset(y: depth.lowerLip).opacity(depth.lowerLipOpacity)
            shape.fill(lip(stock, lower: false)).offset(y: 1).opacity(depth.upperLipOpacity)
            shape.fill(LinearGradient(colors: theme.card.face.map(\.color), startPoint: .top, endPoint: .bottom))
            Canvas { context, size in
                let path = shape.path(in: CGRect(origin: .zero, size: size))
                context.clip(to: path)
                context.clip(to: path.offsetBy(dx: 0, dy: 1), options: .inverse)
                context.fill(path, with: .color(stock.gloss.color))
            }
        }
        .accessibilityHidden(true)
    }

    /// The stock card's two shadows under a flat face: no lips, no gloss, square when the theme's radius is 0.
    private func flat(_ depth: LibraryCardDepth, shape: RoundedRectangle, radius: CGFloat) -> some View {
        ZStack {
            shadow(depth.key, depth: depth, radius: radius)
            shadow(depth.contact, depth: depth, radius: radius)
            shape.fill(LinearGradient(colors: theme.card.face.map(\.color), startPoint: .top, endPoint: .bottom))
        }
        .accessibilityHidden(true)
    }

    /// Frosted glass: the stock card's two shadows, kept outside the card so they can't darken the see-through face,
    /// then the material, the theme's tint and a light rim. Increase Contrast and Reduce Transparency get the opaque face.
    @ViewBuilder
    private func frost(_ frost: AppTheme.Frost, _ depth: LibraryCardDepth, shape: RoundedRectangle, radius: CGFloat) -> some View {
        ZStack {
            ZStack {
                shadow(depth.key, depth: depth, radius: radius)
                shadow(depth.contact, depth: depth, radius: radius)
            }
            .mask {
                Rectangle().padding(-64)
                    .overlay { shape.fill(.black).blendMode(.destinationOut) }
                    .compositingGroup()
            }
            if reduceTransparency || contrast == .increased {
                shape.fill(LinearGradient(colors: theme.card.face.map(\.color), startPoint: .top, endPoint: .bottom))
            } else {
                shape.fill(frost.material.material)
                shape.fill(frost.tint.color)
                shape.strokeBorder(frost.rim.color, lineWidth: 0.5)
            }
        }
        .accessibilityHidden(true)
    }

    private func shadow(_ spec: LibraryCardDepth.Shadow, depth: LibraryCardDepth, radius: CGFloat) -> some View {
        let alpha = min(1, (depth.usesPressedShadow ? theme.card.pressedShadow : theme.card.shadow) * spec.strength)
        return LibraryShadowShape(inset: spec.inset, radius: radius).fill(.black)
            .shadow(color: .black.opacity(alpha), radius: spec.blur * theme.card.shadowBlur / 2, y: spec.offset * theme.card.shadowOffset)
    }

    /// A selected card keeps its own lips: selection is its shadow, never the accent.
    private func lip(_ stock: AppTheme.Stock, lower: Bool) -> Color {
        (lower ? stock.lowerLip : stock.upperLip).color
    }
}

/// A card's paper: all of it but the picture, which sits `inset` in from the top and sides and ends on the caption strip.
/// Filled even-odd, the picture is the hole.
nonisolated struct CardPaper: Shape {
    let inset: CGFloat

    func path(in rect: CGRect) -> Path {
        var path = Path(rect)
        path.addRect(CGRect(x: rect.minX + inset, y: rect.minY + inset, width: rect.width - 2 * inset,
                            height: rect.height - inset - LibraryGridMetrics.captionHeight))
        return path
    }
}

/// Chip's paper grain, one tile for light and dark (the owner's pick, 2026-11-19: kraft, paper only, subtle), made
/// from ambientCG's Paper006 (CC0) by scripts/make-paper-grain.py. Its black marks at low alpha darken light paper
/// and its white marks lift dark paper, as a multiply and a screen would, without a blend mode: one translucent
/// image per card, at the theme's strength.
struct CardPaperGrain: View {
    private static let tile: CGImage? = Bundle.main.url(forResource: "PaperGrain", withExtension: "png")
        .flatMap { CGImageSourceCreateWithURL($0 as CFURL, nil) }
        .flatMap { CGImageSourceCreateImageAtIndex($0, 0, nil) }

    var body: some View {
        if let tile = Self.tile {
            // 2x: one texel is half a point, as in the mockups.
            Image(decorative: tile, scale: 2).resizable(resizingMode: .tile)
                .allowsHitTesting(false).accessibilityHidden(true)
        }
    }
}

struct LibraryGridCaption<Title: View>: View {
    @Environment(\.libraryCardDensity) private var density
    let date: Date
    var sourceIcon: (image: NSImage, ringed: Bool)?
    /// The star: adds to Saved, or with `isSaved` (filled) takes the card out of Saved.
    var saveAction: (() -> Void)?
    var isSaved = false
    var saveDisabled = false
    @State private var hoveringStar = false
    var capture: CaptureLibraryItem?
    @ViewBuilder let title: () -> Title

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 4) {
                title()
                    .font(DS.TypeScale.cardTitle).lineLimit(1).truncationMode(.tail)
                Spacer(minLength: 0)
                if capture?.hasDraft == true {
                    Image(systemName: "circle.fill").font(.system(size: 6)).foregroundStyle(.orange).libraryRaisedIcon()
                }
                if let capture, capture.session != nil { AgentPromptCardMark(item: capture, size: 16).id(capture.id).fixedSize().libraryRaisedIcon() }
            }
            .frame(height: 16)
            HStack(spacing: 4) {
                if let sourceIcon {
                    Image(nsImage: sourceIcon.image).resizable().frame(width: 13, height: 13)
                        .libraryRaisedIcon(ringed: sourceIcon.ringed)
                }
                if let capture, let hit = CaptureLibraryModel.shared.searchHits[capture.id] {
                    hit.compact.highlighted.lineLimit(1)
                } else {
                    Text(density.showsFullDate ? CaptureLibraryItem.dateTitle(date) : date.formatted(date: .omitted, time: .shortened)).lineLimit(1)
                }
                Spacer(minLength: 0)
                if let saveAction {
                    Button(action: saveAction) {
                        Image(systemName: LibrarySaveStar.symbol(isSaved: isSaved))
                            .font(.system(size: 11, weight: hoveringStar ? .semibold : .regular))
                            .foregroundStyle(LibrarySaveStar.tint(isSaved: isSaved) ?? (hoveringStar ? Color.primary : Color.secondary))
                            .libraryRaisedIcon()
                            .frame(width: 22, height: 22)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .disabled(saveDisabled)
                    .onHover { hoveringStar = $0 }
                    .help(LibrarySaveStar.title(isSaved: isSaved))
                    .accessibilityLabel(LibrarySaveStar.title(isSaved: isSaved))
                }
            }
            .font(DS.TypeScale.label).foregroundStyle(.secondary)
        }
    }
}

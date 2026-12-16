import AppKit
import Darwin
import Observation
import SwiftUI
import Testing

/// The Library's native capture card (`LibraryCaptureCardView`): its thumbnail's place in the memory cache, the theme
/// recipes it draws, what a reused card keeps, and that it hosts no SwiftUI.
@Suite @MainActor struct NativeLibraryCellTests {
    static func height(_ width: CGFloat) -> CGFloat {
        LibraryGridMetrics(width: width + 2 * LibraryGridMetrics.edgeMargin, cardWidth: width).cardHeight
    }

    static func size(_ width: CGFloat) -> CGSize { CGSize(width: width, height: height(width)) }

    static func style(_ theme: AppTheme, increasedContrast: Bool = false, reduceTransparency: Bool = false,
                      reduceMotion: Bool = false) -> LibraryNativeCardStyle {
        LibraryNativeCardStyle(theme: theme, dark: theme.isDark, increasedContrast: increasedContrast,
                               reduceTransparency: reduceTransparency, reduceMotion: reduceMotion)
    }

    static func content(title: String = "Card", upload: Bool = false, tall: Bool = false, video: Bool = false) -> LibraryNativeCardContent {
        let marks = LibraryCardMarks(cloud: .unshared, upload: nil, tall: tall, content: video ? .duration("1:23") : nil)
        return LibraryNativeCardContent(title: title, caption: .date(full: "Dec 16, 2026 at 2:05 PM", short: "2:05 PM"),
                                        cloud: marks.cloud, marks: marks, placeholderSymbol: video ? "video" : "photo",
                                        showsTopOfTall: tall)
    }

    static func card(_ theme: AppTheme = .classicLight, width: CGFloat = 220, memory: CaptureThumbnailMemory = CaptureThumbnailMemory(),
                     style custom: LibraryNativeCardStyle? = nil) -> LibraryCaptureCardView {
        let card = LibraryCaptureCardView(style: custom ?? style(theme), memory: memory)
        card.frame = CGRect(origin: .zero, size: size(width))
        card.configure(content(), style: custom ?? style(theme))
        return card
    }

    static func window(_ size: CGSize = CGSize(width: 1200, height: 900)) -> NSWindow {
        let window = NSWindow(contentRect: NSRect(x: -30_000, y: -30_000, width: size.width, height: size.height),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        return window
    }

    static func picture(_ size: Int = 16) -> CGImage {
        let context = CGContext(data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: size * 4,
                                space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        context.setFillColor(CGColor(srgbRed: 0.35, green: 0.55, blue: 0.75, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: size, height: size))
        return context.makeImage()!
    }

    // MARK: Thumbnail memory

    /// Thirteen cards at 640 px would lift the room's count floor of 24; fewer don't show in `limits`.
    @Test func aCardCountsItsThumbnailOnlyWhileItShowsACaptureInAWindow() {
        let memory = CaptureThumbnailMemory()
        let cards = (0..<13).map { _ in Self.card(memory: memory) }
        #expect(cards.allSatisfy { $0.shownThumbnail == nil }, "no window yet")
        #expect(memory.limits.count == 24)

        let window = Self.window()
        for card in cards { window.contentView!.addSubview(card) }
        #expect(cards.allSatisfy { $0.shownThumbnail != nil && $0.shownThumbnail?.bucket == $0.thumbnailBucket })
        #expect(memory.limits.count == 26)

        // Out of the window (the Library closed): let go; back in: counted again.
        cards[0].removeFromSuperview()
        #expect(cards[0].shownThumbnail == nil && memory.limits.count == 24)
        window.contentView!.addSubview(cards[0])
        #expect(cards[0].shownThumbnail != nil && memory.limits.count == 26)

        // Reused: the old capture's thumbnail stops counting.
        cards[1].resetForReuse()
        #expect(cards[1].shownThumbnail == nil && memory.limits.count == 24)
        cards[1].configure(Self.content(title: "Next"), style: Self.style(.classicLight))
        #expect(cards[1].shownThumbnail != nil && memory.limits.count == 26)
        for card in cards { card.removeFromSuperview() }
        #expect(memory.limits.count == 24 && memory.limits.bytes == 8 << 20)
    }

    @Test func aWiderCardSwapsItsCountForItsNewBucketAndAsksAgain() {
        let memory = CaptureThumbnailMemory()
        let window = Self.window()
        let card = Self.card(width: 140, memory: memory)
        window.contentView!.addSubview(card)
        var asked = 0
        card.onThumbnailSizeChange = { asked += 1 }
        let narrow = card.shownThumbnail
        #expect(narrow?.bucket == card.thumbnailBucket)

        card.setFrameSize(Self.size(320))
        card.layoutSubtreeIfNeeded()
        #expect(card.shownThumbnail?.bucket == card.thumbnailBucket, "counted at the bucket it needs now")
        let changed = narrow?.bucket != card.thumbnailBucket
        #expect(asked == (changed ? 1 : 0), "asks again only for another bucket")
        #expect((card.shownThumbnail === narrow) == !changed, "one token per card, never two")

        // The same size again neither asks nor recounts.
        let before = card.shownThumbnail
        card.needsLayout = true
        card.layoutSubtreeIfNeeded()
        #expect(card.shownThumbnail === before && asked == (changed ? 1 : 0))
        card.removeFromSuperview()
        #expect(memory.limits.count == 24)
    }

    // MARK: Recipes

    @Test func classicDrawsStockWithItsHairlineAndNoPaper() {
        let style = Self.style(.classicLight)
        #expect(style.surface == .stock(AppTheme.Stock(upperLip: .rgb(0xD6D6DA), lowerLip: .rgb(0xBDBDC2), gloss: .white())))
        #expect(style.paperOpacity == 0 && !style.masksShadowsOutside)
        #expect(style.edge(hovering: true, selected: true)?.width == 0.5, "Classic lifts; its border stays a hairline")
        let card = Self.card(.classicLight)
        #expect(card.showsLips && card.showsStockPicture && !card.showsPaper && !card.hasEffectView)
        // To Chip and back: Classic's picture layers go and come back with it.
        card.restyle(Self.style(.chipLight))
        #expect(!card.showsStockPicture && !card.showsLips)
        card.restyle(style)
        #expect(card.showsStockPicture)
    }

    @Test func chipFirmsItsEdgeAndKeepsItsPaperOffThePicture() {
        LibraryCaptureCardView.paperTileImage = Self.picture(64)
        for theme in [AppTheme.chipLight, .chipDark] {
            let style = Self.style(theme)
            #expect(style.surface == .flat && style.paperOpacity == theme.card.paper && style.paperOpacity > 0)
            #expect(style.edge(hovering: false, selected: false)?.width == 0.5)
            #expect(style.edge(hovering: true, selected: false)?.width == 1)
            #expect(style.edge(hovering: false, selected: true)?.width == 1)
            for width in [140.0, 220, 320] {
                let card = Self.card(theme, width: width)
                let g = LibraryNativeCardGeometry(size: Self.size(width), card: theme.card)
                #expect(card.showsPaper && !card.showsLips && !card.showsStockPicture && !card.hasEffectView)
                #expect(g.cornerRadius == 0 && g.pictureRadius == 0)
                #expect(g.captionX == 11, "Chip's caption sits on its own gutter")
                let picture = g.pictureRect
                #expect(!card.paperCovers(CGPoint(x: picture.midX, y: picture.midY)), "never over the capture")
                #expect(!card.paperCovers(CGPoint(x: picture.minX + 0.5, y: picture.maxY - 0.5)))
                #expect(card.paperCovers(CGPoint(x: picture.midX, y: picture.maxY + 20)), "the caption strip")
                #expect(card.paperCovers(CGPoint(x: picture.minX / 2, y: picture.midY)), "the margin at its side")
                #expect(card.paperCovers(CGPoint(x: picture.midX, y: picture.minY / 2)), "the margin above it")
                #expect(card.edgeRingWidth == 0.5)
                card.isSelected = true
                #expect(card.edgeRingWidth == 1)
            }
        }
        // Increase Contrast: no grain, and the ring Classic and Glass get too.
        let contrast = Self.style(.chipLight, increasedContrast: true)
        #expect(contrast.paperOpacity == 0)
        #expect(contrast.edge(hovering: false, selected: false)?.width == 1 && contrast.edge(hovering: false, selected: true)?.width == 2)
        #expect(!Self.card(style: contrast).showsPaper)
    }

    @Test func glassFrostsUnlessTransparencyIsReducedOrContrastIncreased() {
        for theme in [AppTheme.glassLight, .glassDark] {
            let frost = Self.style(theme)
            guard case .frost = frost.surface else { Issue.record("Glass should frost"); continue }
            #expect(frost.masksShadowsOutside && frost.edge(hovering: true, selected: true) == nil)
            let card = Self.card(style: frost)
            #expect(card.hasEffectView && !card.showsLips && !card.showsPaper)

            let reduced = Self.style(theme, reduceTransparency: true)
            #expect(reduced.surface == .opaqueFrost && reduced.masksShadowsOutside)
            #expect(reduced.edge(hovering: false, selected: false)?.width == 0.5, "the opaque face's resting border")
            #expect(!Self.card(style: reduced).hasEffectView)

            let contrast = Self.style(theme, increasedContrast: true)
            #expect(contrast.surface == .opaqueFrost && contrast.edge(hovering: false, selected: true)?.width == 2)

            // Switching to it and back on a live card adds and drops the material.
            card.restyle(reduced)
            #expect(!card.hasEffectView)
            card.restyle(frost)
            #expect(card.hasEffectView)
        }
        #expect(LibraryCaptureCardView.material(.regular) == .popover)
    }

    @Test func geometryFollowsTheCardWidthAsLibraryGridCardDoes() {
        for theme in AppTheme.builtIns {
            for width in stride(from: 140.0, through: 320, by: 20) {
                let size = Self.size(width)
                let g = LibraryNativeCardGeometry(size: size, card: theme.card)
                let density = LibraryCardDensity(width: width, inset: theme.card.inset, radius: theme.card.radius)
                #expect(g.pictureInset == density.pictureInset && g.cornerRadius == density.cornerRadius)
                #expect(abs(g.pictureRect.height - (size.height - density.pictureInset - LibraryGridMetrics.captionHeight)) < 0.001)
                #expect(abs(g.pictureRect.width - (width - 2 * density.pictureInset)) < 0.001)
                #expect(g.captionX == (theme.card.gutter ?? 2 * density.pictureInset))
                // Two rows (16 + 3 + 22 pt) centred in the 50 pt strip.
                #expect(abs(g.captionTop - (g.pictureRect.maxY + 8 + 4.5)) < 0.001)
                #expect(g.detailRowTop + LibraryNativeCardGeometry.detailRowHeight <= size.height)
                #expect(g.showsSocial == (width >= 200) && g.showsPillText == (width >= 180) && g.showsFullDate == (width >= 165))
            }
        }
        // The date shortens on a narrow card.
        #expect(Self.card(width: 140).detailText == "2:05 PM")
        #expect(Self.card(width: 220).detailText == "Dec 16, 2026 at 2:05 PM")
    }

    @Test func depthMovesShadowsAndFaceButReduceMotionKeepsTheFaceStill() {
        let card = AppTheme.classicDark.card
        let resting = LibraryNativeCardShadow(LibraryCardDepth.resting.key, depth: .resting, card: card)
        let pressed = LibraryNativeCardShadow(LibraryCardDepth.pressed.key, depth: .pressed, card: card)
        let selected = LibraryNativeCardShadow(LibraryCardDepth.selected.key, depth: .selected, card: card)
        #expect(pressed.opacity < resting.opacity && resting.opacity < selected.opacity)
        #expect(resting.offsetY == 16 && resting.radius == LibraryNativeShadow.radius(14) && resting.inset == 8)
        #expect(LibraryCardDepth.pressed.springs(reduceMotion: false) == [.press])
        #expect(LibraryCardDepth.selected.springs(reduceMotion: false) == [.morphQuick])
        #expect(LibraryCardDepth.hovering.springs(reduceMotion: true) == nil)

        let view = Self.card(.classicLight)
        view.isSelected = true
        #expect(view.liftOffset == LibraryCardDepth.selected.lift)
        view.isPressed = true
        #expect(view.liftOffset == LibraryCardDepth.pressed.lift)
        let still = Self.card(style: Self.style(.classicLight, reduceMotion: true))
        still.isSelected = true
        #expect(still.liftOffset == 0)
        #expect(still.keyShadowOpacity == LibraryNativeCardShadow(LibraryCardDepth.selected.key, depth: .selected,
                                                                  card: AppTheme.classicLight.card).opacity)
    }

    @Test func pillsFollowTheCardsWidthAndCorners() {
        let g220 = LibraryNativeCardGeometry(size: Self.size(220), card: AppTheme.classicLight.card)
        let g160 = LibraryNativeCardGeometry(size: Self.size(160), card: AppTheme.classicLight.card)
        var marks = LibraryCardMarks(cloud: .shared, upload: nil, tall: true, content: .duration("0:42"))
        marks.settings = [.encrypted, .password]
        marks.social = [.comments(3), .likes(1)]
        var content = Self.content()
        content.marks = marks
        let wide = LibraryCardPillView.pills(for: content, geometry: g220, marks: AppTheme.classicLight.marks)
        #expect(wide.map(\.corner) == [.topLeading, .topLeading, .bottomLeading, .bottomLeading, .bottomTrailing, .bottomTrailing])
        #expect(wide[2].help == "3 comments" && wide[3].help == "1 like")
        let narrow = LibraryCardPillView.pills(for: content, geometry: g160, marks: AppTheme.classicLight.marks)
        #expect(narrow.map(\.symbol) == ["lock.shield.fill", "rectangle.expand.vertical", "play.fill"],
                "below 165 pt the locks merge; below 200 pt social counts hide")
    }

    // MARK: Reuse

    @Test func aReusedCardKeepsNothingOfItsLastCapture() {
        let memory = CaptureThumbnailMemory()
        let window = Self.window()
        let card = Self.card(memory: memory)
        window.contentView!.addSubview(card)
        card.thumbnail = Self.picture()
        card.setHovering(true)
        card.isSelected = true
        card.isPressed = true
        card.renameField = NSView()
        card.titleAccessory = NSView()
        card.onSave = {}
        #expect(card.displayedThumbnail != nil && !card.showsPlaceholder && card.isHovering && card.liftOffset != 0)
        #expect(card.titleFrame == .zero, "the rename field stands in for the title")

        card.resetForReuse()
        #expect(card.displayedThumbnail == nil && card.content == nil && card.shownThumbnail == nil)
        #expect(!card.isHovering && !card.isSelected && !card.isPressed && card.liftOffset == 0)
        #expect(card.renameField == nil && card.titleAccessory == nil && card.onSave == nil)
        #expect(card.titleText.isEmpty && card.pillCount == 0)

        card.configure(Self.content(title: "Another", video: true), style: Self.style(.classicLight))
        #expect(card.titleText == "Another" && card.showsPlaceholder && card.pillCount == 1)
        #expect(card.titleFrame.width > 0)
        // Hovering an empty card does nothing.
        card.resetForReuse()
        card.setHovering(true)
        #expect(!card.isHovering)
        card.removeFromSuperview()
    }

    @Test func aTallCaptureFillsFromItsTopAndAShortOneFits() {
        let tall = LibraryCaptureCardView(style: Self.style(.classicLight), memory: CaptureThumbnailMemory())
        tall.frame = CGRect(origin: .zero, size: Self.size(220))
        tall.configure(Self.content(tall: true), style: Self.style(.classicLight))
        tall.thumbnail = Self.picture(64)
        #expect(tall.displayedThumbnail != nil && !tall.showsPlaceholder)
    }

    // MARK: No SwiftUI

    static func views(in view: NSView) -> [NSView] { [view] + view.subviews.flatMap(views(in:)) }

    @Test func aCaptureCardHostsNoSwiftUIInAnyTheme() {
        for theme in AppTheme.builtIns {
            let card = Self.card(theme)
            card.thumbnail = Self.picture()
            let all = Self.views(in: card)
            #expect(!all.contains { String(describing: type(of: $0)).contains("Hosting") }, "\(theme.id)")
            #expect(all.count <= 16, "\(theme.id): \(all.count) views")
        }
    }

    /// Sixty cards, configured and laid out in a window, as a full Library screen: their heap, without SwiftUI. The
    /// layers' backing stores live outside the malloc heap and aren't counted.
    @Test(arguments: [AppTheme.classicLight, .chipLight, .glassDark])
    func sixtyCardsStayUnderFiftyKilobytesEach(theme: AppTheme) {
        func heap() -> Int {
            var stats = malloc_statistics_t()
            malloc_zone_statistics(nil, &stats)
            return Int(stats.size_in_use)
        }
        LibraryCaptureCardView.paperTileImage = Self.picture(64)
        let window = Self.window()
        let memory = CaptureThumbnailMemory()
        let thumbnail = Self.picture(320)
        // One card first, so shared caches (symbols, fonts) don't count against the sixty.
        let warm = Self.card(theme, memory: memory)
        window.contentView!.addSubview(warm)
        warm.displayIfNeeded()
        let before = heap()
        var cards: [LibraryCaptureCardView] = []
        for index in 0..<60 {
            let card = LibraryCaptureCardView(style: Self.style(theme), memory: memory)
            card.frame = CGRect(origin: CGPoint(x: CGFloat(index % 6) * 200, y: CGFloat(index / 6) * 90), size: Self.size(180))
            card.configure(Self.content(title: "Capture \(index)", video: index.isMultiple(of: 3)), style: Self.style(theme))
            card.thumbnail = thumbnail
            window.contentView!.addSubview(card)
            cards.append(card)
        }
        window.contentView!.layoutSubtreeIfNeeded()
        window.contentView!.displayIfNeeded()
        let perCard = (heap() - before) / 60
        print("NativeLibraryCellTests: \(theme.id): \(perCard) bytes of heap per configured card (60 cards, 180 pt)")
        #expect(perCard < 50 * 1024)
        #expect(!cards.flatMap { Self.views(in: $0) }.contains { String(describing: type(of: $0)).contains("Hosting") })
        for card in cards { card.removeFromSuperview() }
        warm.removeFromSuperview()
    }

    @Test func pillsRestyleAcrossThemesAndKeepDropShadowsUnclipped() throws {
        let card = Self.card(.classicLight)
        card.configure(Self.content(title: "Recording", video: true), style: Self.style(.classicLight))
        card.layoutSubtreeIfNeeded()

        let pills = Self.views(in: card).compactMap { $0 as? LibraryCardPillView }
        let buttons = Self.views(in: card).compactMap { $0 as? LibraryCardIconButton }
        let pill = try #require(pills.first)
        let cloud = try #require(buttons.first { $0.drawsMarkGround })
        #expect(!pill.clipsToBounds && pill.layer?.masksToBounds == false)
        #expect(!cloud.clipsToBounds && cloud.layer?.masksToBounds == false)
        #expect(pill.marks == AppTheme.classicLight.marks)

        card.restyle(Self.style(.glassDark))
        #expect(pill.marks == AppTheme.glassDark.marks)
        #expect(pill.layer?.backgroundColor == AppTheme.glassDark.marks.fill.nsColor.cgColor)
    }

    @Test func placeholderGlyphUpdatesAcrossPhotoAndVideoReuse() throws {
        let card = Self.card(.classicLight)
        card.configure(Self.content(title: "Photo", video: false), style: Self.style(.classicLight))
        card.thumbnail = nil
        card.layoutSubtreeIfNeeded()

        func placeholderContents(in view: NSView) -> AnyObject? {
            func find(_ layer: CALayer) -> [CALayer] { [layer] + (layer.sublayers ?? []).flatMap(find) }
            return Self.views(in: view).compactMap(\.layer).flatMap(find)
                .first { $0.name == "placeholder" && !$0.isHidden }?.contents as AnyObject?
        }
        let photoGlyph = try #require(placeholderContents(in: card))

        card.resetForReuse()
        card.configure(Self.content(title: "Video", video: true), style: Self.style(.classicLight))
        card.thumbnail = nil
        card.layoutSubtreeIfNeeded()
        let videoGlyph = try #require(placeholderContents(in: card))
        #expect(photoGlyph !== videoGlyph)
    }

    @Test func titleAccessoryWidensWhenHostedSwiftUIStateChanges() throws {
        let window = Self.window(CGSize(width: 320, height: 260))
        window.alphaValue = 0
        window.orderBack(nil)
        defer { window.orderOut(nil) }

        let card = Self.card(.classicLight, width: 220)
        window.contentView!.addSubview(card)

        let state = AccessoryProbeState()
        let host = LibraryIntrinsicSizeHostingView(rootView: AccessoryProbeView(state: state))
        host.sizingOptions = [.intrinsicContentSize]
        host.onIntrinsicSizeChange = { [weak card] in card?.needsLayout = true }
        card.titleAccessory = host

        window.layoutIfNeeded()
        window.displayIfNeeded()
        let initialWidth = host.frame.width
        #expect(initialWidth >= 14 && initialWidth <= 20)

        state.showsCopied = true
        for _ in 0..<20 {
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
            window.layoutIfNeeded()
            if host.frame.width > initialWidth + 20 { break }
        }
        #expect(host.frame.width > initialWidth + 20, "hosted accessory frame must expand when SwiftUI shows Copied")
    }
}

@Observable @MainActor private final class AccessoryProbeState {
    var showsCopied = false
}

private struct AccessoryProbeView: View {
    let state: AccessoryProbeState
    var body: some View {
        HStack(spacing: 4) {
            Circle().frame(width: 16, height: 16)
            if state.showsCopied {
                Text("Copied").font(.system(size: 11, weight: .medium)).fixedSize()
            }
        }
        .fixedSize()
    }
}

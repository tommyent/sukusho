import AppKit
import QuartzCore
import SwiftUI

// The Library's capture card drawn with AppKit views and Core Animation layers, in place of a SwiftUI hosting view per
// cell (792 KB a cell on m1, and most of a Library reopen in `NSHostingView.layout()`). It draws what
// `LibraryGridCard` + `LibraryCardSurface` draw, value for value, and keeps that SwiftUI card for the Cloud, Comments
// and Likes pages and for the render checks. Text is the only thing a card draws itself; everything else is layer
// properties and shared images, so a card holds no picture-sized bitmap of its own.

/// How the theme's card recipe is drawn under the window's accessibility settings: the choices `LibraryCardSurface`
/// makes from its environment.
nonisolated struct LibraryNativeCardStyle: Equatable {
    var theme: AppTheme
    var dark: Bool
    var increasedContrast = false
    var reduceTransparency = false
    var reduceMotion = false

    var card: AppTheme.Card { theme.card }

    enum Surface: Equatable {
        /// Classic: lips, gradient face and its gloss line.
        case stock(AppTheme.Stock)
        /// Chip: a flat face.
        case flat
        /// Glass: the material, its tint and rim.
        case frost(AppTheme.Frost)
        /// Glass under Reduce Transparency or Increase Contrast: its opaque face, shadows still outside it.
        case opaqueFrost
    }

    var surface: Surface {
        switch card.recipe {
        case .stock(let stock): .stock(stock)
        case .flat: .flat
        case .frost(let frost): reduceTransparency || increasedContrast ? .opaqueFrost : .frost(frost)
        }
    }

    /// Glass keeps its shadows outside the card, so they can't darken the see-through face.
    var masksShadowsOutside: Bool { card.recipe.frost != nil }
    /// Paper grain over the margin and caption strip, never the picture; none under Increase Contrast.
    var paperOpacity: Double { increasedContrast ? 0 : card.paper }
    var showsSelectedLightEdge: Bool { !increasedContrast }
    var selectedLightEdge: NSColor { .white.withAlphaComponent(dark ? 0.3 : 0.75) }

    /// The ring over the card: Increase Contrast's, Chip's hairline, or the resting border of an opaque face.
    func edge(hovering: Bool, selected: Bool) -> (color: NSColor, width: CGFloat)? {
        if increasedContrast { return (NSColor.labelColor.withAlphaComponent(selected ? 1 : 0.65), selected ? 2 : 1) }
        if let edge = card.recipe.flatEdge { return (edge.nsColor, hovering || selected ? 1 : 0.5) }
        if card.recipe.frost == nil || reduceTransparency { return (NSColor.labelColor.withAlphaComponent(0.08), 0.5) }
        return nil
    }
}

/// Where a card's parts sit, in its own flipped coordinates: `LibraryGridCard`'s stacks worked out once.
nonisolated struct LibraryNativeCardGeometry: Equatable {
    let size: CGSize
    let cornerRadius: CGFloat
    let pictureInset: CGFloat
    let pictureRadius: CGFloat
    let pictureRect: CGRect
    /// The caption's side margin from the card's edge, and its two rows' top.
    let captionX: CGFloat
    let captionTop: CGFloat
    let showsSocial: Bool
    let showsPillText: Bool
    let separatesLocks: Bool
    let showsFullDate: Bool

    static let titleRowHeight: CGFloat = 16
    static let detailRowHeight: CGFloat = 22
    static let rowSpacing: CGFloat = 3

    init(size: CGSize, card: AppTheme.Card) {
        self.size = size
        let density = LibraryCardDensity(width: size.width, inset: card.inset, radius: card.radius)
        cornerRadius = density.cornerRadius
        pictureInset = density.pictureInset
        pictureRadius = density.pictureRadius
        pictureRect = CGRect(x: pictureInset, y: pictureInset, width: max(1, size.width - 2 * pictureInset),
                             height: max(1, size.height - pictureInset - LibraryGridMetrics.captionHeight))
        captionX = card.gutter ?? 2 * pictureInset
        // The caption's two rows (16 + 3 + 22 pt) sit centred in the strip under its top padding.
        let strip = LibraryGridMetrics.captionHeight - LibraryGridMetrics.captionTopPadding
        let rows = Self.titleRowHeight + Self.rowSpacing + Self.detailRowHeight
        captionTop = pictureRect.maxY + LibraryGridMetrics.captionTopPadding + (strip - rows) / 2
        showsSocial = density.showsSocial
        showsPillText = density.showsPillText
        separatesLocks = density.separatesLocks
        showsFullDate = density.showsFullDate
    }

    var captionWidth: CGFloat { max(0, size.width - 2 * captionX) }
    var detailRowTop: CGFloat { captionTop + Self.titleRowHeight + Self.rowSpacing }
    /// The rectangle of the paper: all of the card but the picture.
    var paperHole: CGRect {
        CGRect(x: pictureInset, y: pictureInset, width: size.width - 2 * pictureInset,
               height: size.height - pictureInset - LibraryGridMetrics.captionHeight)
    }
}

/// SwiftUI's `shadow(radius:)` in Core Animation's terms. Fitted by rendering a square's shadow both ways at 2x
/// (radius 2.5, 14 and 19, within a level of 255 over the whole falloff): CA's radius is about 2.1 times
/// SwiftUI's, and SwiftUI's wider shadows carry a little more of their colour.
nonisolated enum LibraryNativeShadow {
    static func radius(_ swiftUIRadius: CGFloat) -> CGFloat { swiftUIRadius * 2.1 }
    static func opacity(_ alpha: Double, swiftUIRadius: CGFloat) -> Float {
        Float(min(1, alpha * (1 + 0.0135 * swiftUIRadius)))
    }
}

/// One of a card's two drop shadows (`LibraryCardDepth.Shadow`) under the theme's strength, blur and offset.
nonisolated struct LibraryNativeCardShadow: Equatable {
    let opacity: Float
    let radius: CGFloat
    let offsetY: CGFloat
    let inset: CGFloat

    init(_ spec: LibraryCardDepth.Shadow, depth: LibraryCardDepth, card: AppTheme.Card) {
        let alpha = min(1, (depth.usesPressedShadow ? card.pressedShadow : card.shadow) * spec.strength)
        let swiftUIRadius = spec.blur * card.shadowBlur / 2
        opacity = LibraryNativeShadow.opacity(alpha, swiftUIRadius: swiftUIRadius)
        radius = LibraryNativeShadow.radius(swiftUIRadius)
        offsetY = spec.offset * card.shadowOffset
        inset = spec.inset
    }
}

/// What a capture card shows, resolved from the capture and the models before it reaches the view.
struct LibraryNativeCardContent {
    enum Caption: Equatable {
        case date(full: String, short: String)
        /// A search match's runs; marked runs are bold and underlined.
        case searchHit([LibraryNativeCardRun])
    }

    var title: String
    var caption: Caption
    var sourceIcon: NSImage?
    /// Names the icon in the shared cache of raised icons, such as its app's bundle ID.
    var sourceIconKey = ""
    var sourceIconRinged = false
    var hasDraft = false
    var isSaved = false
    var saveEnabled = true
    var cloud: LibraryCardMarks.CloudState?
    var cloudEnabled = true
    var marks: LibraryCardMarks
    /// The expiry pill's short text and its full date, for its help.
    var expiry: (short: String, full: String)?
    var placeholderSymbol = "photo"
    /// Crop a tall capture to its top and fade it out, as `CaptureLibraryThumbnail(showsTopOfTall:)` does.
    var showsTopOfTall = false
}

nonisolated struct LibraryNativeCardRun: Equatable {
    let text: String
    let marked: Bool
}

final class LibraryCaptureCardView: NSView {
    override var isFlipped: Bool { true }

    // MARK: Inputs

    private(set) var style: LibraryNativeCardStyle
    private(set) var content: LibraryNativeCardContent?
    var isSelected = false { didSet { if isSelected != oldValue { applyDepth(animated: true, selectionChanged: true) } } }
    var isPressed = false { didSet { if isPressed != oldValue { applyDepth(animated: true) } } }
    private(set) var isHovering = false
    /// The decoded thumbnail; nil shows the placeholder.
    var thumbnail: CGImage? { didSet { if thumbnail !== oldValue { updatePictureContents() } } }
    var onSave: (() -> Void)?
    var onCloud: (() -> Void)?
    /// When the thumbnail size this card needs changes: a new card width, or a screen with another scale.
    var onThumbnailSizeChange: (() -> Void)?
    var announce: (String) -> Void = { message in
        NSAccessibility.post(element: NSApp as Any, notification: .announcementRequested,
                             userInfo: [.announcement: message, .priority: NSAccessibilityPriorityLevel.high.rawValue])
    }

    /// VoiceOver's press: selects the card.
    var accessibilityPress: (() -> Bool)?
    override func accessibilityPerformPress() -> Bool { accessibilityPress?() ?? false }

    /// A view at the right of the title row, such as a recording's Agent Prompt circle.
    var titleAccessory: NSView? {
        didSet {
            guard titleAccessory !== oldValue else { return }
            oldValue?.removeFromSuperview()
            if let titleAccessory { liftView.addSubview(titleAccessory, positioned: .below, relativeTo: overlayView) }
            needsLayout = true
        }
    }
    /// Shown in the title's place while the capture is being renamed.
    var renameField: NSView? {
        didSet {
            guard renameField !== oldValue else { return }
            oldValue?.removeFromSuperview()
            if let renameField { liftView.addSubview(renameField, positioned: .below, relativeTo: overlayView) }
            titleField.isHidden = renameField != nil
            needsLayout = true
        }
    }

    // MARK: Thumbnail memory

    /// Counts this card's thumbnail in `CaptureThumbnailMemory`'s room while it is configured and in a window.
    let thumbnailMemory: CaptureThumbnailMemory
    private(set) var shownThumbnail: CaptureThumbnailMemory.Shown?
    private var lastBucket: Int?

    // MARK: Views and layers

    private let liftView = LibraryCardLayerView()
    private var effectView: NSVisualEffectView?
    /// The shadows, the face and the picture, as layers of one view: each view is about 2 KB more.
    private let faceView = LibraryCardLayerView()
    private let shadowLayer = CALayer(), pictureLayer = CALayer()
    private let overlayView = LibraryCardLayerView()
    private let titleField = LibraryCardLabel()
    private let detailField = LibraryCardLabel()
    private let starButton = LibraryCardIconButton(diameter: 22)
    private let cloudButton = LibraryCardIconButton(diameter: 24)
    private var pillViews: [LibraryCardPillView] = []

    private let keyShadow = CALayer(), contactShadow = CALayer()
    private let shadowMask = CAShapeLayer()
    private let lowerLip = CALayer(), upperLip = CALayer()
    private let face = CAGradientLayer()
    private let gloss = CAShapeLayer()
    private let frostTint = CALayer()
    private let iconLayer = CALayer(), draftLayer = CALayer()

    private let pictureClip = CALayer()
    private let placeholderGround = CALayer()
    private let placeholderLayer = CALayer()
    private var placeholderKey: String?
    private let imageLayer = CALayer()
    private let tallFade = CAGradientLayer()
    /// Classic's well shadows, bevel, wash and hairline, made only for a card that draws them.
    private var stockPicture: LibraryCardStockPicture?

    /// Chip's grain, made only for a card that draws it.
    private var paper: LibraryCardPaper?
    private let pictureEdge = CALayer()
    private let edgeRing = CALayer()
    private let selectedEdge = CALayer()

    private var geometry: LibraryNativeCardGeometry?
    private var depth = LibraryCardDepth.resting
    private var trackingArea: NSTrackingArea?
    private var cloudFeedback = 0

    init(style: LibraryNativeCardStyle, memory: CaptureThumbnailMemory) {
        self.style = style
        thumbnailMemory = memory
        super.init(frame: .zero)
        wantsLayer = true
        clipsToBounds = false
        layerContentsRedrawPolicy = .never
        build()
    }

    required init?(coder: NSCoder) { nil }

    // MARK: Building

    private func build() {
        liftView.frame = bounds
        liftView.autoresizingMask = [.width, .height]
        liftView.passesHits = true
        addSubview(liftView)
        liftView.addSubview(faceView)
        for field in [titleField, detailField] { liftView.addSubview(field) }
        liftView.addSubview(cloudButton)
        liftView.addSubview(starButton)
        liftView.addSubview(overlayView)

        faceView.layer!.addSublayer(shadowLayer)
        shadowLayer.addSublayer(keyShadow)
        shadowLayer.addSublayer(contactShadow)
        for shadow in [keyShadow, contactShadow] {
            shadow.shadowColor = .black
            shadow.masksToBounds = false
        }
        shadowMask.fillRule = .evenOdd
        shadowMask.fillColor = .black

        for layer in [lowerLip, upperLip, face, frostTint] { faceView.layer!.addSublayer(layer) }
        face.addSublayer(gloss)
        face.masksToBounds = true
        face.startPoint = CGPoint(x: 0.5, y: 0)
        face.endPoint = CGPoint(x: 0.5, y: 1)
        gloss.fillRule = .evenOdd
        faceView.layer!.addSublayer(pictureLayer)
        faceView.layer!.addSublayer(iconLayer)
        faceView.layer!.addSublayer(draftLayer)
        for layer in [iconLayer, draftLayer, placeholderLayer] { layer.contentsGravity = .resize }
        placeholderLayer.name = "placeholder"

        pictureLayer.addSublayer(pictureClip)
        pictureClip.masksToBounds = true
        for layer in [placeholderGround, placeholderLayer, imageLayer] { pictureClip.addSublayer(layer) }
        imageLayer.contentsGravity = .resize
        tallFade.colors = [NSColor.black.cgColor, NSColor.black.cgColor, NSColor.clear.cgColor]
        overlayView.layer!.addSublayer(pictureEdge)
        overlayView.layer!.addSublayer(edgeRing)
        overlayView.layer!.addSublayer(selectedEdge)
        selectedEdge.opacity = 0

        titleField.font = .systemFont(ofSize: 13, weight: .medium)
        titleField.textColor = .labelColor
        detailField.font = .systemFont(ofSize: 11)
        detailField.textColor = .secondaryLabelColor
        starButton.onPress = { [weak self] in self?.onSave?() }
        starButton.onHoverChange = { [weak self] _ in self?.updateStar() }
        cloudButton.onPress = { [weak self] in self?.cloudPressed() }
        cloudButton.drawsMarkGround = true

        // The card is one accessibility element (the item's); its parts are drawn, not separate controls.
        for view in [liftView, faceView, overlayView, titleField, detailField, starButton, cloudButton] {
            view.setAccessibilityElement(false)
        }
        updateScale()
    }

    // MARK: Configuring

    /// Shows `content` drawn in `style`. A new content is a new capture or a changed one; the thumbnail stays until the
    /// caller replaces it, so an in-place update doesn't blank the picture.
    func configure(_ content: LibraryNativeCardContent, style: LibraryNativeCardStyle, size: CGSize? = nil) {
        let restyled = style != self.style
        self.style = style
        self.content = content
        if let size, bounds.size == .zero { setFrameSize(size) }
        if restyled { geometry = nil }
        needsLayout = true
        layoutSubtreeIfNeeded()
        if !restyled || geometry == nil {
            if restyled { applyStyle() }
            applyContent()
            layoutCaption()
            layoutPills()
            updateShownThumbnail()
        }
    }

    func restyle(_ style: LibraryNativeCardStyle) {
        guard style != self.style else { return }
        self.style = style
        geometry = nil
        needsLayout = true
        layoutSubtreeIfNeeded()
        if geometry == nil {
            applyStyle()
            applyContent()
            layoutCaption()
            layoutPills()
        }
    }

    /// Back to an empty card, for reuse: nothing of the last capture stays, and its thumbnail stops counting.
    func resetForReuse() {
        content = nil
        thumbnail = nil
        placeholderKey = nil
        placeholderLayer.contents = nil
        isHovering = false
        isPressed = false
        isSelected = false
        titleAccessory = nil
        renameField = nil
        cloudFeedback += 1
        starButton.reset()
        cloudButton.reset()
        onSave = nil
        onCloud = nil
        removeAllAnimations()
        applyDepth(animated: false, selectionChanged: true)
        applyContent()
        updateShownThumbnail()
    }

    /// The title's drawn text, in this view's coordinates: clicking it renames.
    var titleFrame: CGRect {
        guard content != nil, !titleField.isHidden else { return .zero }
        return titleField.frame.insetBy(dx: LibraryCardLabel.padding, dy: 0)
    }

    // MARK: Layout

    override func setFrameSize(_ newSize: NSSize) {
        let changed = newSize != frame.size
        super.setFrameSize(newSize)
        if changed { needsLayout = true }
    }

    override func layout() {
        super.layout()
        guard bounds.width > 1, bounds.height > 1 else { return }
        liftView.frame = bounds
        let new = LibraryNativeCardGeometry(size: bounds.size, card: style.card)
        if new != geometry {
            geometry = new
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            layoutSurface(new)
            layoutPicture(new)
            layoutOverlay(new)
            applyStyle()
            applyDepth(animated: false)
            CATransaction.commit()
            // Width decides the date's form and which pills show.
            if content != nil { applyContent() }
            updateShownThumbnail()
        }
        layoutCaption()
        layoutPills()
    }

    private func layoutSurface(_ g: LibraryNativeCardGeometry) {
        let rect = CGRect(origin: .zero, size: g.size)
        for view in [faceView, overlayView] { view.frame = rect }
        shadowLayer.frame = rect
        effectView?.frame = rect
        for shadow in [keyShadow, contactShadow] { shadow.frame = rect }
        // The frost's shadows show only outside the card.
        shadowMask.frame = rect
        let outside = CGMutablePath()
        outside.addRect(rect.insetBy(dx: -64, dy: -64))
        outside.addPath(Self.roundedPath(rect, radius: g.cornerRadius))
        shadowMask.path = outside
        for layer in [lowerLip, upperLip, frostTint] {
            layer.frame = rect
            layer.cornerRadius = g.cornerRadius
            layer.cornerCurve = .circular
        }
        face.frame = rect
        face.cornerRadius = g.cornerRadius
        face.cornerCurve = .circular
        // The gloss: the face's top edge, where the face's outline and the same outline a point lower don't meet.
        gloss.frame = rect
        let glossPath = CGMutablePath()
        glossPath.addPath(Self.roundedPath(rect, radius: g.cornerRadius))
        glossPath.addPath(Self.roundedPath(rect.offsetBy(dx: 0, dy: 1), radius: g.cornerRadius))
        gloss.path = glossPath
        if let effectView {
            effectView.layer?.cornerRadius = g.cornerRadius
            effectView.layer?.cornerCurve = .circular
        }
    }

    private func layoutPicture(_ g: LibraryNativeCardGeometry) {
        let local = CGRect(origin: .zero, size: g.pictureRect.size)
        pictureLayer.frame = g.pictureRect
        pictureClip.frame = local
        pictureClip.cornerRadius = g.pictureRadius
        pictureClip.cornerCurve = .circular
        placeholderGround.frame = local
        stockPicture?.layout(local, radius: g.pictureRadius)
        layoutImage()
    }

    private func layoutImage() {
        guard let g = geometry else { return }
        let size = g.pictureRect.size
        let local = CGRect(origin: .zero, size: size)
        if let symbol = Self.cgImage(placeholderLayer.contents) {
            let scale = layer?.contentsScale ?? 2
            let symbolSize = CGSize(width: CGFloat(symbol.width) / scale, height: CGFloat(symbol.height) / scale)
            placeholderLayer.frame = CGRect(x: ((size.width - symbolSize.width) / 2).rounded(), y: ((size.height - symbolSize.height) / 2).rounded(),
                                            width: symbolSize.width, height: symbolSize.height)
        }
        guard let image = thumbnail, image.width > 0, image.height > 0 else {
            imageLayer.frame = local
            imageLayer.mask = nil
            return
        }
        let width = CGFloat(image.width), height = CGFloat(image.height)
        if content?.showsTopOfTall == true {
            // Fill the well from the picture's top, then fade it out over its last 34 pt.
            let scale = max(size.width / width, size.height / height)
            let drawn = CGSize(width: width * scale, height: height * scale)
            imageLayer.frame = CGRect(x: (size.width - drawn.width) / 2, y: 0, width: drawn.width, height: drawn.height)
            tallFade.frame = CGRect(x: -imageLayer.frame.minX, y: 0, width: size.width, height: size.height)
            tallFade.locations = [0, NSNumber(value: max(0, (size.height - 34) / size.height)), 1]
            imageLayer.mask = tallFade
        } else {
            let scale = min(size.width / width, size.height / height)
            let drawn = CGSize(width: width * scale, height: height * scale)
            imageLayer.frame = CGRect(x: (size.width - drawn.width) / 2, y: (size.height - drawn.height) / 2,
                                      width: drawn.width, height: drawn.height)
            imageLayer.mask = nil
        }
    }

    private func layoutOverlay(_ g: LibraryNativeCardGeometry) {
        let rect = CGRect(origin: .zero, size: g.size)
        paper?.layout(rect, hole: g.paperHole)
        let edgeInset = max(0.5, g.pictureInset)
        pictureEdge.frame = CGRect(x: edgeInset, y: g.size.height - LibraryGridMetrics.captionHeight - 0.5,
                                   width: g.size.width - 2 * edgeInset, height: 0.5)
        for ring in [edgeRing, selectedEdge] {
            ring.frame = rect
            ring.cornerRadius = g.cornerRadius
            ring.cornerCurve = .circular
        }
    }

    private func layoutCaption() {
        guard let g = geometry else { return }
        let left = g.captionX, right = g.captionX + g.captionWidth
        // Title row, right to left: the Agent Prompt circle, the draft dot, then the title takes what's left.
        var trailing = right
        if let accessory = titleAccessory {
            let size = accessory.fittingSize
            accessory.frame = CGRect(x: trailing - size.width, y: g.captionTop + (LibraryNativeCardGeometry.titleRowHeight - size.height) / 2,
                                     width: size.width, height: size.height)
            trailing -= size.width + 4
        }
        if !draftLayer.isHidden {
            let side = draftLayer.bounds.width
            draftLayer.frame = CGRect(x: trailing - side + LibraryRaisedIconImage.padding,
                                      y: g.captionTop + (LibraryNativeCardGeometry.titleRowHeight - side) / 2, width: side, height: side)
            trailing -= side - 2 * LibraryRaisedIconImage.padding + 4
        }
        let titleSpace = max(0, trailing - left)
        titleField.frame = CGRect(x: left - LibraryCardLabel.padding, y: g.captionTop,
                                  width: min(titleField.naturalWidth, titleSpace) + 2 * LibraryCardLabel.padding,
                                  height: LibraryNativeCardGeometry.titleRowHeight)
        renameField?.frame = CGRect(x: left, y: g.captionTop, width: titleSpace, height: LibraryNativeCardGeometry.titleRowHeight)

        // Detail row: app icon, date (or the search match), the star at the right.
        let row = g.detailRowTop, rowHeight = LibraryNativeCardGeometry.detailRowHeight
        var leading = left
        if !iconLayer.isHidden {
            let side = iconLayer.bounds.width
            iconLayer.frame = CGRect(x: leading - LibraryRaisedIconImage.padding, y: row + (rowHeight - side) / 2, width: side, height: side)
            leading += 13 + 4
        }
        starButton.frame = CGRect(x: right - 22, y: row, width: 22, height: 22)
        let detailSpace = max(0, starButton.frame.minX - 4 - leading)
        detailField.frame = CGRect(x: leading - LibraryCardLabel.padding, y: row + (rowHeight - 14) / 2,
                                   width: min(detailField.naturalWidth, detailSpace) + 2 * LibraryCardLabel.padding, height: 14)
    }

    private func layoutPills() {
        guard let g = geometry else { return }
        let picture = g.pictureRect
        cloudButton.frame = CGRect(x: picture.maxX - 6 - 24, y: picture.minY + 6, width: 24, height: 24)
        for corner in LibraryCardPillView.Corner.allCases {
            let pills = pillViews.filter { $0.corner == corner }
            guard !pills.isEmpty else { continue }
            let height = pills.map(\.frame.height).max() ?? 0
            let width = pills.map(\.frame.width).reduce(0, +) + CGFloat(pills.count - 1) * 3
            var x = corner.isLeading ? picture.minX + 6 : picture.maxX - 6 - width
            let y = corner.isTop ? picture.minY + 6 : picture.maxY - 6 - height
            for pill in pills {
                pill.frame.origin = CGPoint(x: x, y: y + (height - pill.frame.height) / 2)
                x += pill.frame.width + 3
            }
        }
    }

    // MARK: Style

    private func applyStyle() {
        guard geometry != nil else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        let card = style.card
        effectiveAppearance.performAsCurrentDrawingAppearance {
            shadowLayer.mask = style.masksShadowsOutside ? shadowMask : nil
            let faceColors = card.face.map(\.nsColor.cgColor)
            var stock: AppTheme.Stock?
            var frost: AppTheme.Frost?
            switch style.surface {
            case .stock(let value): stock = value
            case .frost(let value): frost = value
            case .flat, .opaqueFrost: break
            }
            lowerLip.isHidden = stock == nil
            upperLip.isHidden = stock == nil
            gloss.isHidden = stock == nil
            lowerLip.backgroundColor = stock?.lowerLip.nsColor.cgColor
            upperLip.backgroundColor = stock?.upperLip.nsColor.cgColor
            gloss.fillColor = stock?.gloss.nsColor.cgColor
            face.isHidden = frost != nil
            face.colors = faceColors
            frostTint.isHidden = frost == nil
            frostTint.backgroundColor = frost?.tint.nsColor.cgColor
            frostTint.borderColor = frost?.rim.nsColor.cgColor
            frostTint.borderWidth = frost == nil ? 0 : 0.5
            setEffect(frost)

            let well = card.well.nsColor.cgColor
            pictureClip.backgroundColor = well
            placeholderGround.backgroundColor = NSColor.quaternaryLabelColor.withAlphaComponent(0.25).cgColor
            let isStock = stock != nil, dark = style.dark
            if isStock, let g = geometry {
                let picture = stockPicture ?? {
                    let made = LibraryCardStockPicture(in: pictureLayer, above: pictureClip, scale: scale)
                    stockPicture = made
                    return made
                }()
                picture.layout(CGRect(origin: .zero, size: g.pictureRect.size), radius: g.pictureRadius)
                picture.apply(well: card.well.nsColor.cgColor, dark: dark)
            } else if let stockPicture {
                stockPicture.remove()
                self.stockPicture = nil
            }

            if style.paperOpacity > 0, let tile = Self.paperTileImage, let g = geometry {
                let made = paper ?? {
                    let made = LibraryCardPaper(in: overlayView.layer!, tile: tile)
                    paper = made
                    return made
                }()
                made.layout(CGRect(origin: .zero, size: g.size), hole: g.paperHole)
                made.layer.opacity = Float(style.paperOpacity)
            } else if let paper {
                paper.layer.removeFromSuperlayer()
                self.paper = nil
            }
            pictureEdge.isHidden = card.pictureEdge == nil
            pictureEdge.backgroundColor = card.pictureEdge?.nsColor.cgColor
            selectedEdge.isHidden = !style.showsSelectedLightEdge
            selectedEdge.borderColor = style.selectedLightEdge.cgColor
            selectedEdge.borderWidth = 1
        }
        updatePictureContents()
        updateEdgeRing(animated: false)
        layoutImage()
    }

    private func setEffect(_ frost: AppTheme.Frost?) {
        guard let frost else {
            effectView?.removeFromSuperview()
            effectView = nil
            return
        }
        let view = effectView ?? {
            let view = LibraryCardEffectView()
            view.blendingMode = .withinWindow
            view.state = .active
            view.wantsLayer = true
            view.layer?.masksToBounds = true
            view.setAccessibilityElement(false)
            // Under the face's layers; the frost's shadows show only outside it, so none falls on the material.
            liftView.addSubview(view, positioned: .below, relativeTo: faceView)
            effectView = view
            return view
        }()
        view.material = Self.material(frost.material)
        if let g = geometry {
            view.frame = CGRect(origin: .zero, size: g.size)
            view.layer?.cornerRadius = g.cornerRadius
            view.layer?.cornerCurve = .circular
        }
    }

    /// SwiftUI's standard materials, thinnest to thickest, among AppKit's.
    static func material(_ material: AppTheme.FrostMaterial) -> NSVisualEffectView.Material {
        switch material {
        case .ultraThin: .hudWindow
        case .thin: .headerView
        case .regular: .popover
        case .thick: .sheet
        }
    }

    private func updateEdgeRing(animated: Bool) {
        guard let edge = style.edge(hovering: isHovering, selected: isSelected) else {
            edgeRing.isHidden = true
            return
        }
        edgeRing.isHidden = false
        effectiveAppearance.performAsCurrentDrawingAppearance { edgeRing.borderColor = edge.color.cgColor }
        let spring = animated ? depth.springs(reduceMotion: style.reduceMotion) : nil
        animate(edgeRing, "borderWidth", to: edge.width, spring: spring)
    }

    // MARK: Depth

    private func applyDepth(animated: Bool, selectionChanged: Bool = false) {
        let new = LibraryCardDepth(hovering: isHovering, pressed: isPressed, deleting: false, selected: isSelected)
        depth = new
        guard let g = geometry else { return }
        let spring = animated ? new.springs(reduceMotion: style.reduceMotion) : nil
        let card = style.card
        for (layer, spec) in [(keyShadow, new.key), (contactShadow, new.contact)] {
            let shadow = LibraryNativeCardShadow(spec, depth: new, card: card)
            let rect = CGRect(origin: .zero, size: g.size).insetBy(dx: shadow.inset, dy: shadow.inset)
            layer.shadowPath = Self.roundedPath(rect, radius: max(0, g.cornerRadius - shadow.inset))
            animate(layer, "shadowOpacity", to: CGFloat(shadow.opacity), spring: spring)
            animate(layer, "shadowRadius", to: shadow.radius, spring: spring)
            animate(layer, offsetY: shadow.offsetY, spring: spring)
        }
        animate(lowerLip, "transform.translation.y", to: new.lowerLip, spring: spring)
        animate(lowerLip, "opacity", to: new.lowerLipOpacity, spring: spring)
        animate(upperLip, "transform.translation.y", to: 1, spring: spring)
        animate(upperLip, "opacity", to: new.upperLipOpacity, spring: spring)
        // Every recipe rises and sinks; Reduce Motion keeps the face still and changes the shadows at once.
        animate(liftView.layer!, "sublayerTransform.translation.y", to: style.reduceMotion ? 0 : new.lift, spring: spring)
        updateEdgeRing(animated: animated)
        if selectionChanged || !animated {
            // Its own trigger: AppKit selects on mouse-down, while the depth still reads pressed.
            let quick = animated && !style.reduceMotion ? LibraryCardSpring.morphQuick : nil
            animate(selectedEdge, "opacity", to: isSelected ? 1 : 0, spring: quick.map { [$0] })
        }
    }

    /// Sets `keyPath` to `value` and, given a spring, glides there from where the layer is now. The glide is additive, so
    /// a new state caught mid-glide (a release during a press) keeps the old one's motion instead of jumping.
    private func animate(_ layer: CALayer, _ keyPath: String, to value: CGFloat, spring: [LibraryCardSpring]?) {
        let old = (layer.value(forKeyPath: keyPath) as? NSNumber).map { CGFloat($0.doubleValue) } ?? value
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.setValue(value, forKeyPath: keyPath)
        CATransaction.commit()
        guard let spring = spring?.first, old != value else { return }
        let animation = CASpringAnimation(perceptualDuration: spring.duration, bounce: spring.bounce)
        animation.keyPath = keyPath
        animation.isAdditive = true
        animation.fromValue = old - value
        animation.toValue = 0
        animation.duration = animation.settlingDuration
        animation.fillMode = .both
        layer.add(animation, forKey: nil)
    }

    private func animate(_ layer: CALayer, offsetY: CGFloat, spring: [LibraryCardSpring]?) {
        let old = layer.shadowOffset.height
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.shadowOffset = CGSize(width: 0, height: offsetY)
        CATransaction.commit()
        guard let spring = spring?.first, old != offsetY else { return }
        let animation = CASpringAnimation(perceptualDuration: spring.duration, bounce: spring.bounce)
        animation.keyPath = "shadowOffset"
        animation.isAdditive = true
        animation.fromValue = NSValue(size: CGSize(width: 0, height: old - offsetY))
        animation.toValue = NSValue(size: .zero)
        animation.duration = animation.settlingDuration
        animation.fillMode = .both
        layer.add(animation, forKey: nil)
    }

    private func removeAllAnimations() {
        for layer in [keyShadow, contactShadow, lowerLip, upperLip, edgeRing, selectedEdge, liftView.layer!] {
            layer.removeAllAnimations()
        }
    }

    // MARK: Content

    private func applyContent() {
        guard let content else {
            titleField.stringValue = ""
            detailField.stringValue = ""
            iconLayer.isHidden = true
            draftLayer.isHidden = true
            cloudButton.isHidden = true
            starButton.isHidden = true
            setPills([])
            updatePictureContents()
            return
        }
        let g = geometry ?? LibraryNativeCardGeometry(size: bounds.size, card: style.card)
        titleField.setText(content.title)
        switch content.caption {
        case .date(let full, let short):
            detailField.setText(g.showsFullDate ? full : short)
        case .searchHit(let runs):
            let text = NSMutableAttributedString()
            for run in runs {
                var attributes: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 11, weight: run.marked ? .bold : .regular),
                                                                  .foregroundColor: NSColor.secondaryLabelColor]
                if run.marked { attributes[.underlineStyle] = NSUnderlineStyle.single.rawValue }
                text.append(NSAttributedString(string: run.text, attributes: attributes))
            }
            detailField.setText(text)
        }
        let appearance = effectiveAppearance, scale = scale, dark = style.dark
        if let icon = content.sourceIcon {
            iconLayer.isHidden = false
            let image = LibraryRaisedIconImage.image(icon, key: "app|" + content.sourceIconKey, size: 13, ringed: content.sourceIconRinged,
                                                dark: dark, appearance: appearance, scale: scale)
            iconLayer.contents = image
            iconLayer.bounds.size = CGSize(width: 13 + 2 * LibraryRaisedIconImage.padding, height: 13 + 2 * LibraryRaisedIconImage.padding)
        } else {
            iconLayer.isHidden = true
            iconLayer.contents = nil
        }
        draftLayer.isHidden = !content.hasDraft
        if content.hasDraft, let dot = LibraryCardSymbols.symbol("circle.fill", pointSize: 6, weight: .regular, tint: .systemOrange) {
            draftLayer.contents = LibraryRaisedIconImage.image(dot, key: "draft", size: nil, ringed: false, dark: dark,
                                                          appearance: appearance, scale: scale)
            draftLayer.bounds.size = CGSize(width: dot.size.width + 2 * LibraryRaisedIconImage.padding,
                                            height: dot.size.width + 2 * LibraryRaisedIconImage.padding)
        }
        starButton.isHidden = false
        starButton.isEnabled = content.saveEnabled
        starButton.toolTip = LibrarySaveStar.title(isSaved: content.isSaved)
        updateStar()
        updateCloud()
        setPills(LibraryCardPillView.pills(for: content, geometry: g, marks: style.theme.marks))
        updatePictureContents()
    }

    private func updatePictureContents() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        imageLayer.contents = thumbnail
        imageLayer.isHidden = thumbnail == nil
        placeholderLayer.isHidden = thumbnail != nil || content == nil
        if let content, thumbnail == nil {
            let key = "\(content.placeholderSymbol)|\(scale)|\(effectiveAppearance.name.rawValue)"
            if placeholderKey != key || placeholderLayer.contents == nil {
                placeholderKey = key
                placeholderLayer.contents = LibraryCardSymbols.placeholder(content.placeholderSymbol, appearance: effectiveAppearance, scale: scale)
            }
        } else if content == nil {
            placeholderKey = nil
            placeholderLayer.contents = nil
        }
        layoutImage()
        CATransaction.commit()
    }

    private func updateStar() {
        guard let content else { return }
        let hovering = starButton.isHovering && starButton.isEnabled
        let tint: NSColor = content.isSaved ? .systemYellow : hovering ? .labelColor : .secondaryLabelColor
        let name = LibrarySaveStar.symbol(isSaved: content.isSaved)
        guard let symbol = LibraryCardSymbols.symbol(name, pointSize: 11, weight: hovering ? .semibold : .regular, tint: tint) else { return }
        starButton.setImage(LibraryRaisedIconImage.image(symbol, key: "star|\(name)|\(hovering)", size: nil, ringed: false, dark: style.dark,
                                                    appearance: effectiveAppearance, scale: scale),
                            size: CGSize(width: symbol.size.width + 2 * LibraryRaisedIconImage.padding,
                                         height: symbol.size.height + 2 * LibraryRaisedIconImage.padding))
    }

    private func updateCloud() {
        guard let content, let cloud = content.cloud, cloud != .received else {
            cloudButton.isHidden = true
            return
        }
        let shared = cloud == .shared
        let copied = cloudButton.showsFeedback
        let marks = style.theme.marks
        cloudButton.isHidden = false
        cloudButton.isEnabled = content.cloudEnabled
        cloudButton.marks = marks
        cloudButton.toolTip = copied ? ActionFeedbackText.linkCopied : shared ? "Shared to the cloud. Click to copy its link." : "Share to Cloud"
        let name = copied ? "checkmark" : shared ? "checkmark.icloud.fill" : "icloud.and.arrow.up"
        let tint = shared ? LibraryCardSymbols.markGreen : marks.idle.nsColor
        guard let symbol = LibraryCardSymbols.symbol(name, pointSize: 11, weight: .semibold, tint: tint) else { return }
        let appearance = NSAppearance(named: marks.isDark ? .darkAqua : .aqua) ?? effectiveAppearance
        cloudButton.setImage(LibraryCardSymbols.rasterize(symbol, key: "cloud|\(name)|\(marks.idle)", appearance: appearance, scale: scale),
                             size: symbol.size)
    }

    private func cloudPressed() {
        guard let content else { return }
        onCloud?()
        guard content.cloud == .shared else { return }
        cloudFeedback += 1
        let current = cloudFeedback
        cloudButton.showsFeedback = true
        announce(ActionFeedbackText.linkCopied)
        updateCloud()
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
            guard let self, cloudFeedback == current else { return }
            cloudButton.showsFeedback = false
            updateCloud()
        }
    }

    private func setPills(_ pills: [LibraryCardPillView.Pill]) {
        let marks = style.theme.marks
        if pillViews.map(\.pill) == pills {
            for view in pillViews where view.marks != marks { view.restyle(marks: marks) }
            return
        }
        pillViews.forEach { $0.removeFromSuperview() }
        pillViews = pills.map { LibraryCardPillView(pill: $0, marks: marks) }
        for view in pillViews { liftView.addSubview(view, positioned: .below, relativeTo: cloudButton) }
    }

    // MARK: Hover, window, scale

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingArea { removeTrackingArea(trackingArea) }
        let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeInActiveApp, .inVisibleRect], owner: self)
        addTrackingArea(area)
        trackingArea = area
    }

    override func mouseEntered(with event: NSEvent) { setHovering(true) }
    override func mouseExited(with event: NSEvent) { setHovering(false) }

    func setHovering(_ hovering: Bool) {
        guard hovering != isHovering else { return }
        isHovering = hovering && content != nil
        applyDepth(animated: true)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil { setHovering(false) }
        updateScale()
        updateShownThumbnail()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        updateScale()
        applyContent()
        updateShownThumbnail()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyStyle()
        applyContent()
    }

    private var scale: CGFloat { window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2 }

    private func updateScale() {
        let scale = scale
        for layer in [gloss, shadowMask, face, tallFade, iconLayer, draftLayer, placeholderLayer, imageLayer] as [CALayer] {
            layer.contentsScale = scale
        }
        stockPicture?.setScale(scale)
    }

    /// The thumbnail size the picture needs at its size and its screen's scale; nil before the card has a size.
    var thumbnailBucket: Int? {
        geometry.map { CaptureThumbnailMemory.bucket(for: max($0.pictureRect.width, $0.pictureRect.height) * scale) }
    }

    /// Counts this card's thumbnail while it shows a capture in a window, at the size its picture needs there.
    private func updateShownThumbnail() {
        let bucket = thumbnailBucket
        if bucket != lastBucket {
            lastBucket = bucket
            if bucket != nil, content != nil { onThumbnailSizeChange?() }
        }
        guard content != nil, window != nil, let bucket else {
            shownThumbnail = nil
            return
        }
        if shownThumbnail?.bucket != bucket { shownThumbnail = thumbnailMemory.show(bucket: bucket) }
    }

    // MARK: Drag image

    /// The card as it looks now, for a drag: its layers rendered, since `cacheDisplay` would miss them.
    func snapshot() -> NSImage {
        let scale = scale
        let size = bounds.size
        let width = Int(size.width * scale), height = Int(size.height * scale)
        guard width > 0, height > 0, let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                                             space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                                             bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
        else { return NSImage(size: size) }
        context.translateBy(x: 0, y: CGFloat(height))
        context.scaleBy(x: scale, y: -scale)
        layer?.render(in: context)
        guard let image = context.makeImage() else { return NSImage(size: size) }
        return NSImage(cgImage: image, size: size)
    }

    // MARK: Helpers

    static func cgImage(_ contents: Any?) -> CGImage? {
        guard let contents, CFGetTypeID(contents as CFTypeRef) == CGImage.typeID else { return nil }
        return (contents as! CGImage)
    }

    static func roundedPath(_ rect: CGRect, radius: CGFloat) -> CGPath {
        let corner = max(0, min(radius, rect.width / 2, rect.height / 2))
        return CGPath(roundedRect: rect, cornerWidth: corner, cornerHeight: corner, transform: nil)
    }

    static var paperTileImage: CGImage? = Bundle.main.url(forResource: "PaperGrain", withExtension: "png")
        .flatMap { CGImageSourceCreateWithURL($0 as CFURL, nil) }
        .flatMap { CGImageSourceCreateImageAtIndex($0, 0, nil) }

    // MARK: Test hooks

    var hasEffectView: Bool { effectView != nil }
    var pillCount: Int { pillViews.count }
    var liftOffset: CGFloat { (liftView.layer?.value(forKeyPath: "sublayerTransform.translation.y") as? NSNumber).map { CGFloat($0.doubleValue) } ?? 0 }
    var showsPaper: Bool { paper != nil }
    var paperFrame: CGRect { paper?.layer.frame ?? .zero }
    var showsStockPicture: Bool { stockPicture != nil }
    var edgeRingWidth: CGFloat? { edgeRing.isHidden ? nil : edgeRing.borderWidth }
    var showsPlaceholder: Bool { !placeholderLayer.isHidden }
    var displayedThumbnail: CGImage? { imageLayer.isHidden ? nil : Self.cgImage(imageLayer.contents) }
    var showsLips: Bool { !lowerLip.isHidden }
    var keyShadowOpacity: Float { keyShadow.shadowOpacity }
    var titleText: String { titleField.stringValue }
    /// Whether the paper grain covers `point`, in the card's coordinates.
    func paperCovers(_ point: CGPoint) -> Bool {
        paper?.mask.path?.contains(point, using: .evenOdd) ?? false
    }
    var detailText: String { detailField.stringValue }
}

/// Classic's picture well: two shadows under it, and over the capture a bevel, a wash and a hairline.
final class LibraryCardStockPicture {
    private let wells = [CALayer(), CALayer()]
    private let bevel = CAGradientLayer()
    private let bevelRing = CAShapeLayer()
    private let wash = CAGradientLayer()
    private let hairline = CALayer()

    init(in picture: CALayer, above clip: CALayer, scale: CGFloat) {
        for well in wells.reversed() { picture.insertSublayer(well, at: 0) }
        picture.insertSublayer(bevel, above: clip)
        picture.insertSublayer(wash, above: bevel)
        picture.insertSublayer(hairline, above: wash)
        bevel.mask = bevelRing
        for gradient in [bevel, wash] {
            gradient.startPoint = CGPoint(x: 0.5, y: 0)
            gradient.endPoint = CGPoint(x: 0.5, y: 1)
        }
        bevelRing.fillColor = nil
        bevelRing.strokeColor = .black
        bevelRing.lineWidth = 1.5
        wash.masksToBounds = true
        bevel.locations = [0, 0.06, 0.94, 1]
        hairline.borderWidth = 0.5
        setScale(scale)
    }

    func setScale(_ scale: CGFloat) {
        for layer in [bevel, bevelRing, wash] as [CALayer] { layer.contentsScale = scale }
    }

    func layout(_ local: CGRect, radius: CGFloat) {
        for layer in wells + [wash, hairline] {
            layer.frame = local
            layer.cornerRadius = radius
            layer.cornerCurve = .circular
        }
        bevel.frame = local
        bevelRing.frame = local
        bevelRing.path = LibraryCaptureCardView.roundedPath(local.insetBy(dx: 0.75, dy: 0.75), radius: max(0, radius - 0.75))
        // Limit the wash to its reach on the 220 pt reference card as the picture grows.
        let reach = 0.16 * min(1, 143 / max(1, local.height))
        wash.colors = [NSColor.white.withAlphaComponent(0.22).cgColor, NSColor.white.withAlphaComponent(0).cgColor,
                       NSColor.black.withAlphaComponent(0).cgColor, NSColor.black.withAlphaComponent(0.12).cgColor]
        wash.locations = [0, NSNumber(value: reach), NSNumber(value: 1 - reach), 1]
    }

    /// Call inside the card's drawing appearance.
    func apply(well: CGColor, dark: Bool) {
        for (index, layer) in wells.enumerated() {
            layer.backgroundColor = well
            layer.shadowColor = .black
            let swiftUIRadius: CGFloat = index == 0 ? 3 : 0.75
            let alpha = index == 0 ? (dark ? 0.40 : 0.12) : (dark ? 0.55 : 0.20)
            layer.shadowOpacity = LibraryNativeShadow.opacity(alpha, swiftUIRadius: swiftUIRadius)
            layer.shadowRadius = LibraryNativeShadow.radius(swiftUIRadius)
            layer.shadowOffset = CGSize(width: 0, height: index == 0 ? 3 : 1)
        }
        bevel.colors = [NSColor.white.withAlphaComponent(dark ? 0.35 : 0.75).cgColor,
                        NSColor.white.withAlphaComponent(dark ? 0.12 : 0.25).cgColor,
                        NSColor.black.withAlphaComponent(dark ? 0.25 : 0.10).cgColor,
                        NSColor.black.withAlphaComponent(dark ? 0.45 : 0.22).cgColor]
        hairline.borderColor = (dark ? NSColor.white.withAlphaComponent(0.10) : NSColor.black.withAlphaComponent(0.20)).cgColor
    }

    func remove() {
        for layer in wells + [bevel, wash, hairline] { layer.removeFromSuperlayer() }
    }
}

/// Chip's paper grain: one tile repeated over the card, cut away over the picture.
final class LibraryCardPaper {
    let layer = CALayer()
    let mask = CAShapeLayer()
    private let tiles = CAReplicatorLayer(), rows = CAReplicatorLayer()
    private let tile = CALayer()

    init(in overlay: CALayer, tile image: CGImage) {
        overlay.insertSublayer(layer, at: 0)
        layer.addSublayer(rows)
        rows.addSublayer(tiles)
        tiles.addSublayer(tile)
        layer.mask = mask
        layer.masksToBounds = true
        mask.fillRule = .evenOdd
        mask.fillColor = .black
        tile.contents = image
        // 2x: one texel is half a point, as `CardPaperGrain` draws it.
        let side = CGFloat(image.width) / 2
        tile.frame = CGRect(x: 0, y: 0, width: side, height: side)
        tiles.instanceTransform = CATransform3DMakeTranslation(side, 0, 0)
        rows.instanceTransform = CATransform3DMakeTranslation(0, side, 0)
    }

    func layout(_ rect: CGRect, hole: CGRect) {
        layer.frame = rect
        mask.frame = rect
        let path = CGMutablePath()
        path.addRect(rect)
        path.addRect(hole)
        mask.path = path
        let side = tile.frame.width
        tiles.instanceCount = Int((rect.width / side).rounded(.up))
        tiles.frame = CGRect(x: 0, y: 0, width: rect.width, height: side)
        rows.instanceCount = Int((rect.height / side).rounded(.up))
        rows.frame = rect
    }
}

/// A spring in SwiftUI's terms (`Animation.spring(duration:bounce:)`), for Core Animation's `CASpringAnimation`.
nonisolated struct LibraryCardSpring: Equatable {
    let duration: Double
    let bounce: Double
    /// Motion's `morphQuick`.
    static let morphQuick = LibraryCardSpring(duration: 0.22, bounce: 0.08)
    /// A press answers at once and without overshoot.
    static let press = LibraryCardSpring(duration: 0.16, bounce: 0)
}

extension LibraryCardDepth {
    /// `arrival` as Core Animation springs; nil under Reduce Motion, which changes the shadows at once.
    nonisolated func springs(reduceMotion: Bool) -> [LibraryCardSpring]? {
        reduceMotion ? nil : [self == .pressed ? .press : .morphQuick]
    }
}

nonisolated enum ActionFeedbackText {
    static let linkCopied = "Link Copied"
}

// MARK: - Parts

/// A view made of layers only, that clicks pass through.
final class LibraryCardLayerView: NSView {
    var passesHits = false
    override var isFlipped: Bool { true }
    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        clipsToBounds = false
        layerContentsRedrawPolicy = .never
    }
    required init?(coder: NSCoder) { nil }
    override func hitTest(_ point: NSPoint) -> NSView? {
        guard passesHits else { return nil }
        let hit = super.hitTest(point)
        return hit === self ? nil : hit
    }
}

private final class LibraryCardEffectView: NSVisualEffectView {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

/// One line of a card's caption, as wide as its text so its layer holds no more pixels than the text needs. It draws
/// its string itself: an NSTextField keeps a cell and a text layout of its own, about 18 KB a label.
final class LibraryCardLabel: NSView {
    /// The inset at each side of the text, as NSTextField's.
    static let padding: CGFloat = 2
    private(set) var naturalWidth: CGFloat = 0
    var font = NSFont.systemFont(ofSize: NSFont.systemFontSize) { didSet { update() } }
    var textColor = NSColor.labelColor { didSet { needsDisplay = true } }
    private var text = NSAttributedString()
    private var showsAttributedText = false

    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    var stringValue: String {
        get { text.string }
        set { setText(newValue) }
    }

    func setText(_ string: String) {
        guard showsAttributedText || string != text.string else { return }
        showsAttributedText = false
        text = NSAttributedString(string: string)
        update()
    }

    func setText(_ attributed: NSAttributedString) {
        showsAttributedText = true
        text = attributed
        update()
    }

    private var drawn: NSAttributedString {
        let full = NSRange(location: 0, length: text.length)
        let result = NSMutableAttributedString(string: text.string, attributes: [.font: font, .foregroundColor: textColor])
        text.enumerateAttributes(in: full) { attributes, range, _ in result.addAttributes(attributes, range: range) }
        result.addAttribute(.paragraphStyle, value: Self.oneLine, range: full)
        return result
    }

    private static let oneLine: NSParagraphStyle = {
        let style = NSMutableParagraphStyle()
        style.lineBreakMode = .byTruncatingTail
        return style
    }()

    private func update() {
        naturalWidth = ceil(drawn.size().width)
        needsDisplay = true
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        guard text.length > 0 else { return }
        let rect = bounds.insetBy(dx: Self.padding, dy: 0)
        drawn.draw(with: rect, options: [.usesLineFragmentOrigin], context: nil)
    }
}

/// The card's star and cloud badge: an image on a layer, a click and a hover, no button cell.
final class LibraryCardIconButton: NSView {
    override var isFlipped: Bool { true }
    let diameter: CGFloat
    var onPress: (() -> Void)?
    var onHoverChange: ((Bool) -> Void)?
    var isEnabled = true { didSet { imageLayer.opacity = isEnabled ? 1 : 0.4 } }
    private(set) var isHovering = false
    var showsFeedback = false
    /// Draws the theme's mark ground under the image: a circle, its hairline and shadow (`cardMark`).
    var drawsMarkGround = false
    var marks: AppTheme.Marks? { didSet { if marks != oldValue { updateGround() } } }
    private let imageLayer = CALayer()
    private var trackingArea: NSTrackingArea?
    private var pressedInside = false

    init(diameter: CGFloat) {
        self.diameter = diameter
        super.init(frame: CGRect(x: 0, y: 0, width: diameter, height: diameter))
        wantsLayer = true
        clipsToBounds = false
        layer?.masksToBounds = false
        layerContentsRedrawPolicy = .never
        imageLayer.contentsGravity = .resize
        layer?.addSublayer(imageLayer)
    }
    required init?(coder: NSCoder) { nil }

    func setImage(_ image: CGImage?, size: CGSize) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        imageLayer.contents = image
        imageLayer.frame = CGRect(x: ((diameter - size.width) / 2).rounded(.down), y: ((diameter - size.height) / 2).rounded(.down),
                                  width: size.width, height: size.height)
        CATransaction.commit()
    }

    func reset() {
        isHovering = false
        showsFeedback = false
        pressedInside = false
    }

    private func updateGround() {
        guard drawsMarkGround, let marks, let layer else { return }
        layer.cornerRadius = diameter / 2
        // AppKit flips `clipsToBounds` and `layer.masksToBounds` back to `true` when `cornerRadius` is set.
        clipsToBounds = false
        layer.masksToBounds = false
        layer.backgroundColor = marks.fill.nsColor.cgColor
        layer.borderWidth = 0.5
        layer.borderColor = (marks.isDark ? NSColor.white.withAlphaComponent(0.18) : NSColor.black.withAlphaComponent(0.15)).cgColor
        layer.shadowColor = .black
        layer.shadowOpacity = LibraryNativeShadow.opacity(0.25, swiftUIRadius: 1.5)
        layer.shadowRadius = LibraryNativeShadow.radius(1.5)
        layer.shadowOffset = CGSize(width: 0, height: 1)
        layer.shadowPath = CGPath(ellipseIn: bounds, transform: nil)
    }

    override func layout() {
        super.layout()
        if drawsMarkGround { layer?.shadowPath = CGPath(ellipseIn: bounds, transform: nil) }
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard !isHidden, isEnabled, frame.contains(point) else { return nil }
        return self
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func mouseDown(with event: NSEvent) { pressedInside = isEnabled }

    override func mouseUp(with event: NSEvent) {
        defer { pressedInside = false }
        guard pressedInside, isEnabled, bounds.contains(convert(event.locationInWindow, from: nil)) else { return }
        onPress?()
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingArea { removeTrackingArea(trackingArea) }
        let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeInActiveApp, .inVisibleRect], owner: self)
        addTrackingArea(area)
        trackingArea = area
    }

    override func mouseEntered(with event: NSEvent) { setHover(true) }
    override func mouseExited(with event: NSEvent) { setHover(false) }

    private func setHover(_ hovering: Bool) {
        guard hovering != isHovering else { return }
        isHovering = hovering
        onHoverChange?(hovering)
    }
}

/// A pill on the picture (`cardPill`): a symbol and/or a few words on the theme's mark ground.
final class LibraryCardPillView: NSView {
    enum Corner: CaseIterable {
        case topLeading, bottomLeading, bottomTrailing
        var isLeading: Bool { self != .bottomTrailing }
        var isTop: Bool { self == .topLeading }
    }

    struct Pill: Equatable {
        let corner: Corner
        let symbol: String?
        var symbolTint: NSColor?
        let text: String?
        /// The whole pill's ink, such as red for a link that has expired; nil: the theme's mark ink.
        var tint: NSColor?
        var monospacedDigits = false
        let help: String
    }

    override var isFlipped: Bool { true }
    let pill: Pill
    var corner: Corner { pill.corner }
    private(set) var marks: AppTheme.Marks
    private let imageSize: CGSize?
    private let text: NSAttributedString?

    private static let font = NSFont.systemFont(ofSize: 10, weight: .medium)
    private static let digits = NSFont.monospacedDigitSystemFont(ofSize: 10, weight: .medium)

    init(pill: Pill, marks: AppTheme.Marks) {
        self.pill = pill
        self.marks = marks
        imageSize = pill.symbol.flatMap { LibraryCardSymbols.symbol($0, pointSize: 10, weight: .medium)?.size }
        text = pill.text.map { NSAttributedString(string: $0, attributes: [.font: pill.monospacedDigits ? Self.digits : Self.font]) }
        super.init(frame: .zero)
        wantsLayer = true
        clipsToBounds = false
        layer?.masksToBounds = false
        layerContentsRedrawPolicy = .onSetNeedsDisplay
        toolTip = pill.help
        setAccessibilityElement(false)
        frame.size = contentSize
        applyMarks()
    }
    required init?(coder: NSCoder) { nil }

    func restyle(marks: AppTheme.Marks) {
        guard marks != self.marks else { return }
        self.marks = marks
        applyMarks()
        needsDisplay = true
    }

    private func applyMarks() {
        appearance = NSAppearance(named: marks.isDark ? .darkAqua : .aqua)
        guard let layer else { return }
        layer.cornerRadius = frame.height / 2
        // AppKit flips `clipsToBounds` and `layer.masksToBounds` back to `true` when `cornerRadius` is set.
        clipsToBounds = false
        layer.masksToBounds = false
        layer.backgroundColor = marks.fill.nsColor.cgColor
        layer.borderWidth = 0.5
        layer.borderColor = (marks.isDark ? NSColor.white.withAlphaComponent(0.18) : NSColor.black.withAlphaComponent(0.15)).cgColor
        layer.shadowColor = .black
        layer.shadowOpacity = LibraryNativeShadow.opacity(0.25, swiftUIRadius: 1.5)
        layer.shadowRadius = LibraryNativeShadow.radius(1.5)
        layer.shadowOffset = CGSize(width: 0, height: 1)
        layer.shadowPath = CGPath(roundedRect: bounds, cornerWidth: frame.height / 2, cornerHeight: frame.height / 2, transform: nil)
    }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    /// Measured against SwiftUI's `Label` in a pill: 8 pt between symbol and text, 6 pt and 3 pt of padding.
    private var contentSize: CGSize {
        let image = imageSize ?? .zero
        let textSize = text.map { CGSize(width: ceil($0.size().width), height: 13) } ?? .zero
        let height: CGFloat
        if imageSize != nil, text != nil { height = max(13, image.height) + (image.height >= 12 ? 1 : 0) }
        else { height = max(image.height, textSize.height) }
        let spacing: CGFloat = imageSize != nil && text != nil ? 8 : 0
        let imageSize = image
        return CGSize(width: imageSize.width + spacing + textSize.width + 12, height: height + 6)
    }

    override func draw(_ dirtyRect: NSRect) {
        let ink = pill.tint ?? marks.ink.nsColor
        var x: CGFloat = 6
        if let name = pill.symbol, let image = LibraryCardSymbols.symbol(name, pointSize: 10, weight: .medium, tint: pill.tint ?? pill.symbolTint ?? ink) {
            image.draw(in: CGRect(x: x, y: ((bounds.height - image.size.height) / 2).rounded(.down), width: image.size.width, height: image.size.height))
            x += image.size.width + 8
        }
        if let text {
            let colored = NSMutableAttributedString(attributedString: text)
            colored.addAttribute(.foregroundColor, value: ink, range: NSRange(location: 0, length: colored.length))
            colored.draw(at: CGPoint(x: x, y: ((bounds.height - 13) / 2).rounded(.down)))
        }
    }

    /// The pills a capture card shows at its width, corner by corner, as `LibraryGridCard` picks them.
    static func pills(for content: LibraryNativeCardContent, geometry g: LibraryNativeCardGeometry, marks: AppTheme.Marks) -> [Pill] {
        var settings = content.marks.settings
        if !g.separatesLocks && settings.contains(.encrypted) && settings.contains(.password) {
            settings.removeAll { $0 == .password }
        }
        var result = settings.compactMap { pill($0, corner: .topLeading, content: content, geometry: g) }
        if g.showsSocial { result += content.marks.social.compactMap { pill($0, corner: .bottomLeading, content: content, geometry: g) } }
        result += content.marks.content.compactMap { pill($0, corner: .bottomTrailing, content: content, geometry: g) }
        return result
    }

    private static func pill(_ mark: LibraryCardMarks.Pill, corner: Corner, content: LibraryNativeCardContent,
                             geometry g: LibraryNativeCardGeometry) -> Pill? {
        switch mark {
        case .encrypted: return Pill(corner: corner, symbol: "lock.shield.fill", text: nil, help: "End-to-end encrypted")
        case .password: return Pill(corner: corner, symbol: "lock.fill", text: nil, help: "Password protected")
        case .expiry(let date):
            let words = content.expiry
            return Pill(corner: corner, symbol: "hourglass", text: g.showsPillText ? words?.short : nil,
                        tint: date <= .now ? .systemRed : nil, help: words?.full ?? "")
        case .comments(let n):
            return Pill(corner: corner, symbol: "bubble.left.fill", symbolTint: .systemBlue, text: n.formatted(),
                        help: n == 1 ? "1 comment" : "\(n.formatted()) comments")
        case .likes(let n):
            return Pill(corner: corner, symbol: "heart.fill", symbolTint: .systemRed, text: n.formatted(),
                        help: n == 1 ? "1 like" : "\(n.formatted()) likes")
        case .tall: return Pill(corner: corner, symbol: "rectangle.expand.vertical", text: nil, help: "A tall capture. The card shows its top.")
        case .versions(let n):
            return Pill(corner: corner, symbol: "square.stack", text: g.showsPillText ? "\(n)" : nil, help: "\(n) versions")
        case .duration(let time): return Pill(corner: corner, symbol: "play.fill", text: time, monospacedDigits: true, help: "")
        case .gallery(let n): return Pill(corner: corner, symbol: "photo.stack", text: "\(n)", help: "\(n) images")
        case .kind: return nil
        }
    }
}

/// Shared, decoded once: SF Symbols at the card's sizes, rasterized in a given appearance.
enum LibraryCardSymbols {
    /// #1E9E4A, `CardMark.green`.
    static let markGreen = NSColor(srgbRed: 0x1E / 255, green: 0x9E / 255, blue: 0x4A / 255, alpha: 1)
    private static var symbols: [String: NSImage] = [:]
    private static var placeholders: [String: CGImage] = [:]

    /// `tint` may be a dynamic colour: it resolves when the image is drawn.
    static func symbol(_ name: String, pointSize: CGFloat, weight: NSFont.Weight, tint: NSColor? = nil) -> NSImage? {
        let key = "\(name)|\(pointSize)|\(weight.rawValue)|\(tint.map { "\($0)" } ?? "")"
        if let cached = symbols[key] { return cached }
        var configuration = NSImage.SymbolConfiguration(pointSize: pointSize, weight: weight)
        if let tint { configuration = configuration.applying(NSImage.SymbolConfiguration(paletteColors: [tint])) }
        let image = NSImage(systemSymbolName: name, accessibilityDescription: nil)?.withSymbolConfiguration(configuration)
        symbols[key] = image
        return image
    }

    /// The picture's placeholder: `.title2`, tertiary ink.
    static func placeholder(_ name: String, appearance: NSAppearance, scale: CGFloat) -> CGImage? {
        let key = "\(name)|\(appearance.name.rawValue)|\(scale)"
        if let cached = placeholders[key] { return cached }
        let configuration = NSImage.SymbolConfiguration(textStyle: .title2)
            .applying(NSImage.SymbolConfiguration(paletteColors: [.tertiaryLabelColor]))
        guard let image = NSImage(systemSymbolName: name, accessibilityDescription: nil)?.withSymbolConfiguration(configuration) else { return nil }
        let raster = LibraryRaisedIconImage.render(size: image.size, scale: scale, appearance: appearance) { _, rect in image.draw(in: rect) }
        placeholders[key] = raster
        return raster
    }

    private static var rasters: [String: CGImage] = [:]

    static func rasterize(_ image: NSImage, key: String, appearance: NSAppearance, scale: CGFloat) -> CGImage? {
        let key = "\(key)|\(appearance.name.rawValue)|\(scale)"
        if let cached = rasters[key] { return cached }
        let raster = LibraryRaisedIconImage.render(size: image.size, scale: scale, appearance: appearance) { _, rect in image.draw(in: rect) }
        rasters[key] = raster
        return raster
    }
}

/// A caption icon with the picture's raised edge (`libraryRaisedIcon`): a shade under its own shape and a light edge on
/// top, and for a light app icon a hairline ring. SwiftUI stacks those as three shadows, each of what is under it;
/// nested transparency layers draw the same.
enum LibraryRaisedIconImage {
    /// Room round the icon for its shadows.
    static let padding: CGFloat = 2
    private static var cache: [String: CGImage] = [:]

    /// `key` names `icon` in the cache, which also tells the size, ring, appearance and scale apart.
    static func image(_ icon: NSImage, key: String, size: CGFloat?, ringed: Bool, dark: Bool, appearance: NSAppearance, scale: CGFloat) -> CGImage? {
        let drawn = size.map { CGSize(width: $0, height: $0) } ?? icon.size
        let key = "\(key)|\(drawn)|\(ringed)|\(dark)|\(appearance.name.rawValue)|\(scale)"
        if let cached = cache[key] { return cached }
        if cache.count > 512 { cache.removeAll() }
        let full = CGSize(width: drawn.width + 2 * padding, height: drawn.height + 2 * padding)
        let image = render(size: full, scale: scale, appearance: appearance) { context, _ in
            let rect = CGRect(x: padding, y: padding, width: drawn.width, height: drawn.height)
            // Outermost first: the light edge's shadow is of everything under it.
            func shadow(_ color: NSColor, radius: CGFloat, y: CGFloat) {
                // CG's offsets point up; SwiftUI's y points down.
                context.setShadow(offset: CGSize(width: 0, height: -y * scale), blur: LibraryNativeShadow.radius(radius) * scale, color: color.cgColor)
            }
            shadow(.white.withAlphaComponent(dark ? 0.30 : 0.85), radius: 0, y: -0.4)
            context.beginTransparencyLayer(auxiliaryInfo: nil)
            shadow(.black.withAlphaComponent(dark ? 0.85 : 0.42), radius: 0.25, y: 0.6)
            context.beginTransparencyLayer(auxiliaryInfo: nil)
            shadow(.black.withAlphaComponent(ringed ? (dark ? 0.6 : 0.45) : 0), radius: 0.35, y: 0)
            context.beginTransparencyLayer(auxiliaryInfo: nil)
            context.setShadow(offset: .zero, blur: 0, color: nil)
            icon.draw(in: rect)
            context.endTransparencyLayer()
            context.endTransparencyLayer()
            context.endTransparencyLayer()
        }
        cache[key] = image
        return image
    }

    /// Draws into a fresh `scale`x bitmap with a flipped, point-sized context in `appearance`.
    static func render(size: CGSize, scale: CGFloat, appearance: NSAppearance, draw: (CGContext, CGRect) -> Void) -> CGImage? {
        let width = Int((size.width * scale).rounded(.up)), height = Int((size.height * scale).rounded(.up))
        guard width > 0, height > 0, let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                                             space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                                             bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
        else { return nil }
        context.scaleBy(x: scale, y: scale)
        let graphics = NSGraphicsContext(cgContext: context, flipped: false)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = graphics
        appearance.performAsCurrentDrawingAppearance { draw(context, CGRect(origin: .zero, size: size)) }
        NSGraphicsContext.restoreGraphicsState()
        return context.makeImage()
    }
}

/// Hosts a small SwiftUI accessory (e.g. Agent Prompt "Copied" feedback) inside `LibraryCaptureCardView` and notifies
/// the card whenever SwiftUI changes the view's intrinsic size during layout/constraint updates.
final class LibraryIntrinsicSizeHostingView<Content: View>: NSHostingView<Content> {
    var onIntrinsicSizeChange: (() -> Void)?
    private var lastReportedIntrinsicSize: CGSize = .zero

    override func updateConstraints() {
        super.updateConstraints()
        notifyIfIntrinsicSizeChanged()
    }

    override func layout() {
        super.layout()
        notifyIfIntrinsicSizeChanged()
    }

    private func notifyIfIntrinsicSizeChanged() {
        let size = intrinsicContentSize
        guard size != lastReportedIntrinsicSize else { return }
        lastReportedIntrinsicSize = size
        onIntrinsicSizeChange?()
    }
}

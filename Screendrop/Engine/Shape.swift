import AppKit
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// The shape model, ported from the drawing-app's `Model/Shape.swift` and widened to cover the
/// tools Screendrop has that a whiteboard doesn't (redactions, the spotlight highlight, numbered
/// callouts).
///
/// Page space is the screenshot's own pixel space: y-down, origin at the image's top-left, one
/// unit per image pixel. That makes export a 1:1 draw and lets the canvas be a pure camera on top,
/// which is what gives every tool the same rotate/resize behaviour for free.
struct AnnoShapeID: Hashable, Codable {
    let raw: String
    init(_ raw: String = UUID().uuidString) { self.raw = raw }
}

// MARK: - Styles

/// Dash styles. Screendrop draws clean strokes, so `solid` is the default; the engine keeps the
/// others because arrows and geo share one stroke path.
enum DashStyle: String, CaseIterable, Codable {
    case draw
    case solid
    case dashed
    case dotted
}

/// How a geo shape's interior is painted.
enum AnnoFillStyle: String, CaseIterable, Codable {
    case none
    case solid

    var label: String { self == .none ? "Outline" : "Solid" }
}

enum GeoKind: String, CaseIterable, Codable {
    case rectangle
    case ellipse
    case triangle
    case star
}

// MARK: - Props

struct GeoProps: Codable, Equatable {
    var geo: GeoKind = .rectangle
    var w: Double = 100
    var h: Double = 100
    var swatch: AnnotationSwatch = .red
    /// Stroke width in page (image pixel) units, so resizing never changes it.
    var strokeWidth: Double = 8
    var fill: AnnoFillStyle = .none
    var dash: DashStyle = .solid
    /// Corner rounding for rectangles, in page units. Ellipses ignore it.
    var cornerRadius: Double = 0
}

struct DrawProps: Codable, Equatable {
    /// Points in the shape's local space; `z` carries pressure.
    var points: [Vec] = []
    var isComplete = false
    var isPen = false
    var isClosed = false
    /// Missing in older documents, which remain ordinary freehand strokes.
    var isHighlighter: Bool?
    var swatch: AnnotationSwatch = .red
    var strokeWidth: Double = 8
}

enum Arrowhead: String, CaseIterable, Codable {
    case none
    case arrow
    case triangle
    case square
    case dot
    case diamond
    case inverted
    case bar
}

struct ArrowProps: Codable, Equatable {
    /// Terminals in the shape's local space. When a terminal is bound to another shape, the bound
    /// position wins and this is only a fallback.
    var start = Vec(0, 0)
    var end = Vec(100, 0)
    /// How far the arrow bows out from the straight line between its terminals.
    var bend: Double = 0
    var arrowheadStart: Arrowhead = .none
    var arrowheadEnd: Arrowhead = .arrow
    var label: String? = nil
    var swatch: AnnotationSwatch = .red
    var strokeWidth: Double = 8
    var dash: DashStyle = .solid
    /// Absent in older lines and arrows; freehand highlighters keep their DrawProps.
    var isHighlighter: Bool?
}

enum TextAlign: String, CaseIterable, Codable {
    case start
    case middle
    case end

    var nsTextAlignment: NSTextAlignment {
        switch self {
        case .start: .left
        case .middle: .center
        case .end: .right
        }
    }

    init(_ alignment: NSTextAlignment) {
        switch alignment {
        case .center: self = .middle
        case .right: self = .end
        default: self = .start
        }
    }
}

/// Whether text is drawn on its own or on a filled box.
enum TextBoxStyle: String, CaseIterable, Codable {
    case plain
    /// One rounded box around the whole text block, filled with the text's swatch.
    case box
}

/// A label is sized by its handles (sd-g18y): a corner drag settles on another label's size when
/// it comes close, which is how labels are matched without a size field, and otherwise on a
/// whole point unless an edge snap has already placed the handle.
enum TextSizeSnapping {
    /// How close a dragged size has to come to another label's, as a fraction of it.
    static let tolerance = 0.06

    static func settle(_ size: Double, others: [Double], toWholePoint: Bool = true) -> (size: Double, matched: Bool) {
        if let nearest = others.min(by: { abs($0 - size) < abs($1 - size) }),
           abs(nearest - size) <= nearest * tolerance {
            return (nearest, true)
        }
        return (toWholePoint ? Swift.max(4, size.rounded()) : size, false)
    }
}

/// The size shown beside the handle while a corner drag sizes a lone label.
struct TextSizeReadout: Equatable {
    var pointSize: Double
    /// The drag settled on another label's size.
    var matchesAnotherLabel: Bool
    /// Where the pointer is, in screen points.
    var screenPoint: Vec
}

struct TextProps: Codable, Equatable, Hashable {
    var text: String = ""
    /// The text's colour, or the box's when it has one.
    var swatch: AnnotationSwatch = .red
    /// Point size in page (image pixel) units.
    var fontSize: Double = 48
    var fontFamily: AnnoFontFamily = .pro
    /// A face outside the SF families, by PostScript name (`AnnoFontFace`). Drawn instead of
    /// `fontFamily` where installed; missing means the family.
    var fontFace: String?
    var isBold = true
    var isItalic = false
    var isUnderline = false
    var align: TextAlign = .start
    /// The box's width. Meaningful only when `autoSize` is false, where text wraps into it.
    var w: Double = 16
    /// While true the box is exactly as wide as its text. Dragging a side handle turns it off,
    /// which is how text switches from growing to wrapping.
    var autoSize = true
    /// Optional so text saved before boxes existed still decodes: synthesized decoding requires
    /// every non-optional key. Missing means plain.
    var boxStyle: TextBoxStyle?
    /// A speech-bubble tail's tip (sd-cxui), in the shape's local space, so it moves, rotates and
    /// scales with the label and stays put as typing grows the box. Drawn only on a box; kept while
    /// the box is off. Missing means no tail.
    var tail: Vec?
    /// A light outline around the glyphs, so plain text reads over a busy screenshot (Fable #10).
    /// Optional so older text decodes and older builds just leave it out; missing means none.
    var halo: Bool?

    var hasBox: Bool { boxStyle == .box }
    /// A box already sets the text apart, so the halo is drawn only on plain text.
    var hasHalo: Bool { halo == true && !hasBox }
}

enum RedactionKind: String, CaseIterable, Codable {
    case blur
    case pixelate
}

struct RedactionProps: Codable, Equatable {
    var kind: RedactionKind = .blur
    var w: Double = 100
    var h: Double = 100
    /// 0...1; drives blur radius and pixel block size.
    var density: Double = 0.55
}

struct HighlightProps: Codable, Equatable {
    var w: Double = 100
    var h: Double = 100
}

struct NumberedProps: Codable, Equatable {
    var value: Int = 1
    var diameter: Double = 64
    var swatch: AnnotationSwatch = .red
    /// A short pointer's tip, from the circle's centre in diameters, so it scales with the
    /// circle. Missing means no tail.
    var tail: Vec?

    /// The furthest a tip gets from the centre, in diameters. With the rounding past it, the
    /// tail ends about 1.8 radii out: a nub, where a label's tail can be any length.
    static let tailMaxReach = 0.84
    /// Nearer the centre than this, in diameters, there is no tail: how dragging it back removes it.
    static let tailMinReach = 0.62
    /// How far the tail's outline sits outside its sharp skeleton, as a fraction of the radius:
    /// it rounds the tip.
    static let tailRounding = 0.12

    /// `point`, in the shape's local space, as a tail tip no further out than `tailMaxReach`.
    func tailTip(toward point: Vec) -> Vec {
        let offset = Vec((point.x - diameter / 2) / diameter, (point.y - diameter / 2) / diameter)
        return Self.clampedReach(offset)
    }

    private static func clampedReach(_ offset: Vec) -> Vec {
        let length = hypot(offset.x, offset.y)
        return length > tailMaxReach ? Vec.mul(offset, tailMaxReach / length) : offset
    }

    /// The tail's tip in the shape's local space, when there is a tail. Tips saved further out
    /// by older builds come in to the current reach.
    var tailPoint: Vec? {
        guard let tail, hypot(tail.x, tail.y) >= Self.tailMinReach else { return nil }
        let reach = Self.clampedReach(tail)
        return Vec(diameter / 2 + reach.x * diameter, diameter / 2 + reach.y * diameter)
    }

    /// The tail in the shape's local space: sides that curve in from a wide base inside the disc
    /// to a rounded tip.
    var tailPath: CGPath? {
        guard let tip = tailPoint, let tail else { return nil }
        let radius = diameter / 2, rounding = radius * Self.tailRounding
        let along = Vec.mul(Vec(tail.x, tail.y), 1 / hypot(tail.x, tail.y)), across = Vec(-along.y, along.x)
        let centre = Vec(radius, radius), reach = hypot(tip.x - radius, tip.y - radius)
        func point(_ a: Double, _ n: Double) -> CGPoint {
            Vec.add(centre, Vec.add(Vec.mul(along, a), Vec.mul(across, n))).cgPoint
        }
        // The base leaves the disc 30° either side of the tail's line, a rounding in from the edge
        // so the grown outline meets the circle rather than bulging past it.
        let baseRadius = radius - rounding, baseA = baseRadius * cos(.pi / 6), baseN = baseRadius * sin(.pi / 6)
        // Each side bends towards the tail's line: its control point sits a third of the way to
        // the tip, pulled in to under half its offset (mockup 05, A).
        let controlA = baseA + (reach - baseA) * 0.365, controlN = baseN * (1 - 0.365) * 0.46
        let skeleton = CGMutablePath()
        skeleton.move(to: centre.cgPoint)
        skeleton.addLine(to: point(baseA, -baseN))
        skeleton.addQuadCurve(to: tip.cgPoint, control: point(controlA, -controlN))
        skeleton.addQuadCurve(to: point(baseA, baseN), control: point(controlA, controlN))
        skeleton.closeSubpath()
        let grown = skeleton.copy(strokingWithWidth: rounding * 2, lineCap: .round, lineJoin: .round, miterLimit: 1)
        return skeleton.union(grown)
    }

    /// The badge and its tail as one outline, so the ring follows both and never crosses the join.
    var outlinePath: CGPath {
        let disc = CGPath(ellipseIn: CGRect(x: 0, y: 0, width: diameter, height: diameter), transform: nil)
        return tailPath.map { disc.union($0) } ?? disc
    }
}

/// A pasted picture (sd-eec), drawn into a `w` x `h` box. Its pixels live in the editor's
/// `imageAssets` and the sidecar's `images` under `assetID`, so shapes and undo history carry
/// only this reference, never the megabytes.
struct ImageProps: Codable, Equatable {
    var assetID: String
    var w: Double
    var h: Double
}

/// One upright decode for every image the app reads: the EXIF orientation applied, at native
/// resolution. Untagged and orientation-1 images take the plain decode. Screenshots
/// (`ScreenshotImageLoader.uprightImage`) and pasted pictures both come through here.
nonisolated enum UprightImageDecoder {
    /// `decodeNow` decodes and caches the pixels at once, for an image drawn every frame; without
    /// it a plain decode stays lazy and uncached, which suits a one-off read of a big screenshot.
    static func decode(_ source: CGImageSource, decodeNow: Bool = false) -> CGImage? {
        let options = [kCGImageSourceShouldCache: decodeNow,
                       kCGImageSourceShouldCacheImmediately: decodeNow] as CFDictionary
        guard let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, options) as? [CFString: Any],
              let orientation = properties[kCGImagePropertyOrientation] as? Int, orientation != 1,
              let width = properties[kCGImagePropertyPixelWidth] as? Int,
              let height = properties[kCGImagePropertyPixelHeight] as? Int else {
            return CGImageSourceCreateImageAtIndex(source, 0, options)
        }
        // A thumbnail at full size is how ImageIO applies the orientation transform.
        return CGImageSourceCreateThumbnailAtIndex(source, 0, [
            kCGImageSourceShouldCache: false,
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: max(width, height)
        ] as CFDictionary)
    }
}

/// A pasted picture's pixels: the encoded bytes the sidecar keeps, and the decoded image every
/// draw uses, made once.
struct AnnoImageAsset: @unchecked Sendable {
    let data: Data
    let image: CGImage

    /// Decoded upright, its EXIF orientation applied, and at once. Nil for bytes ImageIO can't
    /// decode.
    init?(data: Data) {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let image = UprightImageDecoder.decode(source, decodeNow: true)
        else { return nil }
        self.data = data
        self.image = image
    }

    /// A picture on the pasteboard, as bytes worth keeping: a copied image file's own bytes, then
    /// PNG or JPEG as copied, then any other image (TIFF, PDF) re-encoded as PNG. Nil without one,
    /// such as for text.
    static func pasteboardData(_ pasteboard: NSPasteboard) -> Data? {
        let files = pasteboard.readObjects(
            forClasses: [NSURL.self],
            options: [.urlReadingFileURLsOnly: true,
                      .urlReadingContentsConformToTypes: [UTType.image.identifier]]
        ) as? [URL]
        // Before the image types: Finder puts a copied file's icon there too.
        if let file = files?.first, let data = try? Data(contentsOf: file) {
            return reencodedIfNeeded(data)
        }
        for type in [NSPasteboard.PasteboardType.png, NSPasteboard.PasteboardType(UTType.jpeg.identifier)] {
            if let data = pasteboard.data(forType: type) { return data }
        }
        // TIFF through ImageIO, so an orientation tag turns it upright before it's re-encoded.
        if let tiff = pasteboard.data(forType: .tiff) { return reencodedIfNeeded(tiff) }
        guard let image = NSImage(pasteboard: pasteboard),
              let cgImage = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return nil }
        return png(cgImage)
    }

    /// PNG and JPEG are kept as they are, orientation tag and all, and turned upright when
    /// decoded. Anything else ImageIO reads becomes PNG, upright, since PNG keeps no tag.
    private static func reencodedIfNeeded(_ data: Data) -> Data? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let type = CGImageSourceGetType(source) as String? else { return nil }
        if type == UTType.png.identifier || type == UTType.jpeg.identifier { return data }
        return UprightImageDecoder.decode(source).flatMap(png)
    }

    private static func png(_ image: CGImage) -> Data? {
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil)
        else { return nil }
        CGImageDestinationAddImage(destination, image, nil)
        return CGImageDestinationFinalize(destination) ? data as Data : nil
    }
}

// MARK: - Shape

enum AnnoShapeKind: Codable, Equatable {
    case geo(GeoProps)
    case draw(DrawProps)
    case arrow(ArrowProps)
    case text(TextProps)
    case redaction(RedactionProps)
    case highlight(HighlightProps)
    case numbered(NumberedProps)
    case magnifier(MagnifierProps)
    case image(ImageProps)
}

struct AnnoShape: Codable, Equatable, Identifiable {
    var id: AnnoShapeID
    /// Position of the shape's local origin, in page space.
    var x: Double
    var y: Double
    var rotation: Double = 0
    /// 0...1, applied to the whole shape when drawn.
    var opacity: Double = 1
    var kind: AnnoShapeKind

    init(
        id: AnnoShapeID = AnnoShapeID(),
        x: Double,
        y: Double,
        rotation: Double = 0,
        opacity: Double = 1,
        kind: AnnoShapeKind
    ) {
        self.id = id
        self.x = x
        self.y = y
        self.rotation = rotation
        self.opacity = opacity
        self.kind = kind
    }

    var pageTransform: Mat {
        Mat.compose(x: x, y: y, rotation: rotation)
    }

    var strokeWidth: Double {
        switch kind {
        case let .geo(p): p.strokeWidth
        case let .draw(p): p.strokeWidth
        case let .arrow(p): p.strokeWidth
        case let .magnifier(p): p.strokeWidth
        case .text, .redaction, .highlight, .numbered, .image: 0
        }
    }

    /// The tool this shape belongs to, for the inspector and the style presets.
    var tool: AnnotationTool {
        switch kind {
        case let .geo(p):
            switch (p.geo, p.fill) {
            case (.ellipse, _): .ellipse
            // Triangles and stars have no tool; they take the rectangle's options.
            case (_, .none): .rectangle
            case (_, .solid): .filledRectangle
            }
        case let .draw(props): props.isHighlighter == true ? .highlighter : .freehand
        case let .arrow(p):
            p.isHighlighter == true ? .highlighter
                : p.arrowheadStart == .none && p.arrowheadEnd == .none ? .line : .arrow
        case .text: .text
        case let .redaction(p): p.kind == .blur ? .blur : .pixelate
        case .highlight: .highlight
        case .numbered: .numberedCircle
        case .magnifier: .magnifier
        // No tool makes it; Select is the one that handles it.
        case .image: .select
        }
    }

    var swatch: AnnotationSwatch? {
        switch kind {
        case let .geo(p): p.swatch
        case let .draw(p): p.swatch
        case let .arrow(p): p.swatch
        case let .text(p): p.swatch
        case let .numbered(p): p.swatch
        case let .magnifier(p): p.swatch
        case .redaction, .highlight, .image: nil
        }
    }

    /// Whether ordinary geometry hit tests include the shape's interior.
    var isFilled: Bool {
        switch kind {
        case let .geo(p): p.fill != .none
        case let .draw(p): p.isClosed
        case .arrow: false
        // Text, redactions, the highlight and numbered callouts are solid objects.
        case .text, .redaction, .highlight, .numbered, .magnifier, .image: true
        }
    }

    var isArrow: Bool {
        if case .arrow = kind { return true }
        return false
    }

    /// Drawn as a marker would draw it (sd-drv), off its own outline.
    var isHandDrawn: Bool {
        geoProps?.dash == .draw || arrowProps?.dash == .draw
    }

    /// An imprinted measurement: an arrow whose label states its length.
    /// It moves, but never bends or stretches, so the label stays true (sd-xoh).
    var isMeasurement: Bool {
        if case let .arrow(props) = kind { return !(props.label ?? "").isEmpty }
        return false
    }

    var isText: Bool {
        if case .text = kind { return true }
        return false
    }

    var isRedaction: Bool {
        if case .redaction = kind { return true }
        return false
    }

    var isHighlight: Bool {
        if case .highlight = kind { return true }
        return false
    }

    var geoProps: GeoProps? {
        if case let .geo(p) = kind { return p }
        return nil
    }

    var drawProps: DrawProps? {
        if case let .draw(p) = kind { return p }
        return nil
    }

    var arrowProps: ArrowProps? {
        if case let .arrow(p) = kind { return p }
        return nil
    }

    var textProps: TextProps? {
        if case let .text(p) = kind { return p }
        return nil
    }

    var redactionProps: RedactionProps? {
        if case let .redaction(p) = kind { return p }
        return nil
    }

    var numberedProps: NumberedProps? {
        if case let .numbered(p) = kind { return p }
        return nil
    }

    var imageProps: ImageProps? {
        if case let .image(p) = kind { return p }
        return nil
    }
}

// MARK: - Bindings

enum ArrowTerminal: String, Codable {
    case start
    case end
}

/// A binding between an arrow terminal and a shape.
struct ArrowBinding: Codable, Equatable {
    var arrowId: AnnoShapeID
    var toId: AnnoShapeID
    var terminal: ArrowTerminal
    /// Where on the bound shape's bounds the terminal points, in 0...1 of its width and height.
    var normalizedAnchor: Vec
    /// When false the terminal snaps to the shape's center rather than the anchor.
    var isPrecise: Bool
    /// When true the arrow stops exactly at the terminal rather than at the shape's edge.
    var isExact: Bool
}

// MARK: - Codable support

extension AnnotationSwatch: Codable {
    private enum CodingKeys: String, CodingKey {
        case id, title, red, green, blue, alpha
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            try container.decode(String.self, forKey: .id),
            title: try container.decode(String.self, forKey: .title),
            red: try container.decode(CGFloat.self, forKey: .red),
            green: try container.decode(CGFloat.self, forKey: .green),
            blue: try container.decode(CGFloat.self, forKey: .blue),
            alpha: try container.decodeIfPresent(CGFloat.self, forKey: .alpha) ?? 1
        )
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encode(title, forKey: .title)
        try container.encode(red, forKey: .red)
        try container.encode(green, forKey: .green)
        try container.encode(blue, forKey: .blue)
        try container.encode(alpha, forKey: .alpha)
    }
}

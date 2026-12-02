import Accelerate
import CoreGraphics
import Darwin
import Foundation

/// One pixel's colour in sRGB, 0–255 per channel, alpha straight (not
/// premultiplied). The editor shows and copies the one under the pointer.
nonisolated struct PixelColor: Hashable, Sendable {
    var red: UInt8
    var green: UInt8
    var blue: UInt8
    var alpha: UInt8 = 255

    /// `#1E90FF`, alpha left out.
    var hex: String { String(format: "#%02X%02X%02X", red, green, blue) }
}

/// A screenshot's pixels at full resolution, read once per base image: the
/// editor's preview may be downscaled, so it can't give exact colours.
/// The loupe and readout share one immutable bitmap, row 0 at the top.
nonisolated struct PixelBuffer: Sendable {
    let width: Int
    let height: Int
    let image: CGImage
    private let bytes: Data
    private let colorSpace: CGColorSpace
    private let isSRGB: Bool
    private static let sRGB = CGColorSpace(name: CGColorSpace.sRGB)!

    private static func storage(count: Int) -> Data {
        // Return large editor buffers directly to the kernel when the final image owner goes away.
        if count >= 4 * 1024 * 1024,
           let address = mmap(nil, count, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0),
           address != MAP_FAILED {
            return Data(bytesNoCopy: address, count: count, deallocator: .unmap)
        }
        return Data(count: count)
    }

    /// Force ImageIO's lazy source through one bitmap before a loupe draws it repeatedly.
    static func decodedImage(_ image: CGImage) -> CGImage? {
        let space = image.colorSpace.flatMap { $0.model == .rgb ? $0 : nil } ?? CGColorSpaceCreateDeviceRGB()
        guard let context = CGContext(data: nil, width: image.width, height: image.height,
            bitsPerComponent: 8, bytesPerRow: 0, space: space,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        return context.makeImage()
    }

    /// Preserve the source profile for the loupe; convert readout colours to sRGB.
    init?(image: CGImage) {
        self.init(image: image, space: image.colorSpace.flatMap { $0.model == .rgb ? $0 : nil } ?? Self.sRGB)
    }

    private init?(image: CGImage, space: CGColorSpace) {
        let width = image.width, height = image.height
        guard width > 0, height > 0 else { return nil }
        var bytes = Self.storage(count: width * height * 4)
        guard var format = vImage_CGImageFormat(bitsPerComponent: 8, bitsPerPixel: 32,
            colorSpace: space, bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
            renderingIntent: .defaultIntent) else { return nil }
        // CGContextDrawImage keeps full-resolution RIP buffers in its colour-conversion cache.
        let drawn = bytes.withUnsafeMutableBytes { raw -> Bool in
            var destination = vImage_Buffer(data: raw.baseAddress, height: vImagePixelCount(height),
                width: vImagePixelCount(width), rowBytes: width * 4)
            return vImageBuffer_InitWithCGImage(&destination, &format, nil, image,
                vImage_Flags(kvImageNoAllocate)) == kvImageNoError
        }
        guard drawn, let provider = CGDataProvider(data: bytes as CFData),
              let sharedImage = CGImage(width: width, height: height, bitsPerComponent: 8,
                bitsPerPixel: 32, bytesPerRow: width * 4, space: space,
                bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent) else { return nil }
        self.width = width
        self.height = height
        self.bytes = bytes
        self.image = sharedImage
        self.colorSpace = space
        self.isSRGB = CFEqual(space, Self.sRGB)
    }

    /// Resize in the source profile without populating CoreGraphics' RIP cache.
    func resized(maxPixelSize: CGFloat) -> CGImage? {
        let scale = min(1, max(1, maxPixelSize.rounded(.up)) / CGFloat(max(width, height)))
        let w = max(1, Int((CGFloat(width) * scale).rounded()))
        let h = max(1, Int((CGFloat(height) * scale).rounded()))
        if w == width && h == height { return image }
        let hasTransparency = stride(from: 3, to: bytes.count, by: 4).contains { bytes[$0] != 255 }
        var sourceBytes = bytes
        if hasTransparency {
            // Lanczos can overshoot premultiplied channels; scale straight colour, then premultiply.
            sourceBytes = Self.storage(count: bytes.count)
            let error = sourceBytes.withUnsafeMutableBytes { raw in
                bytes.copyBytes(to: raw)
                var buffer = vImage_Buffer(data: raw.baseAddress!, height: vImagePixelCount(height),
                    width: vImagePixelCount(width), rowBytes: width * 4)
                return vImageUnpremultiplyData_RGBA8888(&buffer, &buffer, vImage_Flags(kvImageNoFlags))
            }
            guard error == kvImageNoError else { return nil }
        }
        var output = Self.storage(count: w * h * 4)
        let error = sourceBytes.withUnsafeBytes { source in
            output.withUnsafeMutableBytes { destination in
                var input = vImage_Buffer(data: UnsafeMutableRawPointer(mutating: source.baseAddress!),
                    height: vImagePixelCount(height), width: vImagePixelCount(width), rowBytes: width * 4)
                var result = vImage_Buffer(data: destination.baseAddress!, height: vImagePixelCount(h),
                    width: vImagePixelCount(w), rowBytes: w * 4)
                let error = vImageScale_ARGB8888(&input, &result, nil, vImage_Flags(kvImageHighQualityResampling))
                guard error == kvImageNoError, hasTransparency else { return error }
                return vImagePremultiplyData_RGBA8888(&result, &result, vImage_Flags(kvImageNoFlags))
            }
        }
        guard error == kvImageNoError, let provider = CGDataProvider(data: output as CFData) else { return nil }
        return CGImage(width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 32,
            bytesPerRow: w * 4, space: colorSpace,
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
            provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
    }

    /// The pixel at `x`, `y` (0,0 top left), nil outside the image.
    func color(x: Int, y: Int) -> PixelColor? {
        guard (0..<width).contains(x), (0..<height).contains(y) else { return nil }
        let i = (y * width + x) * 4
        let alpha = bytes[i + 3]
        func straight(_ value: UInt8) -> UInt8 {
            guard alpha > 0, alpha < 255 else { return alpha == 0 ? 0 : value }
            return UInt8(min(255, (Double(value) * 255 / Double(alpha)).rounded()))
        }
        let native = PixelColor(red: straight(bytes[i]), green: straight(bytes[i + 1]), blue: straight(bytes[i + 2]), alpha: alpha)
        guard !isSRGB, let converted = CGColor(colorSpace: colorSpace, components: [
            CGFloat(native.red) / 255, CGFloat(native.green) / 255,
            CGFloat(native.blue) / 255, CGFloat(alpha) / 255
        ])?.converted(to: Self.sRGB, intent: .defaultIntent, options: nil),
              let components = converted.components else { return native }
        func channel(_ x: CGFloat) -> UInt8 { UInt8((min(1, max(0, x)) * 255).rounded()) }
        return PixelColor(red: channel(components[0]), green: channel(components[1]), blue: channel(components[2]), alpha: alpha)
    }

    /// A step between neighbouring pixels larger than this, in any channel,
    /// is always an edge.
    static let edgeTolerance = 12
    /// A smaller step of at least this is an edge too in sensitive mode, when
    /// it's between flat surfaces: dark UIs draw cards and headers 6–8 levels
    /// off their background (sd-p31 feedback, the Inbox's "Quiet" header).
    static let faintEdgeStep = 3

    /// The run of pixels around `x`, `y` with no edge between them, along
    /// each axis. With `includingBorder`, each end also takes the pixel that
    /// stopped it, so a 200 px box with a 1 px border measures 202.
    /// Default `.tolerant` ignores sub-`edgeTolerance` gradient steps and
    /// compression noise; `.sensitive` also stops at faint flat-surface edges.
    func span(
        x: Int,
        y: Int,
        includingBorder: Bool = false,
        sensitivity: PixelMeasureSensitivity = .tolerant
    ) -> (horizontal: ClosedRange<Int>, vertical: ClosedRange<Int>)? {
        guard color(x: x, y: y) != nil else { return nil }
        if !isSRGB {
            // Convert only the two measured lines, not a second full-resolution image.
            guard let row = image.cropping(to: CGRect(x: 0, y: y, width: width, height: 1)),
                  let column = image.cropping(to: CGRect(x: x, y: 0, width: 1, height: height)),
                  let horizontal = PixelBuffer(image: row, space: Self.sRGB)?
                      .span(x: x, y: 0, includingBorder: includingBorder, sensitivity: sensitivity),
                  let vertical = PixelBuffer(image: column, space: Self.sRGB)?
                      .span(x: 0, y: y, includingBorder: includingBorder, sensitivity: sensitivity) else { return nil }
            return (horizontal.horizontal, vertical.vertical)
        }
        func run(_ step: (Int) -> (x: Int, y: Int), limit: Int, from start: Int) -> ClosedRange<Int> {
            func pixel(_ i: Int) -> PixelColor? {
                guard (0..<limit).contains(i) else { return nil }
                let p = step(i)
                return color(x: p.x, y: p.y)
            }
            func end(_ direction: Int) -> Int {
                var position = start
                while true {
                    let next = position + direction
                    guard (0..<limit).contains(next) else { return position }
                    if Self.isEdge({ pixel(position + $0 * direction) }, sensitivity: sensitivity) {
                        return includingBorder ? next : position
                    }
                    position = next
                }
            }
            return end(-1)...end(1)
        }
        return (
            run({ ($0, y) }, limit: width, from: x),
            run({ (x, $0) }, limit: height, from: y)
        )
    }

    /// Whether an edge follows `pixel(0)`, the last pixel walked; `pixel(n)`
    /// is n further on, or back for negative n, and nil past the image.
    ///
    /// In `.tolerant` mode only neighbour steps larger than `edgeTolerance`
    /// count, so the walk is symmetric and runs across smooth gradients and
    /// compressed skies. In `.sensitive` mode, a faint step (3+ levels) also
    /// counts between flat surfaces: flat up to `pixel(0)`, then a change
    /// within 1 or 2 px (an antialiased edge), then flat again, or back as
    /// before for a 1 px line.
    static func isEdge(
        _ pixel: (Int) -> PixelColor?,
        sensitivity: PixelMeasureSensitivity = .tolerant
    ) -> Bool {
        guard let a = pixel(0), let b = pixel(1) else { return false }
        if difference(a, b) > edgeTolerance { return true }
        guard sensitivity == .sensitive else { return false }
        func flat(_ i: Int, _ j: Int) -> Bool {
            guard let p = pixel(i), let q = pixel(j) else { return true }
            return p == q
        }
        func faint(_ i: Int) -> Bool { pixel(i).map { difference(a, $0) >= faintEdgeStep } ?? false }
        guard flat(-1, 0) else { return false }
        return faint(1) && (flat(1, 2) || flat(0, 2))
            || !flat(0, 1) && faint(2) && flat(2, 3)
    }

    /// The largest per-channel difference, alpha included.
    private static func difference(_ a: PixelColor, _ b: PixelColor) -> Int {
        func delta(_ p: UInt8, _ q: UInt8) -> Int { abs(Int(p) - Int(q)) }
        return max(delta(a.red, b.red), delta(a.green, b.green), delta(a.blue, b.blue), delta(a.alpha, b.alpha))
    }
}

/// How sensitive the ruler is to subtle colour changes (sd-855v).
nonisolated enum PixelMeasureSensitivity: Equatable, Sendable {
    /// Default (Shottr-style): stops at neighbour steps larger than `edgeTolerance`.
    case tolerant
    /// Option-held: also stops at faint 3+ level steps between flat UI surfaces (sd-p31).
    case sensitive

    /// Short plain-word label shown in the Measure panel and on the sensitive ruler pill.
    var label: String {
        switch self {
        case .tolerant: "Tolerant"
        case .sensitive: "Sensitive"
        }
    }

    /// Spoken by VoiceOver when switching ruler sensitivity while measuring.
    var accessibilityAnnouncement: String {
        switch self {
        case .tolerant: "Tolerant ruler"
        case .sensitive: "Sensitive ruler"
        }
    }
}

/// A ruler length in the units people know from design tools: points from
/// the image's DPI, with the pixels beside them. A 72 DPI image shows pixels
/// only, since they're the same number.
nonisolated enum PixelMeasurement {
    static func label(
        pixels: Int,
        pixelsPerPoint: CGFloat,
        sensitivity: PixelMeasureSensitivity = .tolerant
    ) -> String {
        let base = pixelsPerPoint > 1.001 ? "\(points(pixels, pixelsPerPoint)) pt · \(pixels) px" : "\(pixels) px"
        return sensitivity == .sensitive ? "\(base) · \(sensitivity.label)" : base
    }

    /// What VoiceOver says for a two-point measurement: "324.5 points, 649 pixels".
    static func spoken(pixels: Int, pixelsPerPoint: CGFloat) -> String {
        let px = pixels == 1 ? "1 pixel" : "\(pixels) pixels"
        guard pixelsPerPoint > 1.001 else { return px }
        let pt = points(pixels, pixelsPerPoint)
        return "\(pt) \(pt == "1" ? "point" : "points"), \(px)"
    }

    /// Points to one decimal, whole numbers without one.
    private static func points(_ pixels: Int, _ pixelsPerPoint: CGFloat) -> String {
        let points = Double(pixels) / Double(pixelsPerPoint)
        return points.rounded() == points ? String(Int(points)) : String(format: "%.1f", points)
    }

    /// Width by height, for the crosshair's one label: "443 × 89 pt · 886 × 178 px".
    static func label(
        width: Int,
        height: Int,
        pixelsPerPoint: CGFloat,
        sensitivity: PixelMeasureSensitivity = .tolerant
    ) -> String {
        let base: String
        if pixelsPerPoint > 1.001 {
            func points(_ pixels: Int) -> String {
                let points = Double(pixels) / Double(pixelsPerPoint)
                return points.rounded() == points ? String(Int(points)) : String(format: "%.1f", points)
            }
            base = "\(points(width)) × \(points(height)) pt · \(width) × \(height) px"
        } else {
            base = "\(width) × \(height) px"
        }
        return sensitivity == .sensitive ? "\(base) · \(sensitivity.label)" : base
    }
}

nonisolated struct PixelPoint: Hashable, Sendable {
    var x: Int
    var y: Int
}

extension PixelPoint {
    /// The pixel drawn under a canvas point when an image of `width` by
    /// `height` pixels fills `imageFrame`: the engine's screenToPage, done
    /// here without moving the engine's own viewport. Nil off the image.
    nonisolated init?(canvas point: CGPoint, imageFrame: CGRect, width: Int, height: Int) {
        guard let p = Self.unbounded(point, imageFrame: imageFrame, width: width, height: height),
              p.x >= 0, p.x < CGFloat(width), p.y >= 0, p.y < CGFloat(height) else { return nil }
        self.init(x: Int(p.x), y: Int(p.y))
    }

    /// The column and row a canvas point falls in, whole but not held to the
    /// image, so a point past its edge keeps its direction. Nil for an empty frame.
    nonisolated static func unbounded(_ point: CGPoint, imageFrame: CGRect, width: Int, height: Int) -> CGPoint? {
        guard imageFrame.width > 0, imageFrame.height > 0, width > 0, height > 0 else { return nil }
        let x = ((point.x - imageFrame.minX) / imageFrame.width * CGFloat(width)).rounded(.down)
        let y = ((point.y - imageFrame.minY) / imageFrame.height * CGFloat(height)).rounded(.down)
        return x.isFinite && y.isFinite ? CGPoint(x: x, y: y) : nil
    }
}

extension PixelBuffer {
    /// The pixel drawn under a canvas point when the image fills
    /// `imageFrame`; nil off the image.
    nonisolated func pixel(at point: CGPoint, imageFrame: CGRect) -> PixelPoint? {
        PixelPoint(canvas: point, imageFrame: imageFrame, width: width, height: height)
    }
}

/// The dock ruler's two-point measurement (sd-855v): a click on the image
/// sets the start pixel and the next click the end, on the start's row or
/// column. A click after that starts again, and Escape clears it. It's drawn
/// over the canvas only, never into the image.
nonisolated struct PixelTwoPoint: Equatable, Sendable {
    private(set) var start: PixelPoint?
    private(set) var end: PixelPoint?

    /// The first click is placed and the line follows the pointer.
    var isPlacing: Bool { start != nil && end == nil }

    /// Where a line from `start` toward `pixel` ends: on the start's row or
    /// column, whichever is closer to the pointer's direction. A tie goes across.
    static func lockedEnd(from start: PixelPoint, toward pixel: PixelPoint) -> PixelPoint {
        abs(pixel.x - start.x) >= abs(pixel.y - start.y)
            ? PixelPoint(x: pixel.x, y: start.y)
            : PixelPoint(x: start.x, y: pixel.y)
    }

    /// Where a line from `start` toward a canvas point ends, for the line that
    /// follows the pointer and for the click that ends it alike. The axis comes
    /// from the pointer's own direction, past the image's edge too (Sol's review),
    /// and only then is the end held to the image along that axis.
    static func end(from start: PixelPoint, toward point: CGPoint, imageFrame: CGRect,
                    width: Int, height: Int) -> PixelPoint? {
        guard let p = PixelPoint.unbounded(point, imageFrame: imageFrame, width: width, height: height) else { return nil }
        if abs(p.x - CGFloat(start.x)) >= abs(p.y - CGFloat(start.y)) {
            return PixelPoint(x: Int(min(max(p.x, 0), CGFloat(width - 1))), y: start.y)
        }
        return PixelPoint(x: start.x, y: Int(min(max(p.y, 0), CGFloat(height - 1))))
    }

    /// A click at a canvas point on an image of `width` by `height` pixels in
    /// `imageFrame`. A start needs the image; an end takes `end(from:toward:)`.
    /// Returns true when the click set the end.
    mutating func click(at point: CGPoint, imageFrame: CGRect, width: Int, height: Int) -> Bool {
        if let start, end == nil,
           let end = Self.end(from: start, toward: point, imageFrame: imageFrame, width: width, height: height) {
            self.end = end
            return true
        }
        start = PixelPoint(canvas: point, imageFrame: imageFrame, width: width, height: height)
        end = nil
        return false
    }

    /// Escape: false when there was nothing to clear.
    mutating func clear() -> Bool {
        defer { start = nil; end = nil }
        return start != nil
    }
}

/// Which way the arrow-key ruler measures (sd-p31).
nonisolated enum PixelMeasureAxis: Sendable {
    /// ← or →: the width of the run through the pointer.
    case horizontal
    /// ↑ or ↓: its height.
    case vertical
}

/// The arrow-key ruler at one pointer position: the run of pixels through
/// it along one axis, from edge to edge.
nonisolated struct PixelRuler: Equatable, Sendable {
    let axis: PixelMeasureAxis
    /// The run's ends in page space, the image's own pixel space: the outer
    /// edges of its first and last pixels, through the middle of the
    /// pointer's row or column.
    let pageStart: CGPoint
    let pageEnd: CGPoint
    /// The same ends in canvas points.
    let start: CGPoint
    let end: CGPoint
    let pixels: Int
    let sensitivity: PixelMeasureSensitivity
    let label: String

    init?(buffer: PixelBuffer, imageFrame: CGRect, pointer: CGPoint, axis: PixelMeasureAxis,
          includingBorder: Bool, sensitivity: PixelMeasureSensitivity = .tolerant, pixelsPerPoint: CGFloat) {
        guard let pixel = buffer.pixel(at: pointer, imageFrame: imageFrame),
              let span = buffer.span(x: pixel.x, y: pixel.y, includingBorder: includingBorder, sensitivity: sensitivity) else { return nil }
        let run = axis == .horizontal ? span.horizontal : span.vertical
        let across = CGFloat(axis == .horizontal ? pixel.y : pixel.x) + 0.5
        let from = CGFloat(run.lowerBound), to = CGFloat(run.upperBound + 1)
        let pageStart = axis == .horizontal ? CGPoint(x: from, y: across) : CGPoint(x: across, y: from)
        let pageEnd = axis == .horizontal ? CGPoint(x: to, y: across) : CGPoint(x: across, y: to)
        func canvas(_ page: CGPoint) -> CGPoint {
            CGPoint(x: imageFrame.minX + page.x / CGFloat(buffer.width) * imageFrame.width,
                    y: imageFrame.minY + page.y / CGFloat(buffer.height) * imageFrame.height)
        }
        self.axis = axis
        self.pageStart = pageStart
        self.pageEnd = pageEnd
        start = canvas(pageStart)
        end = canvas(pageEnd)
        pixels = run.count
        self.sensitivity = sensitivity
        label = PixelMeasurement.label(pixels: run.count, pixelsPerPoint: pixelsPerPoint, sensitivity: sensitivity)
    }

    /// A two-point measurement (sd-855v): from `start` to `end`, both pixels
    /// counted, on the axis they share once `end` is locked to it. Like the
    /// edge ruler, it runs between the outer edges of its end pixels.
    init(from start: PixelPoint, to end: PixelPoint, width: Int, height: Int,
         imageFrame: CGRect, pixelsPerPoint: CGFloat) {
        let end = PixelTwoPoint.lockedEnd(from: start, toward: end)
        let axis: PixelMeasureAxis = end.y == start.y ? .horizontal : .vertical
        let across = CGFloat(axis == .horizontal ? start.y : start.x) + 0.5
        let a = axis == .horizontal ? start.x : start.y, b = axis == .horizontal ? end.x : end.y
        let from = CGFloat(min(a, b)), to = CGFloat(max(a, b) + 1)
        pageStart = axis == .horizontal ? CGPoint(x: from, y: across) : CGPoint(x: across, y: from)
        pageEnd = axis == .horizontal ? CGPoint(x: to, y: across) : CGPoint(x: across, y: to)
        func canvas(_ page: CGPoint) -> CGPoint {
            CGPoint(x: imageFrame.minX + page.x / CGFloat(max(1, width)) * imageFrame.width,
                    y: imageFrame.minY + page.y / CGFloat(max(1, height)) * imageFrame.height)
        }
        self.axis = axis
        self.start = canvas(pageStart)
        self.end = canvas(pageEnd)
        pixels = abs(b - a) + 1
        sensitivity = .tolerant
        label = PixelMeasurement.label(pixels: pixels, pixelsPerPoint: pixelsPerPoint)
    }
}

/// Where the ruler's labels and the two-point loupe go (sd-855v), in the
/// viewport's flat points beside projected anchors: outside the camera's tilt
/// and Bleed's mask, which cut a loupe drawn inside them away (Sol's review).
nonisolated enum PixelMeasureLayout {
    static let gap: CGFloat = 10
    /// The area picker's loupe: 25 pixels at 7 pt.
    static let loupeSide = CGFloat(SmartAreaLoupe.pixels) * SmartAreaLoupe.cell

    /// A label of `size` at a corner of `anchor`: below and right first, where
    /// no crosshair line runs, then below left, above right and above left. The
    /// first inside `bounds` that misses `avoiding`, else the first inside them.
    static func label(beside anchor: CGPoint, size: CGSize, in bounds: CGRect, avoiding: [CGRect] = []) -> CGRect {
        let right = anchor.x + gap, left = anchor.x - gap - size.width
        let corners = [anchor.y + gap, anchor.y - gap - size.height].flatMap { y in
            [right, left].map { CGRect(x: $0, y: y, width: size.width, height: size.height) }
        }
        let inside = corners.filter { bounds.contains($0) }
        return inside.first { box in !avoiding.contains { $0.intersects(box) } } ?? inside.first ?? corners[0]
    }

    /// The loupe beside the pointer, in one of its corners so it never covers
    /// the crosshair through it: above first, as the area picker's, then below,
    /// right before left. Never over a label nor outside `bounds` (the viewport
    /// below the tool dock): where a label is in the way it slides past it,
    /// the nearest place winning, but no further than `loupeReach` from the
    /// pointer. Nil where nothing fits that close.
    static func loupe(beside pointer: CGPoint, in bounds: CGRect, avoiding labels: [CGRect]) -> CGRect? {
        let side = loupeSide, slack = gap - 0.5
        let xs = [pointer.x + gap, pointer.x - gap - side] + labels.flatMap { [$0.maxX + gap, $0.minX - gap - side] }
        let ys = [pointer.y - gap - side, pointer.y + gap] + labels.flatMap { [$0.minY - gap - side, $0.maxY + gap] }
        func distance(_ box: CGRect) -> CGFloat {
            hypot(max(box.minX - pointer.x, 0, pointer.x - box.maxX), max(box.minY - pointer.y, 0, pointer.y - box.maxY))
        }
        return ys.flatMap { y in xs.map { CGRect(x: $0, y: y, width: side, height: side) } }
            .filter { box in
                (box.minX >= pointer.x + slack || box.maxX <= pointer.x - slack)
                    && (box.minY >= pointer.y + slack || box.maxY <= pointer.y - slack)
                    && bounds.contains(box) && !labels.contains { $0.intersects(box) }
                    && distance(box) <= loupeReach
            }
            // The first of equals wins, so the plain corners keep the order above.
            .min { distance($0) < distance($1) }
    }

    /// How far from the pointer the loupe may slide to clear a label: past the
    /// pointer's own label, not across the canvas.
    static let loupeReach: CGFloat = 60

    /// Whether the loupe shows pixels larger than the canvas does: not once the
    /// canvas shows an image pixel `SmartAreaLoupe.cell` display pixels wide or
    /// more, so one editor zoom hides it on any display (Sol's review).
    static func showsLoupe(pointsPerPixel: CGFloat, displayScale: CGFloat) -> Bool {
        pointsPerPixel * displayScale < SmartAreaLoupe.cell
    }
}

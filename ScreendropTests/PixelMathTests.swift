import CoreGraphics
import Foundation
import ImageIO
import Testing

struct PixelMathTests {
    @Test func resizedVaryingAlphaStaysPremultiplied() throws {
        let palette: [[UInt8]] = [[0,64,0,128], [0,0,0,0], [255,255,255,255], [0,0,0,255], [128,0,0,128]]
        let indices = [0,1,2,3,1,1,4,0,2,3,3,1,3,2,4,2,0,0,1,4,0,0,3,0,1,2,3,1,3,2,3,2,
                       1,4,3,1,1,0,4,3,2,4,0,0,0,1,3,4,0,2,3,3,0,1,1,0,0,4,1,0,3,3,4,2]
        let bytes = Data((0..<8).flatMap { _ in indices.flatMap { palette[$0] } })
        for name in [CGColorSpace.sRGB, CGColorSpace.displayP3] {
            let source = rgbaImage(bytes, width: 64, height: 8, space: CGColorSpace(name: name)!)
            let buffer = try #require(PixelBuffer(image: source))
            for size in [31, 19, 7] {
                let resized = try #require(buffer.resized(maxPixelSize: CGFloat(size)))
                let raw = try #require(resized.dataProvider?.data) as Data
                let drawn = rgbaPixels(resized)
                for pixels in [raw, drawn] {
                    for i in stride(from: 0, to: pixels.count, by: 4) {
                        #expect(max(pixels[i], pixels[i + 1], pixels[i + 2]) <= pixels[i + 3])
                    }
                }
            }
            // The surface is BGRA with padded rows; drawn back as RGBA it is the same picture.
            #expect(rgbaPixels(buffer.image) == rgbaPixels(source))
        }
    }

    @Test func resizedAlphaRampAgreesWithImageIO() throws {
        let bytes = Data((0..<8).flatMap { _ in (0..<64).flatMap { x -> [UInt8] in
            let alpha = x * 255 / 63
            return [UInt8(180 * alpha / 255), UInt8(100 * alpha / 255), UInt8(40 * alpha / 255), UInt8(alpha)]
        } })
        let source = rgbaImage(bytes, width: 64, height: 8, space: CGColorSpace(name: CGColorSpace.sRGB)!)
        let encoded = NSMutableData()
        let writer = try #require(CGImageDestinationCreateWithData(encoded, "public.png" as CFString, 1, nil))
        CGImageDestinationAddImage(writer, source, nil)
        #expect(CGImageDestinationFinalize(writer))
        let decoder = try #require(CGImageSourceCreateWithData(encoded, [kCGImageSourceShouldCache: false] as CFDictionary))
        let reference = try #require(CGImageSourceCreateThumbnailAtIndex(decoder, 0, [
            kCGImageSourceShouldCache: false, kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true, kCGImageSourceThumbnailMaxPixelSize: 31
        ] as CFDictionary))
        let resized = try #require(PixelBuffer(image: source)?.resized(maxPixelSize: 31))
        #expect(resized.width == reference.width && resized.height == reference.height)
        let actual = rgbaPixels(resized), expected = rgbaPixels(reference)
        for i in actual.indices { #expect(abs(Int(actual[i]) - Int(expected[i])) <= 3) }
    }

    private func rgbaImage(_ data: Data, width: Int, height: Int, space: CGColorSpace) -> CGImage {
        CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32,
            bytesPerRow: width * 4, space: space,
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
            provider: CGDataProvider(data: data as CFData)!, decode: nil, shouldInterpolate: false,
            intent: .defaultIntent)!
    }

    private func rgbaPixels(_ image: CGImage) -> Data {
        let context = CGContext(data: nil, width: image.width, height: image.height,
            bitsPerComponent: 8, bytesPerRow: image.width * 4, space: image.colorSpace!,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        return Data(bytes: context.data!, count: image.width * image.height * 4)
    }

    @Test func resizedPixelsKeepProfileTransparencyAndAspect() throws {
        for name in [CGColorSpace.sRGB, CGColorSpace.displayP3] {
            let space = try #require(CGColorSpace(name: name))
            for (width, height, expectedWidth, expectedHeight) in [(9, 6, 3, 2), (6, 9, 2, 3)] {
                let bytes = Data(Array(repeating: [UInt8(64), 32, 16, 128], count: width * height).flatMap { $0 })
                let source = try #require(CGImage(width: width, height: height, bitsPerComponent: 8,
                    bitsPerPixel: 32, bytesPerRow: width * 4, space: space,
                    bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                    provider: CGDataProvider(data: bytes as CFData)!, decode: nil,
                    shouldInterpolate: false, intent: .defaultIntent))
                let buffer = try #require(PixelBuffer(image: source))
                #expect(buffer.resized(maxPixelSize: 100) === buffer.image)
                let resized = try #require(buffer.resized(maxPixelSize: 3))
                #expect(resized.width == expectedWidth && resized.height == expectedHeight)
                #expect(CFEqual(resized.colorSpace, space))
                let pixels = try #require(PixelBuffer(image: resized))
                for y in 0..<resized.height {
                    for x in 0..<resized.width {
                        #expect(pixels.color(x: x, y: y) == buffer.color(x: 0, y: 0))
                    }
                }
            }
        }
    }

    @Test func decodedPixelsKeepTheirProfileAlphaAndRowOrder() throws {
        for name in [CGColorSpace.sRGB, CGColorSpace.displayP3] {
            let space = try #require(CGColorSpace(name: name))
            // Odd width and padding: vImage must write the tightly packed destination stride.
            let bytes = Data([64,32,16,128, 255,0,0,255, 0,255,0,255, 0,0,0,0,
                              0,0,255,255, 255,255,255,255, 0,0,0,0, 0,0,0,0])
            let source = try #require(CGImage(width: 3, height: 2, bitsPerComponent: 8,
                bitsPerPixel: 32, bytesPerRow: 16, space: space,
                bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                provider: CGDataProvider(data: bytes as CFData)!, decode: nil,
                shouldInterpolate: false, intent: .defaultIntent))
            let buffer = try #require(PixelBuffer(image: source))
            #expect(CFEqual(buffer.image.colorSpace, space))
            #expect(buffer.image.bytesPerRow >= 12 && buffer.image.bytesPerRow == buffer.surface.bytesPerRow)
            #expect(buffer.color(x: 0, y: 0)?.alpha == 128)
            #expect(buffer.color(x: 2, y: 1) == PixelColor(red: 0, green: 0, blue: 0, alpha: 0))
            let reference = try #require(CGContext(data: nil, width: 3, height: 2,
                bitsPerComponent: 8, bytesPerRow: 12, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
            reference.draw(source, in: CGRect(x: 0, y: 0, width: 3, height: 2))
            let pixels = reference.data!.assumingMemoryBound(to: UInt8.self)
            for (x, y) in [(1, 0), (2, 0), (0, 1), (1, 1)] {
                let color = try #require(buffer.color(x: x, y: y))
                let i = (y * 3 + x) * 4
                #expect(abs(Int(color.red) - Int(pixels[i])) <= 1)
                #expect(abs(Int(color.green) - Int(pixels[i + 1])) <= 1)
                #expect(abs(Int(color.blue) - Int(pixels[i + 2])) <= 1)
            }
        }
    }

    @Test func decodedGrayscalePixelsRemainReadable() throws {
        let bytes = Data([20, 80, 140, 0, 200, 240, 255, 0])
        let source = try #require(CGImage(width: 3, height: 2, bitsPerComponent: 8,
            bitsPerPixel: 8, bytesPerRow: 4, space: CGColorSpaceCreateDeviceGray(),
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.none.rawValue),
            provider: CGDataProvider(data: bytes as CFData)!, decode: nil,
            shouldInterpolate: false, intent: .defaultIntent))
        let buffer = try #require(PixelBuffer(image: source))
        #expect(buffer.width == 3 && buffer.height == 2)
        #expect(buffer.color(x: 2, y: 1) == PixelColor(red: 255, green: 255, blue: 255))
        let reference = try #require(CGContext(data: nil, width: 3, height: 2,
            bitsPerComponent: 8, bytesPerRow: 12, space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        reference.draw(source, in: CGRect(x: 0, y: 0, width: 3, height: 2))
        let pixels = reference.data!.assumingMemoryBound(to: UInt8.self)
        for y in 0..<2 {
            for x in 0..<3 {
                let color = try #require(buffer.color(x: x, y: y))
                #expect(abs(Int(color.red) - Int(pixels[(y * 3 + x) * 4])) <= 1)
                #expect(color.red == color.green && color.green == color.blue && color.alpha == 255)
            }
        }
    }

    @Test func syntheticFaintHeaderEdges() throws {
        // Flat surfaces differ by only 6–8 levels: Option (sensitive) finds them, tolerant runs through.
        let source = SyntheticFixtures.faintHeaderEdges()
        let buffer = try #require(PixelBuffer(image: source))
        #expect(buffer.span(x: 0, y: 250, sensitivity: .sensitive)?.vertical == 223...290)
        #expect(buffer.span(x: 0, y: 210, sensitivity: .sensitive)?.vertical == 199...222)
        #expect(buffer.span(x: 0, y: 250, includingBorder: true, sensitivity: .sensitive)?.vertical == 222...291)
        #expect(buffer.span(x: 1, y: 250, sensitivity: .sensitive)?.vertical == 223...290)
        #expect(buffer.span(x: 0, y: 250)?.vertical == 0...(buffer.height - 1))
    }

    private func image(_ width: Int, _ height: Int = 1, space: CGColorSpace = CGColorSpace(name: CGColorSpace.sRGB)!,
                       paint: (CGContext) -> Void) -> CGImage {
        let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                bytesPerRow: width * 4, space: space,
                                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        context.translateBy(x: 0, y: CGFloat(height)); context.scaleBy(x: 1, y: -1)
        paint(context)
        return context.makeImage()!
    }

    private func row(_ values: [(Int, Int, Int)]) -> PixelBuffer {
        PixelBuffer(image: image(values.count) { context in
            for (x, v) in values.enumerated() {
                context.setFillColor(CGColor(srgbRed: CGFloat(v.0) / 255, green: CGFloat(v.1) / 255,
                                            blue: CGFloat(v.2) / 255, alpha: 1))
                context.fill(CGRect(x: x, y: 0, width: 1, height: 1))
            }
        })!
    }
    private func grey(_ values: [Int]) -> PixelBuffer { row(values.map { ($0, $0, $0) }) }
    private func flat(_ v: Int, _ n: Int) -> [Int] { Array(repeating: v, count: n) }
    private func run(
        _ b: PixelBuffer,
        _ x: Int,
        border: Bool = false,
        sensitivity: PixelMeasureSensitivity = .tolerant
    ) -> ClosedRange<Int>? {
        b.span(x: x, y: 0, includingBorder: border, sensitivity: sensitivity)?.horizontal
    }

    @Test func flatSurfaceEdges() {
        // Hard edges (> 12) stop both tolerant and sensitive modes, including light-UI sidebar (13).
        for sensitivity in [PixelMeasureSensitivity.tolerant, .sensitive] {
            #expect(run(grey(flat(200, 50) + flat(224, 50)), 10, sensitivity: sensitivity) == 0...49)
            #expect(run(grey(flat(200, 50) + flat(202, 50)), 10, sensitivity: sensitivity) == 0...99)
            #expect(run(row(Array(repeating: (232, 232, 237), count: 50)
                            + Array(repeating: (245, 245, 247), count: 50)), 10, sensitivity: sensitivity) == 0...49)
        }
        // Faint flat-surface steps (3–12) stop sensitive (Option) mode only.
        let faint3 = grey(flat(200, 50) + flat(203, 50))
        #expect(run(faint3, 10, sensitivity: .sensitive) == 0...49)
        #expect(run(faint3, 10, sensitivity: .tolerant) == 0...99)

        let faint8 = grey(flat(200, 50) + flat(208, 50))
        #expect(run(faint8, 70, sensitivity: .sensitive) == 50...99)
        #expect(run(faint8, 70, sensitivity: .tolerant) == 0...99)

        let darkCard = row(Array(repeating: (21, 27, 36), count: 50)
                           + Array(repeating: (27, 34, 44), count: 50))
        #expect(run(darkCard, 10, sensitivity: .sensitive) == 0...49)
        #expect(run(darkCard, 10, sensitivity: .tolerant) == 0...99)
    }

    @Test func antialiasedEdgesAndHairlines() {
        // Faint 6-level antialiased edges and hairlines are caught in Option (sensitive) mode.
        #expect(run(grey(flat(21, 50) + [24] + flat(27, 50)), 10, sensitivity: .sensitive) == 0...49)
        #expect(run(grey(flat(21, 50) + [23] + flat(27, 50)), 10, sensitivity: .sensitive) == 0...49)
        #expect(run(grey(flat(21, 50) + [23] + flat(27, 50)), 80, sensitivity: .sensitive) == 51...100)
        #expect(run(grey(flat(21, 50) + [27] + flat(21, 50)), 10, sensitivity: .sensitive) == 0...49)
        #expect(run(grey(flat(21, 50) + [27] + flat(21, 50)), 10, border: true, sensitivity: .sensitive) == 0...50)

        // High-contrast borders stop both modes identically, with Shift adding the border pixels.
        let box = grey(flat(255, 10) + [0] + flat(237, 20) + [0] + flat(255, 10))
        for sensitivity in [PixelMeasureSensitivity.tolerant, .sensitive] {
            #expect(run(box, 20, sensitivity: sensitivity) == 11...30)
            #expect(run(box, 20, border: true, sensitivity: sensitivity) == 10...31)
        }
    }

    @Test(arguments: [0.3, 0.5, 0.8, 1, 1.2, 1.3, 1.5, 1.7, 2, 2.5, 3, 4, 6, 10])
    func gradientsHaveNoFalseEdge(slope: Double) {
        let n = Int(240 / slope)
        let ramp = (0..<n).map { 10 + Int((Double($0) * slope).rounded()) }
        let framed = flat(10, 30) + ramp + flat(ramp.last!, 30)
        for sensitivity in [PixelMeasureSensitivity.tolerant, .sensitive] {
            #expect(run(grey(ramp), n / 2, sensitivity: sensitivity) == 0...(n - 1))
            #expect(run(grey(framed), 30 + n / 2, sensitivity: sensitivity) == 0...(framed.count - 1))
        }
    }

    @Test(arguments: [2.0, 3, 4, 5, 6, 8, 10, 15, 20, 30])
    func softShadowsRunToTheCard(sigma: Double) {
        let shadow = (0..<200).map { x in
            240 - Int((60 * (1 + erf((Double(x) - 160) / (sigma * 2.squareRoot()))) / 2).rounded())
        }
        for sensitivity in [PixelMeasureSensitivity.tolerant, .sensitive] {
            #expect(run(grey(shadow + flat(255, 40)), 20, sensitivity: sensitivity) == 0...199)
        }
    }

    /// A banded, slightly noisy sky gradient (like a Retina screenshot of a compressed ad banner)
    /// must read its full height in default tolerant mode from any row inside, while stopping at
    /// the real white borders above and below — and Option (sensitive) reproduces the faint-edge stops.
    @Test func tolerantRulerCrossesBandedSkyGradientAndForwardsColorSpace() throws {
        let margin = 40
        let skyHeight = 649
        let totalHeight = margin * 2 + skyHeight
        // Deterministic ±2 noise pattern layered over 4-px quantized sky bands (#2372B2 -> #538ABF).
        let jitter = [0, 0, -1, 1, 2, 0, -2, -1, 1, 0, 2, -2, 0, 1, -1, 0]
        func skyPixel(_ row: Int) -> (Int, Int, Int) {
            let band = (row / 4) * 4
            let t = Double(band) / Double(skyHeight - 1)
            let noise = jitter[(row / 3) % jitter.count]
            func clamp(_ v: Int) -> Int { min(255, max(0, v)) }
            let r = clamp(Int((35 + t * 48).rounded()) + noise)
            let g = clamp(Int((114 + t * 24).rounded()) + noise)
            let b = clamp(Int((178 + t * 13).rounded()) - noise)
            return (r, g, b)
        }

        for spaceName in [CGColorSpace.sRGB, CGColorSpace.displayP3] {
            let space = try #require(CGColorSpace(name: spaceName))
            let picture = image(1, totalHeight, space: space) { c in
                c.setFillColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 1))
                c.fill(CGRect(x: 0, y: 0, width: 1, height: totalHeight))
                for i in 0..<skyHeight {
                    let (r, g, b) = skyPixel(i)
                    c.setFillColor(CGColor(srgbRed: CGFloat(r) / 255, green: CGFloat(g) / 255,
                                           blue: CGFloat(b) / 255, alpha: 1))
                    c.fill(CGRect(x: 0, y: margin + i, width: 1, height: 1))
                }
            }
            let buffer = try #require(PixelBuffer(image: picture))
            let expected = margin...(margin + skyHeight - 1)
            for sampleY in [margin, margin + 80, margin + 250, margin + 400, margin + skyHeight - 1] {
                let tolerant = try #require(buffer.span(x: 0, y: sampleY))
                #expect(tolerant.vertical == expected)
                #expect(tolerant.vertical.count == skyHeight)
            }
            // Shift still adds the top and bottom border pixels.
            #expect(buffer.span(x: 0, y: margin + 250, includingBorder: true)?.vertical == (margin - 1)...(margin + skyHeight))
            // Sensitive (Option) mode stops early on the faint banded steps, including in Display P3.
            let sensitive = try #require(buffer.span(x: 0, y: margin + 250, sensitivity: .sensitive))
            #expect(sensitive.vertical.count < skyHeight)
        }
    }

    @Test func tolerantRulerKeepsFlatUICardButtonAndTextStemsExact() throws {
        // Flat UI: sidebar (#E8E8ED, width 320), ground (#F5F5F7), card (600x400 with 1 px #D1D1D6 border),
        // blue button (240x64), and a dark letter stem (6x26) inside.
        let picture = image(1200, 800) { c in
            func fill(_ r: CGRect, _ red: Int, _ green: Int, _ blue: Int) {
                c.setFillColor(CGColor(srgbRed: CGFloat(red) / 255, green: CGFloat(green) / 255,
                                       blue: CGFloat(blue) / 255, alpha: 1))
                c.fill(r)
            }
            fill(CGRect(x: 0, y: 0, width: 1200, height: 800), 245, 245, 247)
            fill(CGRect(x: 0, y: 0, width: 320, height: 800), 232, 232, 237)
            fill(CGRect(x: 440, y: 120, width: 600, height: 400), 209, 209, 214)
            fill(CGRect(x: 441, y: 121, width: 598, height: 398), 255, 255, 255)
            fill(CGRect(x: 488, y: 410, width: 240, height: 64), 0, 122, 255)
            fill(CGRect(x: 488, y: 180, width: 6, height: 26), 29, 29, 31)
        }
        let buffer = try #require(PixelBuffer(image: picture))
        for sensitivity in [PixelMeasureSensitivity.tolerant, .sensitive] {
            let card = try #require(buffer.span(x: 900, y: 300, sensitivity: sensitivity))
            #expect(card.horizontal.count == 598 && card.vertical.count == 398)
            let cardOuter = try #require(buffer.span(x: 900, y: 300, includingBorder: true, sensitivity: sensitivity))
            #expect(cardOuter.horizontal.count == 600 && cardOuter.vertical.count == 400)
            let button = try #require(buffer.span(x: 600, y: 440, sensitivity: sensitivity))
            #expect(button.horizontal.count == 240 && button.vertical.count == 64)
            let sidebar = try #require(buffer.span(x: 160, y: 400, sensitivity: sensitivity))
            #expect(sidebar.horizontal.count == 320)
            let stem = try #require(buffer.span(x: 490, y: 192, sensitivity: sensitivity))
            #expect(stem.horizontal.count == 6 && stem.vertical.count == 26)
        }
    }

    @Test func rulerGeometryAndLabels() throws {
        let picture = image(400, 300) { c in
            func fill(_ r: CGRect, _ red: Int, _ green: Int, _ blue: Int) {
                c.setFillColor(CGColor(srgbRed: CGFloat(red) / 255, green: CGFloat(green) / 255,
                                      blue: CGFloat(blue) / 255, alpha: 1)); c.fill(r)
            }
            fill(CGRect(x: 0, y: 0, width: 400, height: 300), 248, 248, 250)
            fill(CGRect(x: 100, y: 100, width: 202, height: 102), 40, 40, 48)
            fill(CGRect(x: 101, y: 101, width: 200, height: 100), 255, 255, 255)
            fill(CGRect(x: 130, y: 130, width: 60, height: 20), 30, 144, 255)
        }
        let buffer = try #require(PixelBuffer(image: picture))
        let frame = CGRect(x: 40, y: 40, width: 800, height: 600)
        let pointer = CGPoint(x: 541, y: 381)
        let v = try #require(PixelRuler(buffer: buffer, imageFrame: frame, pointer: pointer,
                                      axis: .vertical, includingBorder: false, pixelsPerPoint: 2))
        #expect(v.pixels == 100 && v.label == "50 pt · 100 px" && v.sensitivity == .tolerant)
        #expect(v.pageStart == CGPoint(x: 250.5, y: 101) && v.pageEnd == CGPoint(x: 250.5, y: 201))
        #expect(v.start == CGPoint(x: 541, y: 242) && v.end == CGPoint(x: 541, y: 442))
        let h = try #require(PixelRuler(buffer: buffer, imageFrame: frame, pointer: pointer,
                                      axis: .horizontal, includingBorder: false, pixelsPerPoint: 2))
        #expect(h.pixels == 200 && h.label == "100 pt · 200 px")
        #expect(h.pageStart == CGPoint(x: 101, y: 170.5) && h.pageEnd == CGPoint(x: 301, y: 170.5))
        let hSensitive = try #require(PixelRuler(buffer: buffer, imageFrame: frame, pointer: pointer,
                                                 axis: .horizontal, includingBorder: false,
                                                 sensitivity: .sensitive, pixelsPerPoint: 2))
        #expect(hSensitive.pixels == 200 && hSensitive.sensitivity == .sensitive
                && hSensitive.label == "100 pt · 200 px · Sensitive")
        #expect(PixelRuler(buffer: buffer, imageFrame: frame, pointer: pointer, axis: .horizontal,
                           includingBorder: true, pixelsPerPoint: 2)?.pixels == 202)
        #expect(PixelRuler(buffer: buffer, imageFrame: frame, pointer: CGPoint(x: 10, y: 10),
                           axis: .vertical, includingBorder: false, pixelsPerPoint: 2) == nil)
        #expect(PixelMeasurement.label(pixels: 101, pixelsPerPoint: 2) == "50.5 pt · 101 px")
        #expect(PixelMeasurement.label(pixels: 101, pixelsPerPoint: 1) == "101 px")
        #expect(PixelMeasurement.label(pixels: 101, pixelsPerPoint: 2, sensitivity: .sensitive) == "50.5 pt · 101 px · Sensitive")
        #expect(PixelMeasurement.label(pixels: 101, pixelsPerPoint: 1, sensitivity: .sensitive) == "101 px · Sensitive")
        #expect(PixelMeasurement.label(width: 886, height: 101, pixelsPerPoint: 2) == "443 × 50.5 pt · 886 × 101 px")
        #expect(PixelMeasurement.label(width: 886, height: 178, pixelsPerPoint: 1) == "886 × 178 px")
        #expect(PixelMeasurement.label(width: 886, height: 101, pixelsPerPoint: 2, sensitivity: .sensitive) == "443 × 50.5 pt · 886 × 101 px · Sensitive")
        #expect(PixelMeasurement.label(width: 886, height: 178, pixelsPerPoint: 1, sensitivity: .sensitive) == "886 × 178 px · Sensitive")
        #expect(PixelMeasureSensitivity.tolerant.label == "Tolerant")
        #expect(PixelMeasureSensitivity.sensitive.label == "Sensitive")
        #expect(PixelMeasureSensitivity.tolerant.accessibilityAnnouncement == "Tolerant ruler")
        #expect(PixelMeasureSensitivity.sensitive.accessibilityAnnouncement == "Sensitive ruler")
    }

    /// A 400 × 300 image shown at 800 × 600 from (40, 40): two canvas points a pixel.
    private static let twoPointFrame = CGRect(x: 40, y: 40, width: 800, height: 600)

    /// Two-point clicks (sd-855v) land on whole pixels; past the image's edge
    /// a point keeps its column and row, for the end's direction.
    @Test func twoPointClicksSnapToWholePixels() {
        func pixel(_ x: CGFloat, _ y: CGFloat) -> PixelPoint? {
            PixelPoint(canvas: CGPoint(x: x, y: y), imageFrame: Self.twoPointFrame, width: 400, height: 300)
        }
        #expect(pixel(40, 40) == PixelPoint(x: 0, y: 0))
        #expect(pixel(41.9, 41.9) == PixelPoint(x: 0, y: 0))
        #expect(pixel(42, 43.5) == PixelPoint(x: 1, y: 1))
        #expect(pixel(839.9, 639.9) == PixelPoint(x: 399, y: 299))
        #expect(pixel(840, 300) == nil && pixel(39.9, 300) == nil)
        #expect(PixelPoint.unbounded(CGPoint(x: 900, y: 20), imageFrame: Self.twoPointFrame, width: 400, height: 300)
            == CGPoint(x: 430, y: -10))
        #expect(PixelPoint.unbounded(CGPoint(x: 900, y: 20), imageFrame: .zero, width: 400, height: 300) == nil)
    }

    /// The end locks to the start's row or column, whichever the pointer is further along.
    @Test func twoPointLocksToTheCloserAxis() {
        let start = PixelPoint(x: 100, y: 100)
        #expect(PixelTwoPoint.lockedEnd(from: start, toward: PixelPoint(x: 160, y: 130)) == PixelPoint(x: 160, y: 100))
        #expect(PixelTwoPoint.lockedEnd(from: start, toward: PixelPoint(x: 70, y: 40)) == PixelPoint(x: 100, y: 40))
        // A tie goes across.
        #expect(PixelTwoPoint.lockedEnd(from: start, toward: PixelPoint(x: 90, y: 110)) == PixelPoint(x: 90, y: 100))
        #expect(PixelTwoPoint.lockedEnd(from: start, toward: start) == start)
    }

    /// Past the image's edge the axis still follows the pointer, and only then
    /// is the end held to the image (Sol's review: it used to turn 90°).
    /// The line that follows the pointer and the click take the same end.
    @Test func twoPointAxisPastTheImageEdge() {
        // 100 × 100 pixels, a point a pixel.
        let frame = CGRect(x: 0, y: 0, width: 100, height: 100)
        func end(_ start: PixelPoint, _ x: CGFloat, _ y: CGFloat) -> PixelPoint? {
            PixelTwoPoint.end(from: start, toward: CGPoint(x: x, y: y), imageFrame: frame, width: 100, height: 100)
        }
        let start = PixelPoint(x: 98, y: 50)
        // 72 pt right and 10 pt down: across, stopped at the last column.
        #expect(end(start, 170.5, 60.5) == PixelPoint(x: 99, y: 50))
        #expect(PixelRuler(from: start, to: PixelPoint(x: 99, y: 50), width: 100, height: 100,
                           imageFrame: frame, pixelsPerPoint: 1).pixels == 2)
        // Far below and a little left: down, stopped at the last row.
        #expect(end(PixelPoint(x: 50, y: 98), 40.5, 400.5) == PixelPoint(x: 50, y: 99))
        // Up and left past the corner, further up than left: up its column to row 0.
        #expect(end(PixelPoint(x: 5, y: 5), -20, -60) == PixelPoint(x: 5, y: 0))
        var measure = PixelTwoPoint()
        _ = measure.click(at: CGPoint(x: 98.5, y: 50.5), imageFrame: frame, width: 100, height: 100)
        let ended = measure.click(at: CGPoint(x: 170.5, y: 60.5), imageFrame: frame, width: 100, height: 100)
        #expect(ended && measure.end == end(start, 170.5, 60.5))
    }

    /// Both end pixels count, as the edge ruler counts its run, in pt and px.
    @Test func twoPointLengthInPointsAndPixels() {
        let tall = CGRect(x: 0, y: 0, width: 200, height: 350)
        let down = PixelRuler(from: PixelPoint(x: 20, y: 10), to: PixelPoint(x: 23, y: 658),
                              width: 400, height: 700, imageFrame: tall, pixelsPerPoint: 2)
        #expect(down.axis == .vertical && down.pixels == 649 && down.label == "324.5 pt · 649 px")
        #expect(down.pageStart == CGPoint(x: 20.5, y: 10) && down.pageEnd == CGPoint(x: 20.5, y: 659))
        #expect(down.start == CGPoint(x: 10.25, y: 5) && down.end == CGPoint(x: 10.25, y: 329.5))
        #expect(PixelRuler(from: PixelPoint(x: 20, y: 10), to: PixelPoint(x: 20, y: 658),
                           width: 400, height: 700, imageFrame: tall, pixelsPerPoint: 1).label == "649 px")
        let across = PixelRuler(from: PixelPoint(x: 300, y: 5), to: PixelPoint(x: 101, y: 9),
                                width: 400, height: 300, imageFrame: Self.twoPointFrame, pixelsPerPoint: 1)
        #expect(across.axis == .horizontal && across.pixels == 200 && across.label == "200 px")
        #expect(across.pageStart == CGPoint(x: 101, y: 5.5) && across.pageEnd == CGPoint(x: 301, y: 5.5))
        #expect(across.start == CGPoint(x: 242, y: 51) && across.end == CGPoint(x: 642, y: 51))
        #expect(PixelRuler(from: PixelPoint(x: 300, y: 5), to: PixelPoint(x: 101, y: 9), width: 400, height: 300,
                           imageFrame: Self.twoPointFrame, pixelsPerPoint: 2).label == "100 pt · 200 px")
        let one = PixelRuler(from: PixelPoint(x: 7, y: 7), to: PixelPoint(x: 7, y: 7), width: 400, height: 300,
                             imageFrame: Self.twoPointFrame, pixelsPerPoint: 2)
        #expect(one.pixels == 1 && one.label == "0.5 pt · 1 px")
        #expect(PixelMeasurement.spoken(pixels: 649, pixelsPerPoint: 2) == "324.5 points, 649 pixels")
        #expect(PixelMeasurement.spoken(pixels: 2, pixelsPerPoint: 2) == "1 point, 2 pixels")
        #expect(PixelMeasurement.spoken(pixels: 1, pixelsPerPoint: 1) == "1 pixel")
    }

    /// The first click starts on the image, the second ends at the nearest
    /// pixel, the next starts again, and Escape clears either.
    @Test func twoPointClicksAndEscape() {
        // Canvas points on the 400 × 300 image at two points a pixel.
        func click(_ measure: inout PixelTwoPoint, _ x: CGFloat, _ y: CGFloat) -> Bool {
            measure.click(at: CGPoint(x: x, y: y), imageFrame: Self.twoPointFrame, width: 400, height: 300)
        }
        let start = PixelPoint(x: 100, y: 100)
        var measure = PixelTwoPoint()
        // Mutating calls stay out of #expect, which can't take them.
        var ended = click(&measure, 20, 20)
        #expect(!ended && measure.start == nil)
        ended = click(&measure, 241, 241)
        #expect(!ended && measure.isPlacing && measure.start == start)
        // Past the right edge: across, at the last column.
        ended = click(&measure, 900, 280)
        #expect(ended && measure.start == start && measure.end == PixelPoint(x: 399, y: 100) && !measure.isPlacing)
        ended = click(&measure, 51, 53)
        #expect(!ended && measure.start == PixelPoint(x: 5, y: 6) && measure.end == nil)
        // Escape while placing.
        var cleared = measure.clear()
        #expect(cleared && measure == PixelTwoPoint())
        // Escape after the end, then nothing is left for the next Escape, which leaves Measure.
        _ = click(&measure, 241, 241)
        ended = click(&measure, 241, 441)
        #expect(ended && measure.end == PixelPoint(x: 100, y: 200))
        cleared = measure.clear()
        #expect(cleared && measure == PixelTwoPoint())
        cleared = measure.clear()
        #expect(!cleared)
        // A click off the image after a finished measurement clears it too.
        _ = click(&measure, 241, 241)
        _ = click(&measure, 241, 241)
        ended = click(&measure, 20, 20)
        #expect(!ended && measure == PixelTwoPoint())
    }

    /// The finished reading stays readable while the pointer moves around it
    /// (Sol's review): the pointer's label keeps clear of it where it can, and
    /// the loupe always does, as it does of the pointer's label and of the
    /// crosshair through the pointer, inside the viewport below the tool dock.
    @Test func measureLabelsAndLoupeKeepClear() {
        let viewport = CGRect(x: 0, y: 0, width: 712, height: 580)
        let bounds = CGRect(x: 0, y: 66, width: 712, height: 514)
        let finished = PixelMeasureLayout.label(beside: CGPoint(x: 300.5, y: 240.5),
                                                size: CGSize(width: 110, height: 17), in: viewport)
        #expect(finished == CGRect(x: 310.5, y: 250.5, width: 110, height: 17))
        // Sol's case: the loupe used to sit above and right of (295, 330), over the reading.
        func place(_ pointer: CGPoint) -> (label: CGRect, loupe: CGRect?) {
            let label = PixelMeasureLayout.label(beside: pointer, size: CGSize(width: 180, height: 17),
                                                 in: viewport, avoiding: [finished])
            return (label, PixelMeasureLayout.loupe(beside: pointer, in: bounds, avoiding: [finished, label]))
        }
        let sol = place(CGPoint(x: 295, y: 330))
        #expect(sol.loupe == CGRect(x: 110, y: 145, width: 175, height: 175))
        var shown = 0, checked = 0
        for x in stride(from: CGFloat(0), through: 712, by: 8) {
            for y in stride(from: CGFloat(66), through: 580, by: 8) {
                let placed = place(CGPoint(x: x, y: y))
                checked += 1
                guard let loupe = placed.loupe else { continue }
                shown += 1
                let reach = hypot(max(loupe.minX - x, 0, x - loupe.maxX), max(loupe.minY - y, 0, y - loupe.maxY))
                #expect(!loupe.intersects(finished) && !loupe.intersects(placed.label) && bounds.contains(loupe)
                        && !(loupe.minX < x && x < loupe.maxX) && !(loupe.minY < y && y < loupe.maxY)
                        && reach <= PixelMeasureLayout.loupeReach,
                        "pointer (\(x), \(y))")
            }
        }
        // It hides only where the one side with room is the reading's, within
        // reach: 89% shows in this small viewport with the reading in its middle.
        #expect(shown * 100 > checked * 85, "\(shown) of \(checked)")
        // Around the reading itself it still shows.
        for pointer in [CGPoint(x: 365, y: 259), CGPoint(x: 300, y: 300), CGPoint(x: 430, y: 270)] {
            #expect(place(pointer).loupe != nil, "pointer \(pointer)")
        }
        // A label flips at the viewport's right and bottom edges.
        #expect(PixelMeasureLayout.label(beside: CGPoint(x: 700, y: 570), size: CGSize(width: 110, height: 17), in: viewport)
            == CGRect(x: 580, y: 543, width: 110, height: 17))
    }

    /// The loupe hides once the canvas shows an image pixel 7 display pixels
    /// wide, at the same editor zoom on a 1x and a 2x display, up to the
    /// viewport's own maximum (Sol's review: on 2x it never hid).
    @Test func loupeHidesAtTheSameZoomOnBothScales() {
        for scale: CGFloat in [1, 2] {
            let layout = AnnotationCanvasViewport.Layout(
                canvasSize: CGSize(width: 1655, height: 1106), viewportSize: CGSize(width: 712, height: 580),
                displayScale: scale, fitInsets: .zero)
            // The viewport's scale is points per image pixel; its zoom is that times the display scale.
            func shows(zoom: CGFloat) -> Bool {
                PixelMeasureLayout.showsLoupe(pointsPerPixel: zoom / 100 / scale, displayScale: scale)
            }
            #expect(!PixelMeasureLayout.showsLoupe(pointsPerPixel: layout.scaleLimits.upperBound, displayScale: scale))
            #expect(!shows(zoom: 700) && shows(zoom: 690) && shows(zoom: 100) && shows(zoom: 10))
        }
    }
}

import AppKit
import CoreGraphics
import CoreImage
import CoreImage.CIFilterBuiltins
import Foundation

/// Draws a document's shapes into a `CGContext`.
///
/// The canvas and the exporter both come through here, differing only in the transform they pass
/// and the resolution of the screenshot they hand over - which is what makes the preview a true
/// reduction of the export rather than a second implementation that happens to agree.
///
/// Three passes, in this order:
///  1. Redactions, which transform screenshot pixels and so must sit under everything.
///  2. The spotlight: one dimming layer over the image with a hole punched per highlight shape.
///  3. Every other shape, in z-order.
enum AnnoShapeDrawing {
    /// Everything a draw needs to know about where the page sits and what it is drawn over.
    struct Target {
        /// Page space -> context space.
        var transform: CGAffineTransform
        /// The image's extent in page units.
        var pageSize: CGSize
        /// The pixels currently under a context-space rect, for redactions to process.
        ///
        /// A closure rather than an image because the two callers sample different things: the
        /// canvas hands back a crop of the screenshot, while the exporter snapshots the composed
        /// context so a blur picks up the background behind a transparent screenshot too.
        var sample: ((CGRect) -> CGImage?)?
        /// Clip applied to the spotlight layer, so it follows a rounded screenshot frame.
        var spotlightClip: CGPath?
        /// True for the canvas, whose `NSView` is flipped, false for the export bitmap. Core
        /// Graphics lays an image into the rect it is given the same way up either way, so the
        /// flipped case has to invert it back.
        var isFlippedContext = false
        var redactionPreviewCache: AnnoRedactionPreviewCache? = nil
        /// Preview screenshot pixels sampled directly for cached redaction tiles,
        /// so viewport moves and animations reuse processed tiles without
        /// re-running Core Image on every frame.
        var redactionSource: CGImage? = nil
        /// Pixels `sample` returns per page pixel. Redaction strength is measured in page pixels,
        /// so a canvas sampling a downscaled preview blurs and pixelates by proportionally less
        /// and shows what the full-resolution export will produce. A pixelate block can't be
        /// smaller than one sampled pixel, so on extremely downscaled previews (1200x57600 at a
        /// 0.05 scale) the canvas shows coarser blocks than the export.
        var sampleScale: CGFloat = 1
        /// Decoded base pixels, never the composed canvas or another annotation.
        var fullResolutionSource: CGImage? = nil
        var magnifierPreviewCache: AnnoMagnifierPreviewCache? = nil
        /// The canvas's pixels were purged and are being decoded again: reading them would hold the main thread until
        /// they are back. Cached tiles still draw; what isn't cached stays covered, and the canvas draws again after.
        var awaitsPixels = false
        /// Pasted pictures' decoded pixels, by asset ID (sd-eec).
        var images: [String: CGImage] = [:]

        var pageRect: CGRect { CGRect(origin: .zero, size: pageSize) }
    }


    static func draw(
        _ document: AnnoDocument,
        in context: CGContext,
        target: Target,
        skipping skipped: Set<AnnoShapeID> = []
    ) {
        let shapes = document.shapes.filter { !skipped.contains($0.id) }
        let magnifierSource = shapes.contains { if case .magnifier = $0.kind { return true }; return false }
            ? redactedMagnifierSource(document, target: target) : nil

        for shape in shapes where shape.isRedaction {
            drawRedaction(shape, document: document, in: context, target: target)
        }

        // Pasted pictures lie on the screenshot, under the spotlight and every annotation (sd-zt9e).
        for shape in shapes where shape.imageProps != nil {
            drawShape(shape, document: document, in: context, target: target)
        }

        drawSpotlight(shapes.filter { $0.isHighlight }, in: context, target: target)

        for shape in shapes where !shape.isRedaction && !shape.isHighlight && shape.imageProps == nil {
            drawShape(shape, document: document, in: context, target: target, magnifierSource: magnifierSource)
        }
    }

    // MARK: - One shape

    static func drawShape(
        _ shape: AnnoShape,
        document: AnnoDocument,
        in context: CGContext,
        target: Target,
        magnifierSource: CGImage? = nil
    ) {
        let elements = document.renderElements(shape.id)
        guard !elements.isEmpty else { return }

        context.saveGState()
        context.concatenate(shape.pageTransform.cgAffineTransform.concatenating(target.transform))
        if shape.opacity < 1 { context.setAlpha(shape.opacity) }

        for element in elements {
            switch element.content {
            case let .path(path), let .glyphs(path):
                if let fill = element.fill {
                    context.addPath(path)
                    context.setFillColor(fill.cgColor)
                    context.fillPath(using: element.usesEvenOddFill ? .evenOdd : .winding)
                }
                if let stroke = element.stroke {
                    context.addPath(path)
                    context.setStrokeColor(stroke.cgColor)
                    context.setLineWidth(element.strokeWidth)
                    context.setLineCap(.round)
                    context.setLineJoin(.round)
                    if element.dashes.isEmpty {
                        context.setLineDash(phase: 0, lengths: [])
                    } else {
                        context.setLineDash(phase: element.dashPhase, lengths: element.dashes)
                    }
                    context.strokePath()
                    context.setLineDash(phase: 0, lengths: [])
                }
            case let .numbered(props):
                drawNumbered(props, in: context)
            case let .magnifier(props):
                drawMagnifier(props, shape: shape, source: magnifierSource, in: context, pageSize: target.pageSize)
            case let .image(props):
                drawImage(props, image: target.images[props.assetID], in: context)
            case let .highlighterBand(band):
                if let fill = element.fill {
                    drawHighlighterBand(band, color: fill, shapeOpacity: shape.opacity, in: context)
                }
            case .redaction, .spotlight:
                // Handled by their own passes, which need the screenshot underneath.
                break
            }
        }
        context.restoreGState()
    }

    /// A label being typed into is skipped and its overlay draws the text. A label with a tail is
    /// drawn here whole, box and tail as one path: drawn by two layers, the box by the overlay and
    /// the tail here, their antialiased edges left a lighter seam at the join (sd-uwv5). A label
    /// without a tail keeps its box in the overlay.
    static func drawEditingTail(_ shape: AnnoShape, in context: CGContext, target: Target) {
        guard let props = shape.textProps, let tail = TextMeasure.tailPath(props) else { return }
        context.saveGState()
        context.concatenate(shape.pageTransform.cgAffineTransform.concatenating(target.transform))
        if shape.opacity < 1 { context.setAlpha(shape.opacity) }
        context.addPath(TextMeasure.boxPath(props).union(tail))
        context.setFillColor(props.swatch.nsColor.cgColor)
        context.fillPath()
        context.restoreGState()
    }

    // MARK: - Highlighter band

    /// Composites one band through a tight transparency layer at its swatch opacity so the middle
    /// stays uniform with no internal seam while both chisel ends feather softly, and overlapping
    /// bands layer over one another cleanly.
    private static func drawHighlighterBand(
        _ band: HighlighterBand,
        color: NSColor,
        shapeOpacity: Double,
        in context: CGContext
    ) {
        let alpha = color.alphaComponent * shapeOpacity
        guard alpha > 0 else { return }
        let gray = CGColorSpaceCreateDeviceGray()
        let fadeColors = [
            CGColor(colorSpace: gray, components: [0, 0.0])!,
            CGColor(colorSpace: gray, components: [0, 0.25])!,
            CGColor(colorSpace: gray, components: [0, 0.88])!,
        ] as CFArray
        let locations: [CGFloat] = [0.0, 0.45, 1.0]

        context.saveGState()
        context.setAlpha(alpha)
        context.beginTransparencyLayer(in: band.bounds, auxiliaryInfo: nil)

        context.addPath(band.bodyPath)
        context.setFillColor(color.withAlphaComponent(1).cgColor)
        context.fillPath()

        context.setBlendMode(.destinationOver)
        context.addPath(band.fringePath)
        context.setFillColor(color.withAlphaComponent(0.45).cgColor)
        context.fillPath()

        if let gradient = CGGradient(colorsSpace: gray, colors: fadeColors, locations: locations) {
            context.setBlendMode(.destinationOut)
            context.drawLinearGradient(gradient, start: band.endFadeFrom, end: band.endFadeTo, options: [.drawsAfterEndLocation])
            context.drawLinearGradient(gradient, start: band.startFadeFrom, end: band.startFadeTo, options: [.drawsAfterEndLocation])
        }

        context.endTransparencyLayer()
        context.restoreGState()
    }

    // MARK: - Pasted image

    /// The picture fills its box. Page space is y-down, so it's flipped upright there, as the
    /// magnifier draws its source; that holds for the flipped canvas and the export alike.
    private static func drawImage(_ props: ImageProps, image: CGImage?, in context: CGContext) {
        let rect = CGRect(x: 0, y: 0, width: props.w, height: props.h)
        guard let image else {
            // Pixels missing from the sidecar: a grey box, so the shape can still be seen and removed.
            context.setFillColor(CGColor(gray: 0.5, alpha: 0.5))
            context.fill(rect)
            return
        }
        context.saveGState()
        context.translateBy(x: 0, y: props.h)
        context.scaleBy(x: 1, y: -1)
        context.interpolationQuality = .high
        context.draw(image, in: rect)
        context.restoreGState()
    }

    // MARK: - Numbered callout

    /// Use the existing redaction pass on the base alone, before any vector marks or loupes.
    private static func redactedMagnifierSource(_ document: AnnoDocument, target: Target) -> CGImage? {
        guard let source = target.fullResolutionSource,
              CGFloat(source.width) == target.pageSize.width,
              CGFloat(source.height) == target.pageSize.height else { return nil }
        let redactions = document.shapes.filter { $0.isRedaction }
        guard !redactions.isEmpty else { return target.awaitsPixels ? nil : source }
        let render = { () -> CGImage? in
            guard !target.awaitsPixels else { return nil }
            let space = source.colorSpace.flatMap { $0.model == .rgb ? $0 : nil } ?? CGColorSpaceCreateDeviceRGB()
            guard let clean = CGContext(data: nil, width: source.width, height: source.height,
                bitsPerComponent: 8, bytesPerRow: 0, space: space,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
            clean.draw(source, in: target.pageRect)
            let cleanTarget = Target(
                transform: CGAffineTransform(a: 1, b: 0, c: 0, d: -1, tx: 0, ty: target.pageSize.height),
                pageSize: target.pageSize,
                sample: { rect in
                    clean.makeImage()?.cropping(to: CGRect(x: rect.minX, y: target.pageSize.height - rect.maxY,
                        width: rect.width, height: rect.height).integral)
                }, spotlightClip: nil
            )
            for shape in redactions { drawRedaction(shape, document: document, in: clean, target: cleanTarget) }
            return clean.makeImage()
        }
        if let cache = target.magnifierPreviewCache { return cache.image(source: source, redactions: redactions, render: render) }
        return render()
    }

    private static func drawMagnifier(_ props: MagnifierProps, shape: AnnoShape, source: CGImage?,
        in context: CGContext, pageSize: CGSize) {
        guard props.isValid else { return }
        let ring = props.path(props.ringRect), loupe = props.path(props.loupeRect)
        context.setStrokeColor(props.swatch.nsColor.cgColor)
        context.setLineWidth(props.strokeWidth)
        context.setLineCap(.round)
        context.saveGState()
        let outside = CGMutablePath()
        outside.addRect(props.ringRect.union(props.loupeRect).insetBy(dx: -props.strokeWidth, dy: -props.strokeWidth))
        outside.addPath(ring); outside.addPath(loupe)
        context.addPath(outside); context.clip(using: .evenOdd)
        context.move(to: props.ring.cgPoint); context.addLine(to: props.loupe.cgPoint); context.strokePath()
        context.restoreGState()

        context.saveGState()
        context.addPath(loupe); context.clip()
        // Missing pixels, including a source being reloaded after crop/undo, fail closed.
        context.setFillColor(CGColor(gray: 0.5, alpha: 1)); context.fill(props.loupeRect)
        if let source {
            let mapping = CGAffineTransform(translationX: props.loupe.x, y: props.loupe.y)
                .scaledBy(x: props.zoom, y: props.zoom).translatedBy(x: -props.ring.x, y: -props.ring.y)
            context.concatenate(mapping)
            context.concatenate(shape.pageTransform.inverse.cgAffineTransform)
            context.translateBy(x: 0, y: pageSize.height); context.scaleBy(x: 1, y: -1)
            context.interpolationQuality = .none
            context.draw(source, in: CGRect(origin: .zero, size: pageSize))
        }
        context.restoreGState()
        context.addPath(ring); context.strokePath()
        context.addPath(loupe); context.strokePath()
    }

    private static func drawNumbered(_ props: NumberedProps, in context: CGContext) {
        let outlineWidth = Swift.max(1, props.diameter * 0.055)
        let outline = props.outlinePath

        context.setFillColor(props.swatch.nsColor.cgColor)
        context.addPath(outline); context.fillPath()
        // The ring runs just inside the edge of the whole outline: a stroke twice its width,
        // clipped to the shape.
        context.saveGState()
        context.addPath(outline); context.clip()
        context.setStrokeColor(props.swatch.numberedCircleOutlineNSColor.cgColor)
        context.setLineWidth(outlineWidth * 2)
        context.setLineJoin(.round)
        context.addPath(outline); context.strokePath()
        context.restoreGState()

        // The digits go through the same glyph-outline path text uses, so a rotated callout's
        // number rotates with it and needs no flipped graphics context.
        let text = String(props.value)
        var textProps = TextProps()
        textProps.text = text
        textProps.swatch = props.swatch
        textProps.fontSize = props.diameter * numberedFontScale(digits: text.count)
        textProps.fontFamily = .pro
        textProps.isBold = true
        textProps.align = .start

        let path = TextMeasure.glyphPath(textProps)
        let glyphBounds = path.boundingBoxOfPath
        var transform = CGAffineTransform(
            // Centre the visible outlines rather than their TextKit line box. The line box carries
            // asymmetric ascent/descent padding, which makes digits appear slightly low.
            translationX: props.diameter / 2 - glyphBounds.midX,
            y: props.diameter / 2 - glyphBounds.midY
        )
        guard let positioned = path.copy(using: &transform) else { return }
        context.addPath(positioned)
        context.setFillColor(props.swatch.numberedCircleTextNSColor.cgColor)
        context.fillPath(using: .winding)
    }

    private static func numberedFontScale(digits: Int) -> Double {
        if digits <= 2 { return 0.54 }
        if digits == 3 { return 0.44 }
        return 0.34
    }

    // MARK: - Spotlight

    private static func drawSpotlight(_ shapes: [AnnoShape], in context: CGContext, target: Target) {
        guard !shapes.isEmpty else { return }

        context.saveGState()
        if let clip = target.spotlightClip {
            context.addPath(clip)
            context.clip()
        } else {
            context.clip(to: target.pageRect.applying(target.transform))
        }

        context.beginTransparencyLayer(auxiliaryInfo: nil)
        context.setBlendMode(.normal)
        context.setFillColor(
            NSColor.black.withAlphaComponent(AnnotationHighlightMetrics.overlayOpacity).cgColor
        )
        context.fill(target.pageRect.applying(target.transform))

        context.saveGState()
        context.setBlendMode(.clear)
        for shape in shapes {
            guard case let .highlight(props) = shape.kind else { continue }
            var transform = shape.pageTransform.cgAffineTransform.concatenating(target.transform)
            // Built with the transform baked in, so a rotated highlight punches a rotated hole.
            context.addPath(CGPath(
                rect: CGRect(x: 0, y: 0, width: props.w, height: props.h),
                transform: &transform
            ))
            context.fillPath()
        }
        context.restoreGState()

        context.endTransparencyLayer()
        context.restoreGState()
    }

    // MARK: - Redaction

    private static func drawRedaction(
        _ shape: AnnoShape,
        document: AnnoDocument,
        in context: CGContext,
        target: Target
    ) {
        guard case let .redaction(props) = shape.kind,
              target.sample != nil || target.redactionPreviewCache != nil else { return }

        // Sample the axis-aligned bounding box, process it upright, then lay it
        // back down clipped to the shape's own rotated rect. A rotated blur then blurs the pixels
        // it actually covers rather than smearing along the screen axes.
        let localRect = CGRect(x: 0, y: 0, width: props.w, height: props.h)
        let full = shape.pageTransform.cgAffineTransform.concatenating(target.transform)
        let contextBounds = localRect.applying(full).integral
        guard contextBounds.width >= 1, contextBounds.height >= 1 else { return }

        let processed: CGImage?
        let drawRect: CGRect
        if let cache = target.redactionPreviewCache {
            if let source = target.redactionSource,
               target.pageSize.width > 0, target.pageSize.height > 0 {
                let sx = CGFloat(source.width) / target.pageSize.width
                let sy = CGFloat(source.height) / target.pageSize.height
                let pageBounds = localRect.applying(shape.pageTransform.cgAffineTransform)
                let sourceBounds = CGRect(
                    x: pageBounds.minX * sx,
                    y: pageBounds.minY * sy,
                    width: pageBounds.width * sx,
                    height: pageBounds.height * sy
                ).integral.intersection(CGRect(x: 0, y: 0, width: source.width, height: source.height))
                if sourceBounds.width >= 1, sourceBounds.height >= 1 {
                    processed = cache.image(kind: props.kind.rawValue, density: props.density, bounds: sourceBounds) {
                        guard !target.awaitsPixels, let sampled = source.cropping(to: sourceBounds) else { return nil }
                        return autoreleasepool {
                            switch props.kind {
                            case .blur:
                                let (working, tileScale) = boundedPreviewTile(sampled, maxBytes: cache.maxTileBytes)
                                return blurred(working, density: props.density, scale: target.sampleScale * tileScale)
                            case .pixelate:
                                return pixelated(
                                    sampled,
                                    density: props.density,
                                    scale: target.sampleScale,
                                    maxBytes: cache.maxTileBytes
                                )
                            }
                        }
                    }
                    drawRect = CGRect(
                        x: sourceBounds.minX / sx,
                        y: sourceBounds.minY / sy,
                        width: sourceBounds.width / sx,
                        height: sourceBounds.height / sy
                    ).applying(target.transform)
                } else {
                    processed = nil
                    drawRect = contextBounds
                }
            } else {
                processed = nil
                drawRect = contextBounds
            }
        } else if let sample = target.sample {
            processed = {
                guard let sampled = sample(contextBounds) else { return nil as CGImage? }
                return autoreleasepool {
                    switch props.kind {
                    case .blur: blurred(sampled, density: props.density, scale: target.sampleScale)
                    case .pixelate: pixelated(sampled, density: props.density, scale: target.sampleScale)
                    }
                }
            }()
            drawRect = contextBounds
        } else {
            processed = nil
            drawRect = contextBounds
        }
        context.saveGState()
        context.concatenate(full)
        context.clip(to: localRect)
        // Back to context space, where the sampled rect is axis-aligned.
        context.concatenate(full.inverted())
        // Fail closed: cover the screenshot under the redaction - inside its frame, as the
        // spotlight clips it - before laying the tile down. A tile that couldn't be sampled or
        // processed then leaves the cover, and one whose blocks averaged the screenshot with
        // transparent margin past its edge can't let the original show through. Off the
        // screenshot, and outside a rounded frame's corners, there is nothing to hide.
        context.saveGState()
        if let frame = target.spotlightClip {
            context.addPath(frame)
            context.clip()
        } else {
            context.clip(to: target.pageRect.applying(target.transform))
        }
        context.setFillColor(CGColor(gray: 0.5, alpha: 1))
        context.fill(contextBounds)
        context.restoreGState()
        guard let processed else {
            context.restoreGState()
            return
        }
        context.interpolationQuality = props.kind == .pixelate ? .none : .high
        if target.isFlippedContext {
            context.translateBy(x: 0, y: drawRect.midY)
            context.scaleBy(x: 1, y: -1)
            context.translateBy(x: 0, y: -drawRect.midY)
        }
        context.draw(processed, in: drawRect)
        context.restoreGState()
    }

    /// Bounds an oversized preview tile before filtering so the resulting
    /// bitmap fits in `AnnoRedactionPreviewCache`, returning the tile and its
    /// linear scale relative to `image` so blur radii match full resolution.
    private static func boundedPreviewTile(_ image: CGImage, maxBytes: Int) -> (CGImage, CGFloat) {
        let bytesPerPixel = Swift.max(4, (image.bitsPerPixel + 7) / 8)
        let alignedRowBytes = ((image.width * bytesPerPixel) + 63) & ~63
        guard alignedRowBytes * image.height > maxBytes else {
            return (image, 1)
        }
        // Output is 8-bit RGBA (4 bytes/pixel); leave room for row alignment.
        let rawRGBA = Double(image.width) * Double(image.height) * 4.0
        let scale = Swift.min(1.0, (Double(maxBytes) / Swift.max(rawRGBA, 1.0)).squareRoot())
        let width = Swift.max(1, Int((Double(image.width) * scale).rounded(.down)))
        let height = Swift.max(1, Int((Double(image.height) * scale).rounded(.down)))
        let space = image.colorSpace.flatMap { $0.model == .rgb ? $0 : nil } ?? CGColorSpaceCreateDeviceRGB()
        guard let down = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: space,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return (image, 1)
        }
        down.interpolationQuality = .medium
        down.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        guard let scaled = down.makeImage() else { return (image, 1) }
        let linearScale = (CGFloat(width) / CGFloat(image.width) + CGFloat(height) / CGFloat(image.height)) / 2
        return (scaled, linearScale)
    }

    private static func blurred(_ image: CGImage, density: Double, scale: CGFloat) -> CGImage? {
        let input = CIImage(cgImage: image)
        let filter = CIFilter.gaussianBlur()
        filter.inputImage = input.clampedToExtent()
        filter.radius = Float(RedactionImageProcessor.blurRadius(for: CGFloat(density)) * scale)
        guard let output = filter.outputImage else { return nil }
        return EditorCIContext.shared.createCGImage(output, from: input.extent)
    }

    private static func pixelated(
        _ image: CGImage,
        density: Double,
        scale: CGFloat,
        maxBytes: Int? = nil
    ) -> CGImage? {
        let block = Swift.max(1, RedactionImageProcessor.pixelBlockSize(for: CGFloat(density)) * scale)
        var lowWidth = Swift.max(1, Int(CGFloat(image.width) / block))
        var lowHeight = Swift.max(1, Int(CGFloat(image.height) / block))
        if let maxBytes {
            let rawRGBA = Double(lowWidth) * Double(lowHeight) * 4.0
            if rawRGBA > Double(maxBytes) {
                let shrink = (Double(maxBytes) / rawRGBA).squareRoot()
                lowWidth = Swift.max(1, Int((Double(lowWidth) * shrink).rounded(.down)))
                lowHeight = Swift.max(1, Int((Double(lowHeight) * shrink).rounded(.down)))
            }
        }
        let space = image.colorSpace.flatMap { $0.model == .rgb ? $0 : nil } ?? CGColorSpaceCreateDeviceRGB()
        guard let low = CGContext(
            data: nil,
            width: lowWidth,
            height: lowHeight,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: space,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }
        low.interpolationQuality = .medium
        low.draw(image, in: CGRect(x: 0, y: 0, width: lowWidth, height: lowHeight))
        return low.makeImage()
    }
}

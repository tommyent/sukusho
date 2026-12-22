import CoreGraphics
import CoreVideo
import Foundation
import ImageIO
import IOSurface
import Testing

/// The editor's and backdrops' pixels in a purgeable IOSurface (`PurgeableIOSurface`): BGRA byte order and padded
/// rows, the colour space carried to Core Animation, volatile only while no holder is visible, refilled in place
/// after a purge, and a giant capture drawn straight to the preview's size.
///
/// Memory pressure on the Mac running these can really take a surface that a test has let go volatile, so they check
/// that it is no longer held, not that its pixels are still there.
struct PurgeableIOSurfaceTests {
    private static let sRGB = CGColorSpace(name: CGColorSpace.sRGB)!
    private static let displayP3 = CGColorSpace(name: CGColorSpace.displayP3)!

    /// Straight RGBA pixels, `width` wide, row 0 on top.
    private func image(_ pixels: [[UInt8]], width: Int, space: CGColorSpace = sRGB) throws -> CGImage {
        let height = pixels.count / width
        let context = try #require(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
            bytesPerRow: width * 4, space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        let bytes = context.data!.assumingMemoryBound(to: UInt8.self)
        for (i, p) in pixels.enumerated() {
            let a = Int(p[3])
            // Premultiplied, as the context stores it; CGImage rows are top first in memory.
            for c in 0..<3 { bytes[i * 4 + c] = UInt8((Int(p[c]) * a + 127) / 255) }
            bytes[i * 4 + 3] = p[3]
        }
        return try #require(context.makeImage())
    }

    private func rgba(_ image: CGImage, space: CGColorSpace) -> [UInt8] {
        let context = CGContext(data: nil, width: image.width, height: image.height, bitsPerComponent: 8,
            bytesPerRow: image.width * 4, space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        return Array(UnsafeBufferPointer(start: context.data!.assumingMemoryBound(to: UInt8.self),
                                         count: image.width * image.height * 4))
    }

    private func writePNG(width: Int, height: Int, orientation: Int = 1) throws -> URL {
        let context = try #require(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
            bytesPerRow: 0, space: Self.sRGB, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(CGColor(srgbRed: 1, green: 0, blue: 0, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width / 2, height: height))
        context.setFillColor(CGColor(srgbRed: 0, green: 0, blue: 1, alpha: 1))
        context.fill(CGRect(x: width / 2, y: 0, width: width - width / 2, height: height))
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("surface-\(UUID()).png")
        let writer = try #require(CGImageDestinationCreateWithURL(url as CFURL, "public.png" as CFString, 1, nil))
        CGImageDestinationAddImage(writer, try #require(context.makeImage()),
                                   [kCGImagePropertyOrientation: orientation] as CFDictionary)
        #expect(CGImageDestinationFinalize(writer))
        return url
    }

    @Test func pixelsAreBGRAInPaddedRowsAndReadBackExactly() throws {
        // 17 wide: 68 bytes a row, which IOSurface pads.
        let colors: [[UInt8]] = [[255, 0, 0, 255], [0, 255, 0, 255], [0, 0, 255, 255], [30, 60, 90, 255]]
        let pixels = (0..<(17 * 3)).map { colors[$0 % colors.count] }
        let buffer = try #require(PixelBuffer(image: image(pixels, width: 17)))
        #expect(buffer.surface.bytesPerRow >= 17 * 4)
        #expect(IOSurfaceGetPixelFormat(buffer.surface.surface) == kCVPixelFormatType_32BGRA)
        for y in 0..<3 {
            for x in 0..<17 {
                let p = pixels[y * 17 + x]
                #expect(buffer.color(x: x, y: y) == PixelColor(red: p[0], green: p[1], blue: p[2], alpha: p[3]))
            }
        }
        // In memory: blue, green, red, alpha. Pixel (0, 1) is the 17th, colors[1], green.
        let raw = buffer.surface.withBytes { base in
            Array(UnsafeBufferPointer(start: base.advanced(by: buffer.surface.bytesPerRow)
                .assumingMemoryBound(to: UInt8.self), count: 4))
        }
        #expect(raw == [0, 255, 0, 255])
        #expect(buffer.color(x: 17, y: 0) == nil && buffer.color(x: 0, y: 3) == nil)
    }

    @Test func translucentPixelsReadStraight() throws {
        let buffer = try #require(PixelBuffer(image: image([[200, 100, 50, 128], [0, 0, 0, 0]], width: 2)))
        let half = try #require(buffer.color(x: 0, y: 0))
        #expect(half.alpha == 128)
        #expect(abs(Int(half.red) - 200) <= 2 && abs(Int(half.green) - 100) <= 2 && abs(Int(half.blue) - 50) <= 2)
        #expect(buffer.color(x: 1, y: 0) == PixelColor(red: 0, green: 0, blue: 0, alpha: 0))
    }

    @Test func colourSpaceTravelsWithTheSurface() throws {
        for space in [Self.sRGB, Self.displayP3] {
            let source = try image([[255, 0, 0, 255], [10, 200, 30, 255]], width: 2, space: space)
            let buffer = try #require(PixelBuffer(image: source))
            #expect(CFEqual(buffer.surface.colorSpace, space))
            #expect(CFEqual(buffer.image.colorSpace, space))
            // What Core Animation reads: the serialized space and the ICC profile.
            let list = try #require(IOSurfaceCopyValue(buffer.surface.surface, kIOSurfaceColorSpace))
            #expect(CGColorSpace(propertyListPlist: list).map { CFEqual($0, space) } == true)
            #expect(IOSurfaceCopyValue(buffer.surface.surface, kIOSurfaceICCProfile) as? Data == space.copyICCData() as Data?)
            // No conversion on the way in: drawn back in the source's own space, the same bytes.
            #expect(rgba(buffer.image, space: space) == rgba(source, space: space))
        }
        // The readout is still sRGB: Display P3's red is beyond sRGB, so it clamps to pure red.
        let p3 = try #require(PixelBuffer(image: image([[255, 0, 0, 255]], width: 1, space: Self.displayP3)))
        #expect(p3.color(x: 0, y: 0) == PixelColor(red: 255, green: 0, blue: 0, alpha: 255))
    }

    @Test func purgedSurfaceIsRefilledInPlaceWhenSeenAgain() throws {
        let source = try image([[12, 34, 56, 255], [78, 90, 123, 255]], width: 2)
        let surface = try #require(PurgeableIOSurface(copying: source))
        let refills = Counter()
        surface.refill = { surface in
            refills.add()
            return surface.fill(with: source)
        }
        #expect(!surface.holderBecameVisible(), "a fresh surface is intact")
        surface.holderBecameHidden()
        #expect(surface.setPurgeable(PurgeableIOSurface.keepCurrent) != PurgeableIOSurface.nonVolatile)
        // Covered and not purged: back at once, nothing decoded.
        let takenMeanwhile = surface.holderBecameVisible()
        #expect(refills.count == 0)
        #expect(surface.setPurgeable(PurgeableIOSurface.keepCurrent) == PurgeableIOSurface.nonVolatile)
        if takenMeanwhile { surface.refillIfPending() }
        let before = refills.count
        // Covered and purged, as under memory pressure.
        surface.holderBecameHidden()
        surface.setPurgeable(PurgeableIOSurface.empty)
        #expect(surface.holderBecameVisible() && surface.isRefillPending, "a purged surface asks for its pixels")
        #expect(refills.count == before)
        surface.refillIfPending()
        #expect(!surface.isRefillPending)
        #expect(refills.count == before + 1)
        #expect(rgba(surface.image, space: Self.sRGB) == rgba(source, space: Self.sRGB))
        #expect(surface.setPurgeable(PurgeableIOSurface.keepCurrent) == PurgeableIOSurface.nonVolatile)
    }

    /// A refill that fails once (the file was briefly unreadable) used to count as done: the surface stayed blank for
    /// the rest of the visit. It counts as no new pixels and is tried again the next time the surface is seen or read.
    @Test func aFailedRefillIsTriedAgain() throws {
        let source = try image([[12, 34, 56, 255], [78, 90, 123, 255]], width: 2)
        for seenAgain in [true, false] {
            let surface = try #require(PurgeableIOSurface(copying: source))
            let refills = Counter()
            surface.refill = { surface in
                refills.add()
                return refills.count > 1 && surface.fill(with: source)
            }
            surface.holderBecameVisible()
            surface.holderBecameHidden()
            surface.setPurgeable(PurgeableIOSurface.empty)
            let generation = surface.currentRefillGeneration
            surface.holderBecameVisible()
            surface.refillIfPending()
            #expect(surface.currentRefillGeneration == generation, "nothing was decoded, so there are no new pixels")
            surface.withBytes { _ in }
            #expect(refills.count == 1, "a read on screen doesn't try the file again each time")
            surface.holderBecameHidden()
            if seenAgain {
                surface.holderBecameVisible()
                surface.refillIfPending()
            } else {
                surface.withBytes { _ in }
            }
            #expect(refills.count == 2)
            #expect(surface.currentRefillGeneration == generation &+ 1)
            #expect(rgba(surface.image, space: Self.sRGB) == rgba(source, space: Self.sRGB))
        }
    }

    @Test func sharedSurfaceIsVolatileOnlyWhenNoHolderIsVisible() throws {
        let surface = try #require(PurgeableIOSurface(copying: image([[1, 2, 3, 255]], width: 1)))
        func state() -> UInt32 { surface.setPurgeable(PurgeableIOSurface.keepCurrent) }
        surface.holderBecameVisible()
        surface.holderBecameVisible()
        #expect(surface.visibleHolderCount == 2)
        surface.holderBecameHidden()
        #expect(state() == PurgeableIOSurface.nonVolatile, "one window still shows it")
        surface.holderBecameHidden()
        #expect(state() != PurgeableIOSurface.nonVolatile && surface.visibleHolderCount == 0)
        surface.holderBecameHidden()
        #expect(surface.visibleHolderCount == 0, "an extra hide doesn't go below zero")
        surface.holderBecameVisible()
        #expect(state() == PurgeableIOSurface.nonVolatile)
    }

    @Test func giantCaptureIsDrawnStraightToThePreviewSize() throws {
        let url = try writePNG(width: 3000, height: 6000)
        defer { try? FileManager.default.removeItem(at: url) }
        let image = try #require(ScreenshotImageLoader.editorImage(at: url, downscalesLarge: true, pixelLimit: 1_000_000))
        #expect(image.pixels == nil && image.isDownscaled)
        #expect(image.size == CGSize(width: 3000, height: 6000))
        #expect(image.surface.width == 2880 && image.surface.height == 5760)
        #expect(image.preview === image.surface.image)
        let preview = PixelBuffer(surface: image.surface)
        #expect(preview.color(x: 10, y: 10) == PixelColor(red: 255, green: 0, blue: 0))
        #expect(preview.color(x: 2870, y: 5750) == PixelColor(red: 0, green: 0, blue: 255))

        // A purge while covered decodes the file again, into the same surface.
        image.surface.setPurgeable(PurgeableIOSurface.empty)
        #expect(image.surface.holderBecameVisible())
        image.surface.refillIfPending()
        #expect(preview.color(x: 10, y: 10) == PixelColor(red: 255, green: 0, blue: 0))
        #expect(preview.color(x: 2870, y: 5750) == PixelColor(red: 0, green: 0, blue: 255))
    }

    @Test func turnedGiantCaptureIsUpright() throws {
        // Orientation 6: a quarter turn clockwise, so the red left half ends up on top.
        let url = try writePNG(width: 6000, height: 3000, orientation: 6)
        defer { try? FileManager.default.removeItem(at: url) }
        let image = try #require(ScreenshotImageLoader.editorImage(at: url, downscalesLarge: true, pixelLimit: 1_000_000))
        #expect(image.size == CGSize(width: 3000, height: 6000) && image.orientation == 6)
        #expect(image.surface.width == 2880 && image.surface.height == 5760)
        let preview = PixelBuffer(surface: image.surface)
        #expect(preview.color(x: 1440, y: 20)?.red == 255)
        #expect(preview.color(x: 1440, y: 5740)?.blue == 255)
    }

    @Test func fullResolutionCaptureRefillsFromItsFile() throws {
        let url = try writePNG(width: 40, height: 20)
        defer { try? FileManager.default.removeItem(at: url) }
        let image = try #require(ScreenshotImageLoader.editorImage(at: url, downscalesLarge: true))
        let pixels = try #require(image.pixels)
        #expect(pixels.surface === image.surface && image.preview === pixels.image)
        image.surface.setPurgeable(PurgeableIOSurface.empty)
        #expect(image.surface.holderBecameVisible())
        image.surface.refillIfPending()
        #expect(pixels.color(x: 1, y: 1) == PixelColor(red: 255, green: 0, blue: 0))
        #expect(pixels.color(x: 38, y: 18) == PixelColor(red: 0, green: 0, blue: 255))
    }

    @Test func backdropIsHeldInASurface() async throws {
        let url = try writePNG(width: 64, height: 32)
        defer { try? FileManager.default.removeItem(at: url) }
        let lease = AnnotationWallpaperPreviewCache.beginUse()
        let loaded = try #require(await AnnotationWallpaperPreviewCache.shared.heldImage(for: url, maxPixelSize: 64))
        let surface = try #require(loaded.surface)
        #expect(loaded.image === surface.image && surface.width == 64 && surface.height == 32)
        let again = try #require(await AnnotationWallpaperPreviewCache.shared.heldImage(for: url, maxPixelSize: 64))
        #expect(again.surface === surface, "a second window shares the one surface")
        withExtendedLifetime((lease, loaded.hold, again.hold)) {}
    }

    /// The ⌃⌘V popup's compact decode is a surface too, and one already held at full size is shared with it.
    @Test func compactPopupBackdropIsASurfaceAndSharesAHeldFullOne() async throws {
        let url = try writePNG(width: 64, height: 32)
        defer { try? FileManager.default.removeItem(at: url) }
        let cache = AnnotationWallpaperPreviewCache.shared
        let lease = AnnotationWallpaperPreviewCache.beginUse()
        let alone = try #require(await cache.heldImage(for: url, maxPixelSize: 64, compactMaxPixelSize: 32))
        #expect(alone.surface?.width == 32 && alone.image === alone.surface?.image)
        let full = try #require(await cache.heldImage(for: url, maxPixelSize: 64))
        let popup = try #require(await cache.heldImage(for: url, maxPixelSize: 64, compactMaxPixelSize: 32))
        #expect(popup.surface === full.surface && full.surface?.width == 64)
        withExtendedLifetime((lease, alone.hold, full.hold, popup.hold)) {}
    }

    // MARK: Windows covering a surface (REPORT-m1-verify 2.6)

    /// m1's Check C, in the window server's coordinates (top left, y down): the Library 7 pt under the menu bar,
    /// TextEdit's window over the whole screen below the menu bar, then back at its own place on the right.
    private static let library = CGRect(x: 20, y: 40, width: 1180, height: 640)
    private static let textEditCovering = CGRect(x: 0, y: 33, width: 1920, height: 957)
    private static let textEditAside = CGRect(x: 1240, y: 60, width: 640, height: 900)

    /// The Library's backdrop is held only by the Library. AppKit kept the Library `.visible` under TextEdit (its
    /// shadow shows in the clear menu bar), so the surface stayed non-volatile; it must go volatile while covered,
    /// come back on uncover, and be refilled in place if the kernel took it meanwhile.
    @Test func libraryBackdropGoesVolatileWhenCoveredAndComesBack() async throws {
        let url = try writePNG(width: 64, height: 32)
        defer { try? FileManager.default.removeItem(at: url) }
        let lease = AnnotationWallpaperPreviewCache.beginUse()
        let loaded = try #require(await AnnotationWallpaperPreviewCache.shared.heldImage(for: url, maxPixelSize: 64))
        let surface = try #require(loaded.surface)
        let before = rgba(surface.image, space: Self.sRGB)
        func state() -> UInt32 { surface.setPurgeable(PurgeableIOSurface.keepCurrent) }
        let holder = SurfaceHolder()
        holder.hold(surface)
        // What the Library's layer view does on each occlusion, activation or one-second check.
        func libraryWindowChanged(active: Bool, textEdit: CGRect) -> Bool {
            holder.setShowing(WindowCoverage.isShowing(occlusionVisible: true, appIsActive: active) {
                WindowCoverage.isHidden(Self.library, by: [textEdit])
            })
        }

        #expect(!libraryWindowChanged(active: true, textEdit: Self.textEditAside))
        #expect(state() == PurgeableIOSurface.nonVolatile, "on screen")
        #expect(!libraryWindowChanged(active: false, textEdit: Self.textEditCovering))
        #expect(state() != PurgeableIOSurface.nonVolatile, "fully under another app's window")
        #expect(libraryWindowChanged(active: false, textEdit: Self.textEditAside) == holder.awaitsRefill,
                "untouched, nothing to redraw")
        #expect(state() == PurgeableIOSurface.nonVolatile, "uncovered while Sukusho stays in the background")

        // Covered again, purged under memory pressure, then brought forward: the layer waits for the refill.
        #expect(!libraryWindowChanged(active: false, textEdit: Self.textEditCovering))
        surface.setPurgeable(PurgeableIOSurface.empty)
        #expect(libraryWindowChanged(active: true, textEdit: Self.textEditCovering), "the layer must read it again")
        #expect(holder.awaitsRefill)
        #expect(state() == PurgeableIOSurface.nonVolatile)
        #expect(rgba(surface.image, space: Self.sRGB) == before)
        withExtendedLifetime((lease, loaded.hold)) {}
    }

    @Test func coverageNeedsEveryPointCoveredAndTrustsAppKitWhenItCan() {
        let frame = CGRect(x: 100, y: 100, width: 400, height: 300)
        #expect(WindowCoverage.isHidden(frame, by: [CGRect(x: 0, y: 0, width: 1000, height: 1000)]))
        // Two windows that meet edge to edge cover it together; with one point column between them they don't.
        let left = CGRect(x: 0, y: 0, width: 300, height: 1000)
        #expect(WindowCoverage.isHidden(frame, by: [left, CGRect(x: 300, y: 0, width: 700, height: 1000)]))
        #expect(!WindowCoverage.isHidden(frame, by: [left, CGRect(x: 301, y: 0, width: 700, height: 1000)]))
        #expect(!WindowCoverage.isHidden(frame, by: [CGRect(x: 100, y: 100, width: 400, height: 299)]))
        #expect(!WindowCoverage.isHidden(frame, by: []))

        // Hidden by AppKit (minimized, app hidden, another Space) or shown while active: the window list isn't read.
        var asked = 0
        #expect(!WindowCoverage.isShowing(occlusionVisible: false, appIsActive: false) { asked += 1; return false })
        #expect(WindowCoverage.isShowing(occlusionVisible: true, appIsActive: true) { asked += 1; return true })
        #expect(asked == 0)
        #expect(WindowCoverage.isShowing(occlusionVisible: true, appIsActive: false) { asked += 1; return false })
        #expect(asked == 1)
    }

    @Test func holderMovesItsCountWithTheSurfaceAndLetsGoWhenItEnds() throws {
        let first = try #require(PurgeableIOSurface(copying: image([[1, 2, 3, 255]], width: 1)))
        let second = try #require(PurgeableIOSurface(copying: image([[4, 5, 6, 255]], width: 1)))
        var holder: SurfaceHolder? = SurfaceHolder()
        holder?.hold(first)
        holder?.setShowing(true)
        #expect(first.visibleHolderCount == 1)
        holder?.hold(second)
        holder?.setShowing(true)
        #expect(first.visibleHolderCount == 0 && second.visibleHolderCount == 1)
        #expect(first.setPurgeable(PurgeableIOSurface.keepCurrent) != PurgeableIOSurface.nonVolatile)
        holder?.setShowing(true)
        #expect(second.visibleHolderCount == 1, "showing twice counts once")
        holder = nil
        #expect(second.visibleHolderCount == 0, "a view that goes lets its count go")
        #expect(second.setPurgeable(PurgeableIOSurface.keepCurrent) != PurgeableIOSurface.nonVolatile)
    }

    @Test @MainActor func allHoldersSeeARefillAfterAPurge() async throws {
        let pixels: [[UInt8]] = [[12, 34, 56, 255]]
        let source = try image(pixels, width: 1)
        let surface = try #require(PurgeableIOSurface(copying: source))
        let refills = Counter()
        surface.refill = { target in refills.add(); return target.fill(with: source) }

        let first = SurfaceHolder()
        let second = SurfaceHolder()
        first.hold(surface)
        second.hold(surface)
        #expect(!first.setShowing(true))
        #expect(!second.setShowing(true))
        #expect(!first.setShowing(false))
        #expect(!second.setShowing(false))
        #expect(surface.visibleHolderCount == 0)

        surface.setPurgeable(PurgeableIOSurface.empty)
        #expect(first.setShowing(true), "first holder triggers refill and invalidates its layer")
        #expect(first.awaitsRefill)
        // The second holder can see the completed refill before the first holder's callback runs.
        #expect(second.setShowing(true), "second holder also invalidates its layer for the shared refill")
        try await until { !first.awaitsRefill && !second.awaitsRefill }
        #expect(refills.count == 1)
        #expect(!second.setShowing(false))
        #expect(!second.setShowing(true), "no extra invalidation when no new refill happened")
    }

    /// Coming back to an editor after memory pressure decoded its image on the main thread, and the window froze
    /// meanwhile (sd-9ijw).
    @Test @MainActor func aPurgedSurfaceIsRefilledOffTheMainThread() async throws {
        let source = try image([[12, 34, 56, 255], [78, 90, 123, 255]], width: 2)
        let surface = try #require(PurgeableIOSurface(copying: source))
        let onMain = Counter(), refills = Counter()
        surface.refill = { target in
            if Thread.isMainThread { onMain.add() }
            refills.add()
            return target.fill(with: source)
        }
        let holder = SurfaceHolder()
        var retakes = 0
        holder.onRefill = { retakes += 1 }
        holder.hold(surface)
        holder.setShowing(true)
        holder.setShowing(false)
        surface.setPurgeable(PurgeableIOSurface.empty)
        #expect(holder.setShowing(true) && holder.awaitsRefill, "the layer shows nothing of it until it is back")
        try await until { !holder.awaitsRefill }
        #expect(refills.count == 1 && onMain.count == 0 && retakes == 1)
        #expect(rgba(surface.image, space: Self.sRGB) == rgba(source, space: Self.sRGB))
    }

    /// Switching to Sukusho after macOS had taken the backdrop showed the bare dark ground until the photo was decoded
    /// again, 0.2 to 0.9 s on the owner's Air (2026-12-22). A small copy of the photo shows meanwhile.
    @Test @MainActor func aPurgedBackdropShowsASmallCopyUntilItIsBack() async throws {
        let url = try writePNG(width: 96, height: 48)
        defer { try? FileManager.default.removeItem(at: url) }
        let lease = AnnotationWallpaperPreviewCache.beginUse()
        let loaded = try #require(await AnnotationWallpaperPreviewCache.shared.heldImage(for: url, maxPixelSize: 96))
        let surface = try #require(loaded.surface)
        let holder = SurfaceHolder()
        holder.hold(surface)
        holder.setShowing(true)
        try await until { !holder.awaitsRefill }
        #expect(holder.layerContents as AnyObject? === surface.surface)

        holder.setShowing(false)
        surface.setPurgeable(PurgeableIOSurface.empty)
        #expect(holder.setShowing(true) && holder.awaitsRefill)
        let shown = try #require(holder.layerContents, "nothing in the photo's place: the dark ground shows")
        #expect(CFGetTypeID(shown as CFTypeRef) == CGImage.typeID)
        let small = shown as! CGImage
        #expect(small.width == 32 && small.height == 16)
        // Red on the left, blue on the right, as the photo is.
        let pixels = rgba(small, space: Self.sRGB)
        #expect(pixels[0] > 200 && pixels[2] < 50 && pixels[31 * 4 + 2] > 200 && pixels[31 * 4] < 50)

        try await until { !holder.awaitsRefill }
        #expect(holder.layerContents as AnyObject? === surface.surface, "the photo itself is back")
        withExtendedLifetime((lease, loaded.hold)) {}
    }

    /// While the pixels are being decoded again: the pointer moving over the image doesn't wait for them, code that
    /// needs them does, and a window hidden meanwhile leaves the surface volatile once the decode ends, not under it.
    @Test @MainActor func aRefillUnderWayIsWaitedForAndNotPurged() async throws {
        let source = try image([[12, 34, 56, 255]], width: 1)
        let buffer = try #require(PixelBuffer(image: source))
        let surface = buffer.surface
        let started = Counter(), refills = Counter(), finish = DispatchSemaphore(value: 0)
        surface.refill = { target in
            started.add()
            finish.wait()
            refills.add()
            return target.fill(with: source)
        }
        func state() -> UInt32 { surface.setPurgeable(PurgeableIOSurface.keepCurrent) }
        let probe = PixelProbe()
        probe.load(nil, preview: buffer.image, pixels: buffer, pixelsPerPoint: 1)
        let frame = CGRect(x: 0, y: 0, width: 10, height: 10), inside = CGPoint(x: 5, y: 5)
        let holder = SurfaceHolder()
        holder.onRefill = { probe.pixelsReturned() }
        holder.hold(surface)
        holder.setShowing(true)
        probe.hover(inside, imageFrame: frame)
        #expect(probe.hovered == PixelColor(red: 12, green: 34, blue: 56))

        holder.setShowing(false)
        surface.setPurgeable(PurgeableIOSurface.empty)
        holder.setShowing(true)
        try await until { started.count == 1 }
        probe.hover(inside, imageFrame: frame)
        #expect(probe.hovered == nil && refills.count == 0, "the pointer didn't wait")
        #expect(probe.readableBuffer == nil, "nor do the ruler and the loupe, which draw from this")
        var cropped: PixelColor?
        #expect(probe.queueFullResolutionAction { cropped = $0.color(x: 0, y: 0) }, "a click that needs them is kept")

        let read = Task.detached { buffer.color(x: 0, y: 0) }
        holder.setShowing(false)
        #expect(state() == PurgeableIOSurface.nonVolatile, "hidden, but still being filled")
        finish.signal()
        #expect(await read.value == PixelColor(red: 12, green: 34, blue: 56))
        #expect(started.count == 1, "the read took the refill under way")
        try await until { state() != PurgeableIOSurface.nonVolatile }
        #expect(!holder.awaitsRefill)

        finish.signal() // For the kernel really taking it while it was volatile.
        #expect(holder.setShowing(true), "refilled while hidden: the layer takes it again")
        try await until { !holder.awaitsRefill && cropped != nil }
        #expect(probe.hovered == PixelColor(red: 12, green: 34, blue: 56), "without the pointer moving again")
        #expect(probe.readableBuffer != nil && cropped == probe.hovered)
    }

    /// The canvas draws its redactions and magnifiers from the image on the main thread, so a redraw while the image
    /// was being decoded again held the window until it was back (review, 2026-12-22). What isn't cached is covered
    /// meanwhile, never shown unredacted; what is cached still draws.
    @Test @MainActor func redactionsAndMagnifiersDrawWithoutWaitingForARefill() throws {
        let source = try image(Array(repeating: [200, 0, 0, 255], count: 100 * 100), width: 100)
        let surface = try #require(PurgeableIOSurface(copying: source))
        let refills = Counter()
        surface.refill = { target in refills.add(); return target.fill(with: source) }
        let redactions = AnnoRedactionPreviewCache(), magnifiers = AnnoMagnifierPreviewCache()
        redactions.configure(source: surface.image)
        var glass = MagnifierProps()
        glass.ring = Vec(20, 20); glass.loupe = Vec(70, 70); glass.ringSize = 10; glass.loupeSize = 40
        let magnifier = AnnoShape(x: 0, y: 0, kind: .magnifier(glass))
        let redaction = AnnoShape(x: 0, y: 0, kind: .redaction(RedactionProps(w: 30, h: 30)))

        /// The red of the pixel under the redaction, and of the one in the middle of the loupe.
        func draw(_ shapes: [AnnoShape]) throws -> (redacted: UInt8, loupe: UInt8) {
            let document = AnnoDocument()
            document.restore(AnnoDocument.Snapshot(shapes: shapes, bindings: []))
            let context = try #require(CGContext(data: nil, width: 100, height: 100, bitsPerComponent: 8, bytesPerRow: 400,
                space: Self.sRGB, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
            context.translateBy(x: 0, y: 100); context.scaleBy(x: 1, y: -1)
            AnnoShapeDrawing.draw(document, in: context, target: .init(
                transform: .identity, pageSize: CGSize(width: 100, height: 100), sample: nil, isFlippedContext: true,
                redactionPreviewCache: redactions, redactionSource: surface.image, fullResolutionSource: surface.image,
                magnifierPreviewCache: magnifiers, awaitsPixels: surface.isRefillPending))
            let bytes = try #require(context.data).assumingMemoryBound(to: UInt8.self)
            return (bytes[(10 * 100 + 10) * 4], bytes[(70 * 100 + 70) * 4])
        }
        func purge() {
            surface.holderBecameHidden()
            surface.setPurgeable(PurgeableIOSurface.empty)
            surface.holderBecameVisible()
        }

        surface.holderBecameVisible()
        purge()
        for shapes in [[magnifier], [redaction, magnifier]] {
            let covered = try draw(shapes)
            #expect(refills.count == 0, "nothing read the purged pixels")
            #expect((100...150).contains(covered.loupe), "grey, not the image")
            if shapes.count == 2 { #expect((100...150).contains(covered.redacted)) }
        }
        surface.refillIfPending()
        let back = try draw([redaction, magnifier])
        #expect(back.redacted > 180 && back.loupe > 180, "drawn from the image again")

        purge()
        let cached = try draw([redaction, magnifier])
        #expect(cached == back && refills.count == 1, "what is cached needs no pixels")
    }

    @MainActor private func until(_ done: () -> Bool) async throws {
        for _ in 0..<500 where !done() { try await Task.sleep(for: .milliseconds(10)) }
        #expect(done())
    }

    @Test func cpuReadersRefillAPurgedVolatileSurface() throws {
        let pixels: [[UInt8]] = [[200, 100, 50, 255]]
        let source = try image(pixels, width: 1)
        let surface = try #require(PurgeableIOSurface(copying: source))
        let refills = Counter()
        surface.refill = { target in refills.add(); return target.fill(with: source) }

        surface.makeVolatile()
        surface.setPurgeable(PurgeableIOSurface.empty)
        // `directImage` read via CGContext must pin non-volatile and refill before locking.
        let drawn = rgba(surface.image, space: Self.sRGB)
        #expect(drawn == [200, 100, 50, 255])
        #expect(refills.count == 1)
        #expect(surface.setPurgeable(PurgeableIOSurface.keepCurrent) != PurgeableIOSurface.nonVolatile,
                "unheld surface returns to volatile once CPU read ends")

        // `withBytes(readOnly: true)` also refills a purged surface.
        surface.setPurgeable(PurgeableIOSurface.empty)
        let byte0 = surface.withBytes(readOnly: true) { $0.load(as: UInt8.self) }
        #expect(byte0 == 50) // BGRA little-endian: B = 50
        #expect(refills.count == 2)
        #expect(surface.setPurgeable(PurgeableIOSurface.keepCurrent) != PurgeableIOSurface.nonVolatile)
    }

    @Test func refillLessSurfaceStaysNonVolatileAfterCPUReads() throws {
        // Mirrors PixelProbe's lazy full-res buffer and PinnedScreenshotPresenter: never held by a layer, no refill.
        let source = try image([[10, 20, 30, 255]], width: 1)
        let buffer = try #require(PixelBuffer(image: source))
        #expect(buffer.surface.refill == nil)
        #expect(buffer.color(x: 0, y: 0) == PixelColor(red: 10, green: 20, blue: 30, alpha: 255))
        #expect(buffer.surface.setPurgeable(PurgeableIOSurface.keepCurrent) == PurgeableIOSurface.nonVolatile,
                "reading via withBytes must never mark a refill-less surface volatile")
        #expect(rgba(buffer.image, space: Self.sRGB) == [10, 20, 30, 255])
        #expect(buffer.surface.setPurgeable(PurgeableIOSurface.keepCurrent) == PurgeableIOSurface.nonVolatile,
                "reading via directImage must never mark a refill-less surface volatile")
    }

    @Test func editorRefillTracksRebasedBaseURL() throws {
        func writePixel(_ rgbaPixel: [UInt8]) throws -> URL {
            let img = try image([rgbaPixel], width: 1)
            let url = FileManager.default.temporaryDirectory.appendingPathComponent("surface-\(UUID()).png")
            let writer = try #require(CGImageDestinationCreateWithURL(url as CFURL, "public.png" as CFString, 1, nil))
            CGImageDestinationAddImage(writer, img, nil)
            #expect(CGImageDestinationFinalize(writer))
            return url
        }
        let initial = try writePixel([255, 0, 0, 255])
        let rebased = try writePixel([0, 255, 0, 255])
        defer {
            try? FileManager.default.removeItem(at: initial)
            try? FileManager.default.removeItem(at: rebased)
        }
        let loaded = try #require(ScreenshotImageLoader.editorImage(at: initial, downscalesLarge: false))
        // Simulate save() rebasing baseImageURL to `*.base.png` and deleting the temp file.
        try FileManager.default.removeItem(at: initial)
        ScreenshotImageLoader.installEditorRefill(on: loaded.surface, url: rebased, downscaled: false)

        loaded.surface.makeVolatile()
        loaded.surface.setPurgeable(PurgeableIOSurface.empty)
        _ = loaded.surface.holderBecameVisible()
        #expect(rgba(loaded.surface.image, space: Self.sRGB) == [0, 255, 0, 255])
        loaded.surface.holderBecameHidden()
    }
}

nonisolated private final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0
    var count: Int { lock.withLock { value } }
    func add() { lock.withLock { value += 1 } }
}

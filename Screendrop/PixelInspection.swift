import Accelerate
import CoreGraphics
import CoreVideo
import Darwin
import Foundation
import IOSurface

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

/// Pixels in an IOSurface, 8-bit BGRA with premultiplied alpha, tagged with their colour space. Core Animation shows
/// one as a layer's contents (`IOSurfaceLayerView`) without a copy of its own, and while no window showing it is on
/// screen it is volatile, so the kernel may take its pages back (REPORT-perf-diag 2.3: 47.0 MB as a `CGImage`
/// against 30.3 MB as a surface, 15.0 MB hidden and volatile).
nonisolated final class PurgeableIOSurface: @unchecked Sendable {
    static let bitmapInfo = CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedFirst.rawValue
        | CGBitmapInfo.byteOrder32Little.rawValue)
    /// Metal's texture limit: a larger surface can't be a layer's contents, so it is shown as a `CGImage`.
    static let maxDisplayableSide = 16384

    let surface: IOSurfaceRef
    let width: Int
    let height: Int
    /// IOSurface pads rows (to 64 or 128 bytes), so never assume `width * 4`.
    let bytesPerRow: Int
    let colorSpace: CGColorSpace
    /// The surface's own bytes as a `CGImage`, for code that reads pixels (redaction, loupe, eyedropper). Give it
    /// to a layer and Core Animation copies it, which is what this type is for avoiding.
    let image: CGImage
    var isDisplayable: Bool { max(width, height) <= Self.maxDisplayableSide }
    /// A small copy that stays in memory, shown while purged pixels are decoded again; with none, nothing shows
    /// meanwhile. Set before the surface is shared.
    var standIn: CGImage?

    private let lock = NSLock()
    private var visibleHolders = 0
    private var readPins = 0
    private var restoreVolatileAfterRead = false
    private var refillGeneration: UInt64 = 0
    /// The kernel purged the pixels and no refill has ended since.
    private var refillPending = false
    /// The last refill couldn't put them back.
    private var refillFailed = false
    /// Held for a whole refill, so a read that comes meanwhile waits for its pixels. Never taken with `lock` held.
    private let refillLock = NSLock()
    /// Where a surface coming back on screen is refilled: one at a time, so several editors coming back together
    /// don't decode together just after the Mac ran short of memory.
    static let refillQueue = DispatchQueue(label: "PurgeableIOSurface.refill", qos: .userInitiated)
    private var refillPixels: (@Sendable (PurgeableIOSurface) -> Bool)?

    private final class DirectBridge: @unchecked Sendable {
        let surface: IOSurfaceRef
        weak var owner: PurgeableIOSurface?
        init(surface: IOSurfaceRef) { self.surface = surface }
    }

    init?(width: Int, height: Int, colorSpace: CGColorSpace) {
        guard width > 0, height > 0, let surface = IOSurfaceCreate([
            kIOSurfaceWidth: width, kIOSurfaceHeight: height, kIOSurfaceBytesPerElement: 4,
            kIOSurfacePixelFormat: kCVPixelFormatType_32BGRA
        ] as CFDictionary) else { return nil }
        // Core Animation reads the space from here: without it a Display P3 capture would be shown as sRGB.
        if let list = colorSpace.copyPropertyList() { IOSurfaceSetValue(surface, kIOSurfaceColorSpace, list) }
        if let icc = colorSpace.copyICCData() { IOSurfaceSetValue(surface, kIOSurfaceICCProfile, icc) }
        let bytesPerRow = IOSurfaceGetBytesPerRow(surface)
        let bridge = DirectBridge(surface: surface)
        guard let image = Self.directImage(of: bridge, width: width, height: height, bytesPerRow: bytesPerRow,
                                           colorSpace: colorSpace) else { return nil }
        self.surface = surface
        self.width = width
        self.height = height
        self.bytesPerRow = bytesPerRow
        self.colorSpace = colorSpace
        self.image = image
        bridge.owner = self
    }

    /// `image`'s pixels in a surface of its size and colour space (sRGB for one that isn't RGB).
    convenience init?(copying image: CGImage) {
        self.init(width: image.width, height: image.height,
                  colorSpace: image.colorSpace.flatMap { $0.model == .rgb ? $0 : nil } ?? CGColorSpace(name: CGColorSpace.sRGB)!)
        guard fill(with: image) else { return nil }
    }

    /// Puts the pixels back after the kernel purged them, into this same surface; false when it can't.
    var refill: (@Sendable (PurgeableIOSurface) -> Bool)? {
        get { lock.withLock { refillPixels } }
        set { lock.withLock { refillPixels = newValue } }
    }

    /// The base address, locked for the call. Rows are `bytesPerRow` apart.
    /// Read-only callers pin the surface non-volatile and refill it if the kernel purged it while hidden.
    func withBytes<R>(readOnly: Bool = true, _ body: (UnsafeMutableRawPointer) throws -> R) rethrows -> R {
        if readOnly { beginReadPin() }
        defer { if readOnly { endReadPin() } }
        let options: IOSurfaceLockOptions = readOnly ? .readOnly : []
        IOSurfaceLock(surface, options, nil)
        defer { IOSurfaceUnlock(surface, options, nil) }
        return try body(IOSurfaceGetBaseAddress(surface))
    }

    /// Writes `image` into the surface in the surface's colour space: vImage at the same size (no CoreGraphics
    /// colour-conversion cache), else a scaled draw.
    @discardableResult
    func fill(with image: CGImage) -> Bool {
        withBytes(readOnly: false) { base in
            if image.width == width, image.height == height {
                guard var format = vImage_CGImageFormat(bitsPerComponent: 8, bitsPerPixel: 32, colorSpace: colorSpace,
                    bitmapInfo: Self.bitmapInfo, renderingIntent: .defaultIntent) else { return false }
                var destination = vImage_Buffer(data: base, height: vImagePixelCount(height),
                    width: vImagePixelCount(width), rowBytes: bytesPerRow)
                return vImageBuffer_InitWithCGImage(&destination, &format, nil, image,
                    vImage_Flags(kvImageNoAllocate)) == kvImageNoError
            }
            guard let context = CGContext(data: base, width: width, height: height, bitsPerComponent: 8,
                bytesPerRow: bytesPerRow, space: colorSpace, bitmapInfo: Self.bitmapInfo.rawValue) else { return false }
            context.clear(CGRect(x: 0, y: 0, width: width, height: height))
            context.interpolationQuality = .high
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
    }

    /// `IOSurfaceSetPurgeable`'s states, as IOSurfaceTypes.h numbers them.
    static let nonVolatile: UInt32 = 0, volatile: UInt32 = 1, empty: UInt32 = 2, keepCurrent: UInt32 = 3

    /// The kernel may take the pages back; `makeNonVolatile()` says whether it did.
    func makeVolatile() { setPurgeable(Self.volatile) }

    /// True when the pixels are intact, false when the kernel purged them (they must be decoded again).
    @discardableResult
    func makeNonVolatile() -> Bool { setPurgeable(Self.nonVolatile) != Self.empty }

    /// Sets a state and returns the one before it.
    @discardableResult
    func setPurgeable(_ state: UInt32) -> UInt32 {
        var old: UInt32 = 0
        IOSurfaceSetPurgeable(surface, state, &old)
        return old
    }

    /// Increments each time purged pixels are refilled in place so every layer sharing this surface knows to re-read.
    var currentRefillGeneration: UInt64 { lock.withLock { refillGeneration } }

    /// The kernel took the pixels and they aren't back yet: a read waits for them, or decodes them itself, so what
    /// draws on the main thread asks this first and draws again when they are back.
    var isRefillPending: Bool { lock.withLock { refillPending } }

    /// A window showing the surface came on screen. The first makes it non-volatile. True when the kernel purged it
    /// meanwhile and its pixels aren't back yet: `refillIfPending()`, off the main thread, puts them back.
    @discardableResult
    func holderBecameVisible() -> Bool {
        lock.withLock {
            visibleHolders += 1
            restoreVolatileAfterRead = false
            if visibleHolders == 1, readPins == 0, !makeNonVolatile() || refillFailed { refillPending = true }
            return refillPending
        }
    }

    /// Decodes purged pixels again, in place, and returns once they are back, whichever caller's refill it was. Does
    /// nothing when none is pending or nobody shows or reads the surface any more. One that fails (the file couldn't
    /// be read just then) is tried again the next time the surface is shown or read after being hidden.
    func refillIfPending() {
        refillLock.withLock {
            let refill = lock.withLock { () -> (@Sendable (PurgeableIOSurface) -> Bool)? in
                guard refillPending, visibleHolders > 0 || readPins > 0 else { return nil }
                // Pinned, so a window hidden during the decode doesn't make the surface volatile under it.
                readPins += 1
                return refillPixels ?? { _ in true }
            }
            guard let refill else { return }
            let filled = refill(self)
            lock.withLock {
                refillPending = false
                refillFailed = !filled
                if filled { refillGeneration &+= 1 }
            }
            endReadPin()
        }
    }

    /// A window showing the surface left the screen or was covered; the last one makes it volatile once no CPU read is active.
    func holderBecameHidden() {
        lock.withLock {
            guard visibleHolders > 0 else { return }
            visibleHolders -= 1
            guard visibleHolders == 0 else { return }
            if readPins == 0 {
                restoreVolatileAfterRead = false
                makeVolatile()
            } else {
                restoreVolatileAfterRead = true
            }
        }
    }

    private func beginReadPin() {
        let pending = lock.withLock {
            readPins += 1
            guard visibleHolders == 0, readPins == 1 else { return refillPending }
            let old = setPurgeable(Self.nonVolatile)
            if old == Self.empty || refillFailed { refillPending = true }
            // Keep the surface's prior purgeability: a surface that was never made volatile
            // (or has no refill callback, such as a lazy PixelProbe buffer) must stay non-volatile.
            restoreVolatileAfterRead = (old == Self.volatile || old == Self.empty) && refillPixels != nil
            return refillPending
        }
        if pending { refillIfPending() }
    }

    private func endReadPin() {
        lock.withLock {
            guard readPins > 0 else { return }
            readPins -= 1
            if visibleHolders == 0, readPins == 0, restoreVolatileAfterRead {
                restoreVolatileAfterRead = false
                makeVolatile()
            }
        }
    }

    var visibleHolderCount: Int { lock.withLock { visibleHolders } }

    /// A `CGImage` that reads the surface's memory in place, pinned non-volatile and locked while CoreGraphics reads it.
    /// `DirectBridge` retains only the `IOSurfaceRef` and holds `owner` weakly so `image` makes no retain cycle.
    private static func directImage(of bridge: DirectBridge, width: Int, height: Int, bytesPerRow: Int,
                                    colorSpace: CGColorSpace) -> CGImage? {
        var callbacks = CGDataProviderDirectCallbacks(
            version: 0,
            getBytePointer: { info in
                let bridge = Unmanaged<DirectBridge>.fromOpaque(info!).takeUnretainedValue()
                bridge.owner?.beginReadPin()
                IOSurfaceLock(bridge.surface, .readOnly, nil)
                return UnsafeRawPointer(IOSurfaceGetBaseAddress(bridge.surface))
            },
            releaseBytePointer: { info, _ in
                let bridge = Unmanaged<DirectBridge>.fromOpaque(info!).takeUnretainedValue()
                IOSurfaceUnlock(bridge.surface, .readOnly, nil)
                bridge.owner?.endReadPin()
            },
            getBytesAtPosition: nil,
            releaseInfo: { info in Unmanaged<DirectBridge>.fromOpaque(info!).release() }
        )
        let info = Unmanaged.passRetained(bridge).toOpaque()
        guard let provider = CGDataProvider(directInfo: info, size: off_t(bytesPerRow * height),
                                            callbacks: &callbacks) else {
            Unmanaged<DirectBridge>.fromOpaque(info).release()
            return nil
        }
        return CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32,
            bytesPerRow: bytesPerRow, space: colorSpace, bitmapInfo: bitmapInfo, provider: provider,
            decode: nil, shouldInterpolate: true, intent: .defaultIntent)
    }
}

/// One view's share of a surface's visible holders: the view says whether its window shows it, and this keeps the
/// count straight when the surface changes or the view goes. Main thread only, as the views that own one.
nonisolated final class SurfaceHolder: @unchecked Sendable {
    private(set) var surface: PurgeableIOSurface?
    private(set) var isCounted = false
    /// The surface is on screen without its pixels, which are being decoded again: show its `standIn` until then.
    private(set) var awaitsRefill = false
    /// What a layer showing the surface draws now.
    var layerContents: Any? { awaitsRefill ? surface?.standIn : surface?.surface }
    /// Runs on the main thread when that decode has ended, for the layer to take the surface.
    var onRefill: @MainActor () -> Void = {}
    private var seenRefillGeneration: UInt64 = 0

    /// Shows another surface; the old one loses this holder. Call `setShowing` after.
    func hold(_ newSurface: PurgeableIOSurface?) {
        guard newSurface !== surface else { return }
        setShowing(false)
        surface = newSurface
        seenRefillGeneration = newSurface?.currentRefillGeneration ?? 0
    }

    /// True when the layer must take its contents again: the surface was purged since this holder last saw it, and was
    /// refilled or is being refilled now (`awaitsRefill`), off the main thread.
    @discardableResult
    func setShowing(_ showing: Bool) -> Bool {
        guard let surface, showing != isCounted else { return false }
        isCounted = showing
        guard showing else {
            awaitsRefill = false
            surface.holderBecameHidden()
            return false
        }
        if surface.holderBecameVisible() {
            awaitsRefill = true
            PurgeableIOSurface.refillQueue.async { [weak self] in
                surface.refillIfPending()
                DispatchQueue.main.async { MainActor.assumeIsolated { self?.refillEnded(of: surface) } }
            }
            return true
        }
        guard surface.currentRefillGeneration != seenRefillGeneration else { return false }
        // The layer can retake now. Notify its readers outside the view update that may have shown it.
        DispatchQueue.main.async { [weak self] in self?.refillEnded(of: surface) }
        return true
    }

    @MainActor private func refillEnded(of refilled: PurgeableIOSurface) {
        // Hidden or given another surface meanwhile, or shown again since, with a later refill on its way.
        guard isCounted, refilled === surface, !refilled.isRefillPending else { return }
        let generation = refilled.currentRefillGeneration
        guard awaitsRefill || generation != seenRefillGeneration else { return }
        awaitsRefill = false
        seenRefillGeneration = generation
        onRefill()
    }

    deinit { if isCounted { surface?.holderBecameHidden() } }
}

/// Whether a window's content can be seen, beyond AppKit's occlusion state, which counts a window as visible while
/// any of its shadow shows. Measured on macOS 26.7.3: the Library flush under the menu bar stayed `.visible` (its
/// backdrop non-volatile) with another app's window over the whole screen below the menu bar, and went occluded
/// 200 pt lower; a plain titled window 7 pt under the menu bar did the same while its app was active, and went
/// occluded without its shadow. The shadow shows through the clear menu bar.
nonisolated enum WindowCoverage {
    /// Whether a window's surfaces count as on screen. AppKit's answer is trusted while the app is active (its
    /// windows come forward with it) or when it says hidden; otherwise a window fully under opaque windows is hidden.
    static func isShowing(occlusionVisible: Bool, appIsActive: Bool, covered: () -> Bool) -> Bool {
        guard occlusionVisible else { return false }
        return appIsActive || !covered()
    }

    /// True when `covers` together hide all of `frame`.
    static func isHidden(_ frame: CGRect, by covers: [CGRect]) -> Bool {
        var showing = [frame.standardized]
        for cover in covers where !showing.isEmpty {
            showing = showing.flatMap { subtract(cover, from: $0) }
        }
        return showing.isEmpty
    }

    /// What of `rect` is left outside `cover`, in at most four pieces.
    private static func subtract(_ cover: CGRect, from rect: CGRect) -> [CGRect] {
        let overlap = rect.intersection(cover)
        guard !overlap.isNull, !overlap.isEmpty else { return [rect] }
        return [
            CGRect(x: rect.minX, y: rect.minY, width: rect.width, height: overlap.minY - rect.minY),
            CGRect(x: rect.minX, y: overlap.maxY, width: rect.width, height: rect.maxY - overlap.maxY),
            CGRect(x: rect.minX, y: overlap.minY, width: overlap.minX - rect.minX, height: overlap.height),
            CGRect(x: overlap.maxX, y: overlap.minY, width: rect.maxX - overlap.maxX, height: overlap.height)
        ].filter { $0.width > 0 && $0.height > 0 }
    }

    /// Whether the window server has `windowNumber` fully under other windows at the normal level (other apps'
    /// documents and ours that are opaque). Levels above it (menu bar, Dock, overlays) and translucent windows let it
    /// show. shortcut: another app's clear window at the normal level reads as opaque (the list doesn't say); its
    /// surfaces then go volatile and are refilled when the window is seen again.
    static func isCovered(windowNumber: Int, ownOpaqueWindows: Set<Int>) -> Bool {
        guard windowNumber > 0,
              let own = (CGWindowListCopyWindowInfo(.optionIncludingWindow, CGWindowID(windowNumber))
                as? [[CFString: Any]])?.first, let frame = bounds(own),
              let above = CGWindowListCopyWindowInfo([.optionOnScreenAboveWindow, .excludeDesktopElements],
                CGWindowID(windowNumber)) as? [[CFString: Any]] else { return false }
        let pid = Int(getpid())
        let covers = above.compactMap { info -> CGRect? in
            guard info[kCGWindowLayer] as? Int == 0, (info[kCGWindowAlpha] as? Double ?? 0) >= 1 else { return nil }
            if info[kCGWindowOwnerPID] as? Int == pid,
               !ownOpaqueWindows.contains(info[kCGWindowNumber] as? Int ?? 0) { return nil }
            return bounds(info)
        }
        return isHidden(frame, by: covers)
    }

    private static func bounds(_ info: [CFString: Any]) -> CGRect? {
        (info[kCGWindowBounds] as? NSDictionary).flatMap { CGRect(dictionaryRepresentation: $0 as CFDictionary) }
    }
}

/// A screenshot's pixels at full resolution, read once per base image: the
/// editor's preview may be downscaled, so it can't give exact colours.
/// The canvas, loupe and readout share one immutable surface, row 0 at the top.
nonisolated struct PixelBuffer: Sendable {
    let width: Int
    let height: Int
    /// The pixels, which the editor's canvas shows as they are (`IOSurfaceLayerView`).
    let surface: PurgeableIOSurface
    var image: CGImage { surface.image }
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
        guard let surface = PurgeableIOSurface(width: image.width, height: image.height, colorSpace: space),
              surface.fill(with: image) else { return nil }
        self.init(surface: surface)
    }

    /// Pixels already in a surface, read in its colour space.
    init(surface: PurgeableIOSurface) {
        width = surface.width
        height = surface.height
        self.surface = surface
        colorSpace = surface.colorSpace
        isSRGB = CFEqual(surface.colorSpace, Self.sRGB)
    }

    /// Resize in the source profile without populating CoreGraphics' RIP cache.
    func resized(maxPixelSize: CGFloat) -> CGImage? {
        let scale = min(1, max(1, maxPixelSize.rounded(.up)) / CGFloat(max(width, height)))
        let w = max(1, Int((CGFloat(width) * scale).rounded()))
        let h = max(1, Int((CGFloat(height) * scale).rounded()))
        if w == width && h == height { return image }
        let rowBytes = surface.bytesPerRow
        var output = Self.storage(count: w * h * 4)
        let error = surface.withBytes { base -> vImage_Error in
            let hasTransparency = (0..<height).contains { y in
                let row = base.advanced(by: y * rowBytes).assumingMemoryBound(to: UInt8.self)
                return stride(from: 3, to: width * 4, by: 4).contains { row[$0] != 255 }
            }
            var straight = hasTransparency ? Self.storage(count: rowBytes * height) : Data()
            return straight.withUnsafeMutableBytes { (copy: UnsafeMutableRawBufferPointer) -> vImage_Error in
                var input = vImage_Buffer(data: base, height: vImagePixelCount(height),
                    width: vImagePixelCount(width), rowBytes: rowBytes)
                if hasTransparency {
                    // Lanczos can overshoot premultiplied channels; scale straight colour, then premultiply.
                    // The RGBA8888 calls take alpha last and the colour channels in any order, BGRA's included.
                    copy.copyMemory(from: UnsafeRawBufferPointer(start: base, count: rowBytes * height))
                    input.data = copy.baseAddress
                    let error = vImageUnpremultiplyData_RGBA8888(&input, &input, vImage_Flags(kvImageNoFlags))
                    guard error == kvImageNoError else { return error }
                }
                return output.withUnsafeMutableBytes { destination in
                    var result = vImage_Buffer(data: destination.baseAddress!, height: vImagePixelCount(h),
                        width: vImagePixelCount(w), rowBytes: w * 4)
                    let error = vImageScale_ARGB8888(&input, &result, nil, vImage_Flags(kvImageHighQualityResampling))
                    guard error == kvImageNoError, hasTransparency else { return error }
                    return vImagePremultiplyData_RGBA8888(&result, &result, vImage_Flags(kvImageNoFlags))
                }
            }
        }
        guard error == kvImageNoError, let provider = CGDataProvider(data: output as CFData) else { return nil }
        return CGImage(width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 32,
            bytesPerRow: w * 4, space: colorSpace, bitmapInfo: PurgeableIOSurface.bitmapInfo,
            provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
    }

    /// The pixel at `x`, `y` (0,0 top left), nil outside the image.
    func color(x: Int, y: Int) -> PixelColor? {
        guard (0..<width).contains(x), (0..<height).contains(y) else { return nil }
        return surface.withBytes { color(x: x, y: y, base: $0) }
    }

    /// `color(x:y:)` inside a lock the caller holds, for walks that read many pixels.
    private func color(x: Int, y: Int, base: UnsafeMutableRawPointer) -> PixelColor {
        // BGRA in memory: blue, green, red, alpha.
        let pixel = base.advanced(by: y * surface.bytesPerRow + x * 4).assumingMemoryBound(to: UInt8.self)
        let alpha = pixel[3]
        func straight(_ value: UInt8) -> UInt8 {
            guard alpha > 0, alpha < 255 else { return alpha == 0 ? 0 : value }
            return UInt8(min(255, (Double(value) * 255 / Double(alpha)).rounded()))
        }
        let native = PixelColor(red: straight(pixel[2]), green: straight(pixel[1]), blue: straight(pixel[0]), alpha: alpha)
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
        return surface.withBytes { base in
        func run(_ step: (Int) -> (x: Int, y: Int), limit: Int, from start: Int) -> ClosedRange<Int> {
            func pixel(_ i: Int) -> PixelColor? {
                guard (0..<limit).contains(i) else { return nil }
                let p = step(i)
                return color(x: p.x, y: p.y, base: base)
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

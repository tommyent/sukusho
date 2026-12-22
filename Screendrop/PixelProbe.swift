import Accessibility
import AppKit
import Observation

/// The screenshot's pixels under the editor's pointer (sd-t4k, sd-p31): the
/// colour the eyedropper shows and Tab copies, and which way a held arrow key
/// is measuring. Each editor window owns one, apart from
/// `AnnotationEditorModel`, since it's about the source pixels rather than
/// the annotations.
@Observable
final class PixelProbe {
    /// The base image at full resolution; nil until it's decoded.
    private(set) var buffer: PixelBuffer?
    /// Pixels per point, from the image's DPI.
    private(set) var pixelsPerPoint: CGFloat = 1
    /// The colour under the pointer; nil off the image.
    private(set) var hovered: PixelColor?
    /// The hex just copied, for a moment, so the badge can confirm it.
    private(set) var copiedHex: String?
    /// Set while an arrow key is held over the image.
    private(set) var measuring: PixelMeasureAxis?
    /// Set while Option is held in the editor: switches the ruler to the
    /// sensitive faint-edge walk.
    private(set) var isSensitiveMeasuring = false
    /// Set while Shift is held in the editor: includes the stopping border
    /// pixels in the ruler ("outer size").
    private(set) var includesMeasureBorder = false
    /// Active ruler sensitivity: `.tolerant` by default, `.sensitive` while Option is held.
    var measureSensitivity: PixelMeasureSensitivity {
        isSensitiveMeasuring ? .sensitive : .tolerant
    }
    /// The dock's eyedropper is armed: the next click on the canvas copies
    /// the colour under it instead of drawing.
    var isPicking = false {
        didSet {
            loupeShift = PixelLoupeShift()
            if isPicking {
                isMeasuringTool = false
                decodeIfNeeded()
                loupeShowsCopy = false
                // Shift already down when it's armed shows the loupe at once.
                loupeShift.shift(isDown: NSEvent.modifierFlags.contains(.shift), at: .now)
            }
        }
    }
    /// The tool dock's width, centred over the top of the canvas: the editor's pointer monitor leaves that strip to
    /// the dock's own hover and cursor.
    @ObservationIgnored var dockWidth: CGFloat = 0
    /// Shift's circular loupe while the eyedropper is armed: held, or tapped to keep it until the pick.
    private(set) var loupeShift = PixelLoupeShift()
    /// The pick was made through the loupe, which stays up with "Copied #…" while that shows.
    private(set) var loupeShowsCopy = false
    var showsColorLoupe: Bool { isPicking ? loupeShift.isShown : loupeShowsCopy && copiedHex != nil }
    /// The dock's ruler is armed: the pointer shows the distance between edges
    /// under it, and clicks measure between two points, until Escape or another tool.
    var isMeasuringTool = false {
        didSet {
            if isMeasuringTool {
                isPicking = false
                decodeIfNeeded()
                updateMeasureModifiers(NSEvent.modifierFlags, announce: false)
            } else {
                pendingMeasurePoints.removeAll()
                if twoPoint.start != nil {
                    twoPoint = PixelTwoPoint()
                    measureRestPoint = nil
                }
            }
        }
    }
    /// The armed ruler's clicks: a start pixel, then an end (sd-855v).
    private(set) var twoPoint = PixelTwoPoint()
    /// Where the click that ended a measurement landed, in canvas points,
    /// until the pointer moves off it: the result shows alone meanwhile,
    /// without the hover ruler or the loupe over it.
    private(set) var measureRestPoint: CGPoint?

    /// Counts the times purged pixels came back, so what draws from them draws again.
    private(set) var refills = 0
    private var awaitsPixels: Bool { buffer?.surface.isRefillPending == true }
    /// `buffer` for drawing: nil, as before the first decode, while its purged pixels are being decoded again.
    var readableBuffer: PixelBuffer? {
        _ = refills
        return awaitsPixels ? nil : buffer
    }

    @ObservationIgnored private var previewID: ObjectIdentifier?
    @ObservationIgnored private var generation = UUID()
    /// A downscaled preview's file, decoded at full resolution the first time a tool or shortcut needs it.
    @ObservationIgnored private var lazySource: URL?
    @ObservationIgnored private var lazySourceResolver: (() -> URL?)?
    @ObservationIgnored private var decodeTask: Task<PixelBuffer?, Never>?
    /// The last decode, cancelled or not: ImageIO can't stop mid-draw, so the next waits for it.
    @ObservationIgnored private var previousDecode: Task<PixelBuffer?, Never>?
    @ObservationIgnored private var clearCopied: Task<Void, Never>?
    @ObservationIgnored private var lastHover: (location: CGPoint, imageFrame: CGRect)?
    @ObservationIgnored private var pendingCopy: (location: CGPoint, imageFrame: CGRect)?
    @ObservationIgnored private var pendingMeasurePoints: [(location: CGPoint, imageFrame: CGRect)] = []
    @ObservationIgnored private var pendingAction: (@MainActor (PixelBuffer) -> Void)?

    var needsFullResolution: Bool { buffer == nil && ((lazySourceResolver?() ?? lazySource) != nil || decodeTask != nil) }

    func image(for preview: CGImage?) -> CGImage? {
        previewID == preview.map(ObjectIdentifier.init) ? buffer?.image : nil
    }

    /// Triggers the lazy full-resolution decode for a downscaled capture (e.g. when a Magnifier is used).
    func requestFullResolution() {
        decodeIfNeeded()
    }

    /// Queues an action (such as ⌘-click region crop) to run once the lazy full-resolution decode, or a purged
    /// buffer's, finishes. Returns `true` when queued; callers should use `readableBuffer` directly when there is one.
    func queueFullResolutionAction(_ action: @escaping @MainActor (PixelBuffer) -> Void) -> Bool {
        guard awaitsPixels || (buffer == nil && needsFullResolution) else { return false }
        pendingAction = action
        decodeIfNeeded()
        return true
    }

    /// Updates the file URL used for a lazy full-resolution decode when saving rewrites or removes `*.base.png`
    /// without replacing the editor's `previewCGImage`.
    func updateLazySource(_ url: URL?) {
        guard buffer == nil, url != lazySource else { return }
        let wasDecoding = decodeTask != nil
        if wasDecoding {
            generation = UUID()
            decodeTask?.cancel()
            decodeTask = nil
        }
        lazySource = url
        if wasDecoding || isPicking || isMeasuringTool || pendingAction != nil || pendingCopy != nil || !pendingMeasurePoints.isEmpty {
            decodeIfNeeded()
        }
    }

    /// Follows the editor's base image: on open, and after a crop or its undo.
    /// `pixels` is the editor's own full-resolution copy of `preview`, shared;
    /// without one (a wide capture shown downscaled) the probe reads `url`
    /// itself, off the main thread, only when the eyedropper, Tab, arrow-key
    /// ruler, ⌘-click region crop or Magnifier actually needs it, so casual hover never allocates it.
    func load(_ url: URL?, preview: CGImage?, pixels: PixelBuffer?, pixelsPerPoint: CGFloat,
              resolveSource: (() -> URL?)? = nil) {
        release()
        previewID = preview.map(ObjectIdentifier.init)
        self.pixelsPerPoint = pixelsPerPoint
        guard preview != nil else { return }
        if let pixels {
            buffer = pixels
        } else {
            lazySource = url
            lazySourceResolver = resolveSource
            if isPicking || isMeasuringTool { decodeIfNeeded() }
        }
    }

    private func decodeIfNeeded() {
        guard buffer == nil, decodeTask == nil, let url = lazySourceResolver?() ?? lazySource else { return }
        let previous = previousDecode
        let expectedGeneration = generation
        let task = Task.detached(priority: .userInitiated) {
            _ = await previous?.value
            guard !Task.isCancelled else { return nil as PixelBuffer? }
            return autoreleasepool {
                ScreenshotImageLoader.uprightImage(at: url).flatMap(PixelBuffer.init(image:))
            }
        }
        decodeTask = task
        previousDecode = task
        Task { [weak self] in
            let decoded = await task.value
            guard let self, generation == expectedGeneration else { return }
            decodeTask = nil
            lazySource = nil // once, even when it fails
            lazySourceResolver = nil
            buffer = decoded
            catchUp()
        }
    }

    /// The canvas's purged pixels are back.
    func pixelsReturned() {
        refills &+= 1
        // Without a buffer its first decode is still to come, and catches up then.
        if buffer != nil { catchUp() }
    }

    /// Does what was asked for while there were no pixels to read.
    private func catchUp() {
        // Purged again since: the next return does it.
        guard !awaitsPixels else { return }
        if let hover = lastHover {
            let color = buffer?.pixel(at: hover.location, imageFrame: hover.imageFrame)
                .flatMap { buffer?.color(x: $0.x, y: $0.y) }
            if color != hovered { hovered = color }
        }
        if let pending = pendingCopy {
            pendingCopy = nil
            if let color = buffer?.pixel(at: pending.location, imageFrame: pending.imageFrame)
                .flatMap({ buffer?.color(x: $0.x, y: $0.y) }) {
                applyCopy(color.hex)
            }
        }
        if !pendingMeasurePoints.isEmpty {
            let queued = pendingMeasurePoints
            pendingMeasurePoints.removeAll()
            for point in queued {
                placeMeasurePoint(at: point.location, imageFrame: point.imageFrame)
            }
        }
        if let action = pendingAction {
            pendingAction = nil
            if let buffer { action(buffer) }
        }
    }

    func release() {
        generation = UUID()
        decodeTask?.cancel()
        decodeTask = nil
        lazySource = nil
        lazySourceResolver = nil
        lastHover = nil
        pendingCopy = nil
        pendingMeasurePoints.removeAll()
        pendingAction = nil
        clearCopied?.cancel()
        clearCopied = nil
        copiedHex = nil
        previewID = nil
        buffer = nil
        hovered = nil
        measuring = nil
        isSensitiveMeasuring = false
        includesMeasureBorder = false
        twoPoint = PixelTwoPoint()
        measureRestPoint = nil
        endLoupeShift()
        loupeShowsCopy = false
    }

    /// Forgets Shift, as when the window stops being key and its release would never arrive.
    func endLoupeShift() {
        loupeShift = PixelLoupeShift()
    }

    /// Follows the pointer, in canvas points after the camera's unproject;
    /// nil once it leaves the canvas. Casual hover never starts a lazy full-res decode.
    func hover(_ location: CGPoint?, imageFrame: CGRect) {
        lastHover = location.map { ($0, imageFrame) }
        let buffer = readableBuffer
        let color = location
            .flatMap { buffer?.pixel(at: $0, imageFrame: imageFrame) }
            .flatMap { buffer?.color(x: $0.x, y: $0.y) }
        if color != hovered { hovered = color }
        // Leaving the canvas ends a measurement; the held key's repeats
        // start it again on the way back.
        if location == nil { measuring = nil }
        if let rest = measureRestPoint, location.map({ hypot($0.x - rest.x, $0.y - rest.y) > 3 }) ?? true {
            measureRestPoint = nil
        }
    }

    /// A click with the ruler armed (sd-855v): the first sets the start pixel,
    /// the second the end, and VoiceOver reads the result once.
    func placeMeasurePoint(at location: CGPoint, imageFrame: CGRect) {
        guard let buffer else {
            if needsFullResolution, imageFrame.contains(location) {
                pendingMeasurePoints.append((location, imageFrame))
                decodeIfNeeded()
            }
            return
        }
        let ended = twoPoint.click(at: location, imageFrame: imageFrame, width: buffer.width, height: buffer.height)
        measureRestPoint = ended ? location : nil
        guard ended, let start = twoPoint.start, let end = twoPoint.end else { return }
        let pixels = PixelRuler(from: start, to: end, width: buffer.width, height: buffer.height,
                                imageFrame: imageFrame, pixelsPerPoint: pixelsPerPoint).pixels
        AccessibilityNotification.Announcement(PixelMeasurement.spoken(pixels: pixels, pixelsPerPoint: pixelsPerPoint)).post()
    }

    /// Escape clears a two-point measurement first; false when there's none.
    func clearMeasurePoints() -> Bool {
        let hadPending = !pendingMeasurePoints.isEmpty
        pendingMeasurePoints.removeAll()
        guard twoPoint.start != nil else { return hadPending }
        measureRestPoint = nil
        return twoPoint.clear()
    }

    /// Updates live ruler modifiers (Option for sensitive edges, Shift for outer size).
    func updateMeasureModifiers(_ flags: NSEvent.ModifierFlags, announce: Bool = true) {
        let sensitive = flags.contains(.option)
        let border = flags.contains(.shift)
        let sensitivityChanged = sensitive != isSensitiveMeasuring
        if sensitivityChanged { isSensitiveMeasuring = sensitive }
        if border != includesMeasureBorder { includesMeasureBorder = border }
        if isPicking { loupeShift.shift(isDown: border, at: .now) }
        if announce, sensitivityChanged, isMeasuringTool || measuring != nil {
            AccessibilityNotification.Announcement(measureSensitivity.accessibilityAnnouncement).post()
        }
    }

    /// An arrow key went down (an axis) or up (nil). A measurement starts
    /// only over the image, so elsewhere the arrows reach the focused
    /// control. Returns whether the key was used.
    func measure(_ axis: PixelMeasureAxis?) -> Bool {
        guard let axis else {
            measuring = nil
            return false
        }
        let overLazyImage = (needsFullResolution || awaitsPixels) && (lastHover.map { $0.imageFrame.contains($0.location) } ?? false)
        guard hovered != nil || measuring != nil || overLazyImage else { return false }
        if overLazyImage { decodeIfNeeded() }
        let starting = measuring == nil && !isMeasuringTool
        if measuring != axis { measuring = axis }
        if starting, isSensitiveMeasuring {
            AccessibilityNotification.Announcement(measureSensitivity.accessibilityAnnouncement).post()
        }
        return true
    }

    /// Tab or eyedropper click: puts the hovered colour's hex on the pasteboard.
    /// Only over the image, so elsewhere Tab still moves keyboard focus. On a
    /// downscaled capture not yet decoded, starts the decode and copies once ready, as while purged pixels come back.
    func copyHovered() -> Bool {
        if let hex = hovered?.hex {
            applyCopy(hex)
            return true
        }
        if needsFullResolution || awaitsPixels, let hover = lastHover, hover.imageFrame.contains(hover.location) {
            pendingCopy = hover
            decodeIfNeeded()
            return true
        }
        return false
    }

    private func applyCopy(_ hex: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(hex, forType: .string)
        copiedHex = hex
        loupeShowsCopy = isPicking && loupeShift.isShown
        // The badge shows it; VoiceOver hears it.
        AccessibilityNotification.Announcement("Copied \(hex)").post()
        clearCopied?.cancel()
        clearCopied = Task { [weak self] in
            try? await Task.sleep(for: .seconds(1.5))
            guard !Task.isCancelled else { return }
            self?.copiedHex = nil
        }
    }
}

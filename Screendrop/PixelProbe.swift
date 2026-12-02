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
        didSet { if isPicking { isMeasuringTool = false } }
    }
    /// The dock's ruler is armed: the pointer shows the distance between edges
    /// under it, and clicks measure between two points, until Escape or another tool.
    var isMeasuringTool = false {
        didSet {
            if isMeasuringTool {
                isPicking = false
                updateMeasureModifiers(NSEvent.modifierFlags, announce: false)
            } else if twoPoint.start != nil {
                twoPoint = PixelTwoPoint()
                measureRestPoint = nil
            }
        }
    }
    /// The armed ruler's clicks: a start pixel, then an end (sd-855v).
    private(set) var twoPoint = PixelTwoPoint()
    /// Where the click that ended a measurement landed, in canvas points,
    /// until the pointer moves off it: the result shows alone meanwhile,
    /// without the hover ruler or the loupe over it.
    private(set) var measureRestPoint: CGPoint?

    @ObservationIgnored private var previewID: ObjectIdentifier?
    @ObservationIgnored private var generation = UUID()
    @ObservationIgnored private var decodeTask: Task<PixelBuffer?, Never>?
    @ObservationIgnored private var clearCopied: Task<Void, Never>?

    func image(for preview: CGImage?) -> CGImage? {
        previewID == preview.map(ObjectIdentifier.init) ? buffer?.image : nil
    }

    /// Reads the base image at full resolution, off the main thread. Run
    /// whenever the base image changes: on open, and after a crop or its undo.
    func load(_ url: URL?, preview: CGImage?) async {
        let previous = decodeTask
        release()
        previewID = preview.map(ObjectIdentifier.init)
        let expectedGeneration = generation
        guard let url, preview != nil else { return }
        pixelsPerPoint = CGImageSourceCreateWithURL(url as CFURL, nil)
            .map(AnnotationCanvasExpansion.pixelsPerPoint(of:)) ?? 1
        let task = Task.detached(priority: .userInitiated) {
            // ImageIO cannot interrupt a draw. Don't overlap it with a crop/undo reload.
            _ = await previous?.value
            guard !Task.isCancelled else { return nil as PixelBuffer? }
            return autoreleasepool {
                ScreenshotImageLoader.uprightImage(at: url).flatMap(PixelBuffer.init(image:))
            }
        }
        decodeTask = task
        let decoded = await withTaskCancellationHandler {
            await task.value
        } onCancel: { task.cancel() }
        guard !Task.isCancelled, generation == expectedGeneration else { return }
        decodeTask = nil
        buffer = decoded
    }

    func release() {
        generation = UUID()
        decodeTask?.cancel()
        decodeTask = nil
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
    }

    /// Follows the pointer, in canvas points after the camera's unproject;
    /// nil once it leaves the canvas.
    func hover(_ location: CGPoint?, imageFrame: CGRect) {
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
        guard let buffer else { return }
        let ended = twoPoint.click(on: buffer.pixel(at: location, imageFrame: imageFrame),
                                   nearest: buffer.pixel(at: location, imageFrame: imageFrame, clamped: true))
        measureRestPoint = ended ? location : nil
        guard ended, let start = twoPoint.start, let end = twoPoint.end else { return }
        let pixels = PixelRuler(from: start, to: end, width: buffer.width, height: buffer.height,
                                imageFrame: imageFrame, pixelsPerPoint: pixelsPerPoint).pixels
        AccessibilityNotification.Announcement(PixelMeasurement.spoken(pixels: pixels, pixelsPerPoint: pixelsPerPoint)).post()
    }

    /// Escape clears a two-point measurement first; false when there's none.
    func clearMeasurePoints() -> Bool {
        guard twoPoint.start != nil else { return false }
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
        guard hovered != nil || measuring != nil else { return false }
        let starting = measuring == nil && !isMeasuringTool
        if measuring != axis { measuring = axis }
        if starting, isSensitiveMeasuring {
            AccessibilityNotification.Announcement(measureSensitivity.accessibilityAnnouncement).post()
        }
        return true
    }

    /// Tab: puts the hovered colour's hex on the pasteboard. Only over the
    /// image, so elsewhere Tab still moves the keyboard focus.
    func copyHovered() -> Bool {
        guard let hex = hovered?.hex else { return false }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(hex, forType: .string)
        copiedHex = hex
        // The badge shows it; VoiceOver hears it.
        AccessibilityNotification.Announcement("Copied \(hex)").post()
        clearCopied?.cancel()
        clearCopied = Task { [weak self] in
            try? await Task.sleep(for: .seconds(1.5))
            guard !Task.isCancelled else { return }
            self?.copiedHex = nil
        }
        return true
    }
}

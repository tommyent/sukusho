//
//  AnnotationEditorModel.swift
//  Screendrop
//

import AppKit
import ImageIO
import Observation
import SwiftUI

/// The editor window's model.
///
/// Annotations themselves live in `engine` - the ported drawing-app editor - which owns the
/// document, the selection and the pointer state machine. This type keeps the things that are
/// Screendrop's rather than the engine's: the image being edited, the background recipe, crop, zoom
/// and the inspector's current style.
@MainActor
@Observable
final class AnnotationEditorModel {
    @ObservationIgnored private let annotationEngine = AnnoEditor()
    /// Engine-backed getters must observe the revision even when their view
    /// never reads it directly (for example, the inspector's style controls).
    var engine: AnnoEditor {
        _ = revision
        return annotationEngine
    }
    /// Bumped on every engine change. Views read this to pick up edits the engine made.
    private(set) var revision = 0
    /// Bumped by File › Save As… (⇧⌘S); the editor window opens its save panel.
    private(set) var saveAsRequest = 0

    func requestSaveAs() { saveAsRequest += 1 }
    /// Bumped by File › Save (⌘S from the menu); the editor window saves.
    private(set) var saveRequest = 0

    func requestSave() { saveRequest += 1 }

    /// The display/history image being edited. Used to match the preview item
    /// and to locate the sidecar document.
    var sourceURL: URL?
    /// The untouched image the annotations are rendered on top of. When
    /// re-editing an existing document this is the preserved base image;
    /// otherwise it is the same as `sourceURL`.
    var baseImageURL: URL?
    /// The sidecar predates v2. Its marks exist only in the display image the
    /// editor loaded as its base, so restoring `.base.png` would erase them.
    private var isLegacyDocument = false
    private var unreadableEditDocument = false
    var previewImage: NSImage?
    /// The preview image's pixels, for the canvas's redaction passes to sample.
    @ObservationIgnored private(set) var previewCGImage: CGImage? {
        didSet { cachedGrowthFill = nil }
    }
    /// `previewCGImage` at full resolution, the same bytes, which the window's
    /// `PixelProbe` reads; nil for a downscaled preview, whose probe decodes its own.
    @ObservationIgnored private(set) var pixelBuffer: PixelBuffer?
    /// Where `previewCGImage`'s bytes live. The canvas shows it as its layer's contents, so Core
    /// Animation keeps no copy, and it is volatile while no window showing it is on screen.
    @ObservationIgnored private(set) var previewSurface: PurgeableIOSurface?
    /// The Library's thumbnail of the capture, shown while `load` decodes it.
    private(set) var openingPlaceholder: CGImage?
    @ObservationIgnored private var loadGeneration = 0
    /// Between `load` starting and its image landing; `sourceURL` is still nil then.
    @ObservationIgnored private(set) var isLoading = false

    /// How far annotations past the screenshot's edge grow the canvas, in
    /// image pixels, worked out as the export does. It only changes while
    /// nothing is being drawn, dragged or typed, so the canvas doesn't
    /// rescale under the pointer.
    private(set) var canvasExpansion = AnnotationCanvasExpansion()
    @ObservationIgnored private(set) var imagePixelsPerPoint: CGFloat = 1
    /// Set for a whole press, from before mouse-down can commit a text
    /// edit (the engine is still idle then) until mouse-up.
    @ObservationIgnored private var isPointerDown = false
    @ObservationIgnored private var expansionInputs: (shapes: [AnnoShape], imageSize: CGSize, pixelsPerPoint: CGFloat)?
    @ObservationIgnored private var cachedGrowthFill: CGColor?
    /// Whether the currently displayed `previewImage` is a downscaled copy of
    /// the source (low-resolution preview preference). Exports are unaffected.
    var isPreviewDownscaled = false
    var imageSize: CGSize = .zero

    var selectedTool: AnnotationTool = .select
    var selectedSwatch: AnnotationSwatch = .red
    var strokeWidth: CGFloat = 4
    private var penStyle = (swatch: AnnotationSwatch.red, width: CGFloat(4))
    private var highlighterStyle = (swatch: AnnotationStylePreset.defaultHighlighterSwatch,
                                    width: AnnotationSizeStops.defaultHighlighterWidth)
    /// Selection can display a marker's style while Select (or another tool) remains armed.
    private var isHighlighterStyle = false
    var geoFill: AnnoFillStyle = .none
    var handDrawn = false
    var magnifierZoom: CGFloat = 3
    var magnifierShape: MagnifierShape = .roundedSquare
    var redactionDensity: CGFloat = 0.55
    var backgroundSettings = AnnotationBackgroundSettings() {
        willSet {
            if !isRestoringHistory, !isInspectorEditing, !isPointerDown,
               newValue != backgroundSettings { commitTextEditing() }
        }
        didSet {
            // Wallpaper pickers set the remembered asset before selecting its style.
            var previous = oldValue
            previous.customWallpaper = backgroundSettings.customWallpaper
            guard previous != backgroundSettings else { return }
            if !isInspectorEditing, !isPointerDown { recordHistoryChange(force: true) }
        }
    }
    var appliedBackgroundPresetID: AnnotationBackgroundPreset.ID?
    /// A fill shown on the canvas while the pointer rests on it in the
    /// background picker. Never saved, exported or put in history;
    /// picking it writes the settings.
    var previewBackground: AnnotationBackgroundStyle?
    var errorMessage: String?
    /// Camera's last values while its switch is off. Kept for this editor
    /// window, not saved with the capture.
    @ObservationIgnored private var cameraSwitch = AnnotationCameraSwitch()
    var isSmartRedacting = false
    var smartRedactionMessage: String?

    // MARK: Crop
    /// Whether the modal crop overlay is currently active.
    var isCropping = false {
        didSet { scheduleIdleSave() }
    }
    /// The working crop selection in image pixels (top-left origin), on
    /// whole pixels. Only meaningful while `isCropping` is true.
    var cropPixelRect: CGRect = .zero
    /// The crop drag in progress (AnnotationEditorCrop.swift).
    var cropDrag: CropDrag?
    /// The aspect-ratio constraint applied while cropping.
    var cropAspect: CropAspectRatio = .freeform

    // MARK: Zoom & pan
    /// The rendered camera and active gesture are committed as one value.
    var canvasViewport = AnnotationCanvasViewport() {
        didSet {
            if isCropDragging, canvasViewport.frame != oldValue.frame {
                reapplyCropDragAfterViewportChange()
            }
        }
    }
    /// Bumped when the viewport has been placed where the image already shows
    /// and should now animate to the fit; the canvas runs that animation.
    var canvasRevealID = 0
    /// While cropping, the image is fit with this much breathing room (in
    /// points) on every side so the crop handles and edges stay clear of the
    /// viewport border and top dock.
    static let cropHandleMargin: CGFloat = 26

    // Text style defaults (applied to new text, updated when selecting existing text)
    var textFontFamily: AnnoFontFamily = .pro
    /// A face outside the SF families, by PostScript name; nil is the family.
    var textFontFace: String?
    var textFontSize: CGFloat = 48
    var textIsBold = true
    var textIsItalic = false
    var textIsUnderline = false
    var textAlignment: NSTextAlignment = .left
    var textBoxStyle: TextBoxStyle = .plain
    /// New plain text gets a light halo, so it reads over a busy screenshot (Fable #10).
    var textHalo = true

    private var history: [EditSnapshot] = []
    /// The state this window opened on, for Revert To › Last Opened. Kept
    /// apart from `history`, which drops its oldest steps.
    private var openedSnapshot: EditSnapshot?
    private var openedSessionDocument: AnnotationDocument?
    private var sessionOpenedAt = Date()
    private var keptOpeningSession = false
    private var sessionSnapshotFailureMessage: String?
    private(set) var sessionSnapshots: [CaptureSessionSnapshot] = []
    var previousSessionSnapshots: [CaptureSessionSnapshot] {
        sessionSnapshots.filter { $0.openedAt != sessionOpenedAt }
    }
    private var historyIndex = 0
    private var isRestoringHistory = false
    private var inspectorEditingDepth = 0
    private var isInspectorEditing: Bool { inspectorEditingDepth > 0 }
    private var croppedInSession = false
    private var ownedCropURLs: Set<URL> = []

    @ObservationIgnored private var wallpaperCacheLease: BoundedCGImageCache.Lease?
    @ObservationIgnored private var smartRedactionTask: Task<Void, Never>?
    private var smartRedactionGeneration = UUID()

    @ObservationIgnored private let renderSave: (AnnotationSaveSnapshot) async throws -> URL

    init(renderSave: @escaping (AnnotationSaveSnapshot) async throws -> URL = { try await $0.render() }) {
        self.renderSave = renderSave
        engine.tool = selectedTool
        engine.onTextReplacementBoundary = { [weak self] in self?.recordHistoryChange(force: true) }
        engine.onTextEditingCommitted = { [weak self] in
            guard let self, !isInspectorEditing else { return }
            recordHistoryChange(force: true)
        }
        engine.onChange = { [weak self] in
            guard let self else { return }
            selectedTool = engine.tool
            recordHistoryChange()
            revision &+= 1
            updateCanvasExpansion()
        }
    }

    // MARK: - Canvas growth

    /// The screenshot's edge color, which fills the grown area.
    var canvasGrowthFill: CGColor {
        if let cachedGrowthFill { return cachedGrowthFill }
        guard let previewCGImage else { return CGColor(gray: 1, alpha: 1) }
        let fill = AnnotationCanvasExpansion.edgeColor(
            of: previewCGImage,
            colorSpace: AnnotationRenderer.exportColorSpace(for: previewCGImage)
        )
        cachedGrowthFill = fill
        return fill
    }

    private func updateCanvasExpansion() {
        guard !isPointerDown, case .idle = engine.interaction, editingTextID == nil else { return }
        let shapes = shapes
        if let inputs = expansionInputs, inputs.shapes == shapes,
           inputs.imageSize == imageSize, inputs.pixelsPerPoint == imagePixelsPerPoint {
            return
        }
        expansionInputs = (shapes, imageSize, imagePixelsPerPoint)
        let expansion = AnnotationCanvasExpansion(shapes: shapes, imageSize: imageSize, pixelsPerPoint: imagePixelsPerPoint)
        if expansion != canvasExpansion { canvasExpansion = expansion }
    }

    // MARK: - Engine surface

    var shapes: [AnnoShape] { engine.shapes }
    var bindings: [ArrowBinding] { engine.document.bindings }
    var selectionCount: Int { engine.selectedIds.count }
    var editingTextID: AnnoShapeID? { engine.editingTextId }

    var isTransformingExistingAnnotation: Bool {
        switch engine.interaction {
        case .translating, .resizing, .rotating, .draggingArrowHandle, .draggingTextTail, .draggingMagnifier: true
        default: false
        }
    }

    var selectedShape: AnnoShape? {
        engine.selectedIds.count == 1 ? engine.selectedShapes.first : nil
    }

    var inspectedTool: AnnotationTool? {
        selectedShape?.tool.paletteTool
            ?? engine.selectedShapes.first?.tool.paletteTool
            ?? (selectedTool.createsAnnotation ? selectedTool : nil)
    }

    var isColorStyleAvailable: Bool { isStyleAvailable { $0.supportsColorStyle } }
    var isStrokeStyleAvailable: Bool { isStyleAvailable { $0.supportsStrokeStyle } }
    var strokeWidthStops: [CGFloat] {
        AnnotationSizeStops.lineWidths(selectedTools: engine.selectedShapes.map(\.tool), armedTool: selectedTool)
    }
    var isHandDrawnStyleAvailable: Bool { isStyleAvailable { $0.supportsHandDrawnStyle } }
    var isRedactionStyleAvailable: Bool { isStyleAvailable { $0.supportsRedactionDensityStyle } }
    var isFillStyleAvailable: Bool {
        isStyleAvailable { $0.paletteTool == .rectangle || $0 == .ellipse }
    }

    var hasInspectorStyleControls: Bool {
        // Colour and width are in the tool dock's pill, not the inspector.
        isTextStyleAvailable || isRedactionStyleAvailable || isFillStyleAvailable
            || isHandDrawnStyleAvailable || inspectedTool == .magnifier
    }

    private func isStyleAvailable(_ supportsStyle: (AnnotationTool) -> Bool) -> Bool {
        let selected = engine.selectedShapes
        if selected.isEmpty {
            return inspectedTool.map(supportsStyle) ?? false
        }
        return selected.contains { supportsStyle($0.tool) }
    }

    // MARK: - Loading

    /// Opens `url`. The image is decoded off the main thread; nothing else
    /// changes until it lands, so a save can't run on a half-loaded editor.
    func load(url: URL?, dismiss: DismissAction) async {
        idleSaveTask?.cancel()
        cancelSmartRedaction()
        cameraSwitch = AnnotationCameraSwitch()
        loadGeneration &+= 1
        let generation = loadGeneration
        guard let url else {
            dismiss()
            return
        }
        isLoading = true

        let document: AnnotationDocument?
        let unreadableDocument: Bool
        do {
            document = try ScreenshotHistoryStore.shared.loadEditDocument(for: url)
            unreadableDocument = false
        } catch {
            document = nil
            unreadableDocument = true
        }
        let candidateBaseURL = ScreenshotHistoryStore.baseImageURL(for: url)
        // Background-only and crop-only edits still have a preserved base.
        // Reopening their composite would bake the previous styling into the
        // image and apply it again. Legacy v1 shapes remain raster-only.
        let usesStoredBase = document.map { $0.version >= 2 } ?? false
            && FileManager.default.fileExists(atPath: candidateBaseURL.path)
        let renderSourceURL = usesStoredBase ? candidateBaseURL : url

        openingPlaceholder = CaptureLibraryThumbnails.shared.cachedImage(for: url)
        let downscales = ScreendropPreferences.lowResolutionEditorPreview
        let image = await Task.detached(priority: .userInitiated) {
            ScreenshotImageLoader.editorImage(at: renderSourceURL, downscalesLarge: downscales)
        }.value
        // Closed, or opened again, while it decoded.
        guard !Task.isCancelled, loadGeneration == generation else { return }
        openingPlaceholder = nil
        isLoading = false

        isRestoringHistory = true
        defer { isRestoringHistory = false }
        history.removeAll()
        historyIndex = 0
        openedSnapshot = nil
        openedSessionDocument = nil
        keptOpeningSession = false
        sessionSnapshotFailureMessage = nil
        sessionSnapshots = []
        inspectorEditingDepth = 0
        croppedInSession = false
        lastSaveSucceeded = nil
        unreadableEditDocument = unreadableDocument
        isLegacyDocument = document.map { $0.version < 2 } ?? false

        wallpaperCacheLease = AnnotationBackgroundRenderer.beginWallpaperUse()
        removeOwnedCropFiles()
        applyAnnotationPreset()
        resetZoom()
        sourceURL = url

        if usesStoredBase, let document {
            backgroundSettings = document.backgroundSettings
            appliedBackgroundPresetID = nil
        } else {
            let presetStore = AnnotationBackgroundPresetStore.shared
            let activePreset = presetStore.activePreset
            backgroundSettings = document?.backgroundSettings ?? activePreset?.settings ?? AnnotationBackgroundSettings()
            appliedBackgroundPresetID = document == nil ? activePreset?.id : nil
        }

        baseImageURL = renderSourceURL
        showImage(image)

        engine.viewport = AnnoViewport(imageFrame: .zero, imageSize: imageSize)
        // Pasted pictures' pixels, before the shapes that show them (sd-eec).
        engine.imageAssets = (document?.images ?? [:]).compactMapValues(AnnoImageAsset.init(data:))
        var snapshot = AnnoDocument.Snapshot(shapes: document?.shapes ?? [], bindings: document?.bindings ?? [])
        // Before version 3, shapes were placed on the raw pixel grid, while the page is now the
        // upright image. Move them so a mask still covers what it covered in the saved export.
        if let document, document.version < 3 {
            snapshot = snapshot.uprighted(exifOrientation: image?.orientation ?? 1, uprightSize: imageSize)
        }
        engine.replaceDocument(
            shapes: snapshot.shapes,
            bindings: snapshot.bindings
        )
        engine.tool = selectedTool

        isCropping = false
        cropPixelRect = cropBounds
        cropDrag = nil
        cropAspect = .freeform
        errorMessage = unreadableEditDocument ? AnnotationDocumentReadError.unreadable.localizedDescription : nil
        smartRedactionMessage = nil

        if previewImage == nil || imageSize == .zero {
            errorMessage = "Unable to load screenshot."
        }

        markSaved()
    }

    /// Shows a decoded base image; nil clears it. Crop and Undo decode theirs
    /// here, on the main thread, as they always have.
    private func showImage(_ image: ScreenshotImageLoader.EditorImage?) {
        imageSize = image?.size ?? .zero
        imagePixelsPerPoint = image?.pixelsPerPoint ?? 1
        isPreviewDownscaled = image?.isDownscaled ?? false
        pixelBuffer = image?.pixels
        previewSurface = image?.surface
        previewCGImage = image?.preview
        previewImage = image.map { NSImage(cgImage: $0.preview, size: CGSize(width: $0.preview.width, height: $0.preview.height)) }
    }

    private func decodeImage(at url: URL) -> ScreenshotImageLoader.EditorImage? {
        ScreenshotImageLoader.editorImage(at: url, downscalesLarge: ScreendropPreferences.lowResolutionEditorPreview)
    }

    func releaseEditorResources() {
        idleSaveTask?.cancel()
        idleSaveTask = nil
        loadGeneration &+= 1
        openingPlaceholder = nil
        isLoading = false
        isRestoringHistory = true
        defer { isRestoringHistory = false }
        cancelSmartRedaction()
        wallpaperCacheLease = nil
        // A closed SwiftUI scene can outlive its window. Release decoded
        // pixels and edit history now instead of waiting for model deinit.
        savedSnapshot = nil
        sourceURL = nil
        baseImageURL = nil
        showImage(nil)
        isCropping = false
        cropPixelRect = .zero
        cropDrag = nil
        cropAspect = .freeform
        history.removeAll()
        historyIndex = 0
        openedSnapshot = nil
        openedSessionDocument = nil
        keptOpeningSession = false
        sessionSnapshotFailureMessage = nil
        sessionSnapshots = []
        inspectorEditingDepth = 0
        croppedInSession = false
        engine.release()
        removeOwnedCropFiles()
    }

    private(set) var isCommitting = false
    private var blockingCommitCount = 0
    var isBlockingCommit: Bool { blockingCommitCount > 0 }
    @ObservationIgnored private var commitTask: Task<URL?, Error>?
    @ObservationIgnored private var idleSaveTask: Task<Void, Never>?
    @ObservationIgnored private var pendingSaveBaseURL: URL?
    @ObservationIgnored private var saveFailureMessage: String?
    /// The window also excludes native IME composition and sheets.
    @ObservationIgnored var allowsIdleSave: () -> Bool = { true }
    static let idleSaveDelay: Duration = .seconds(2)

    func validateEditDocument() throws {
        guard !unreadableEditDocument else { throw AnnotationDocumentReadError.unreadable }
        if let sourceURL { _ = try ScreenshotHistoryStore.shared.loadEditDocument(for: sourceURL) }
    }

    /// Renders the composite, writes the `.sukusho` sidecar, and repoints
    /// the editor at the preserved base image so continued edits don't re-bake
    /// annotations onto an already-composited picture. Returns nil when there
    /// is nothing to persist or an idle save is not eligible.
    ///
    /// This is the only thing that puts annotations on disk, so every save -
    /// closing, quitting, ⌘C, ⌘S, Upload and the saves at a pause - goes
    /// through it. Explicit actions wait for an idle render, then capture
    /// the latest state.
    @discardableResult
    func commitEdits(idle: Bool = false) async throws -> URL? {
        if !idle {
            idleSaveTask?.cancel()
            blockingCommitCount += 1
        }
        defer { if !idle { blockingCommitCount -= 1 } }
        while let running = commitTask {
            // An explicit request retries even if the preceding idle save failed.
            _ = try? await running.value
        }
        if idle {
            try Task.checkCancellation()
            guard canSaveInBackground else { return nil }
        }
        guard sourceURL != nil else { return nil }
        isCommitting = true
        let task = Task { @MainActor in
            defer {
                commitTask = nil
                isCommitting = false
            }
            do {
                return try await persistEdits(idle: idle)
            } catch {
                let message = "Failed to save annotation: \(error.localizedDescription)"
                saveFailureMessage = message
                errorMessage = message
                throw error
            }
        }
        commitTask = task
        return try await task.value
    }

    /// One timer is also the single coalesced request behind an in-flight save.
    func scheduleIdleSave(after delay: Duration = AnnotationEditorModel.idleSaveDelay) {
        idleSaveTask?.cancel()
        idleSaveTask = nil
        guard !isRestoringHistory, hasUnsavedChanges, !isBlockingCommit else { return }
        idleSaveTask = Task { [weak self] in
            do {
                try await Task.sleep(for: delay)
                guard let self, let sourceURL = self.sourceURL else { return }
                if let resultURL = try await self.commitEdits(idle: true), !Task.isCancelled {
                    _ = await ScreenshotPreviewStack.shared.applyAnnotation(
                        originalURL: sourceURL, historyURL: resultURL, updatesClipboard: false
                    )
                }
            } catch is CancellationError {
                // A newer completed edit replaces this request.
            } catch {
                // The shared commit records failures before releasing its waiters.
            }
        }
    }

    private func persistEdits(idle: Bool) async throws -> URL? {
        guard let sourceURL else { return nil }
        if idle { guard hasUnsavedChanges, isIdleForSaving else { return nil } }
        var saved = false
        var identity = sourceURL
        defer {
            if self.sourceURL == identity {
                lastSaveSucceeded = saved
                if saved {
                    if errorMessage == saveFailureMessage { errorMessage = nil }
                    saveFailureMessage = nil
                }
            }
        }
        try validateEditDocument()
        if !idle {
            commitTextEditing()
            inspectorEditingDepth = 0
            recordHistoryChange(force: true)
        }
        if hasUnsavedChanges { try keepOpeningSession() }
        var committedSnapshot = currentSnapshot()
        // Revert To › Original: nothing on the kept original, which becomes
        // the image again rather than a render of it.
        let originalURL = ScreenshotHistoryStore.originalImageURL(for: sourceURL)
        let isOriginal = committedSnapshot.baseImageURL == originalURL
        let baseChanged = committedSnapshot.baseImageURL != savedSnapshot?.baseImageURL
        let hasContent = !committedSnapshot.shapes.isEmpty || backgroundSettings.hasRenderableContent
            || (!isOriginal && (self.isCropped || baseChanged))
        // A pre-v2 sidecar has nothing the editor can remove: its marks are the image.
        let hadDocument = !isLegacyDocument && ScreenshotHistoryStore.shared.hasEditDocument(for: sourceURL)

        // Nothing drawn and nothing previously saved: there is no work to lose.
        guard hasContent || hadDocument || (isOriginal && baseChanged) else {
            markSaved()
            saved = true
            return nil
        }

        // A disk commit may replace the base file. Render from retained pixels,
        // also keeping them alive if new edits trim their undo-history entry.
        guard preserveHistoryImage(), let baseURL = baseImageURL else { throw CocoaError(.fileWriteUnknown) }
        committedSnapshot = currentSnapshot()
        pendingSaveBaseURL = baseURL
        defer {
            pendingSaveBaseURL = nil
            removeOwnedCropFiles(keepingHistory: true)
        }
        let snapshot = AnnotationSaveSnapshot(
            baseURL: baseURL,
            document: AnnotationDocument(
                shapes: committedSnapshot.shapes,
                bindings: committedSnapshot.bindings,
                background: backgroundSettings,
                images: AnnotationDocument.images(for: committedSnapshot.shapes, from: engine.imageAssets)
            ),
            images: engine.images,
            background: backgroundSettings
        )

        let resultURL: URL
        if hasContent {
            let annotatedURL = try await renderSave(snapshot)
            defer { try? FileManager.default.removeItem(at: annotatedURL) }
            resultURL = try ScreenshotHistoryStore.shared.commitAnnotations(
                displayURL: sourceURL, baseURL: baseURL, renderedURL: annotatedURL, document: snapshot.document
            )
        } else {
            // All annotations were cleared on a previously-edited image:
            // restore its base, or the original after a revert.
            resultURL = try ScreenshotHistoryStore.shared.removeAnnotations(
                displayURL: sourceURL, restoringFrom: isOriginal ? originalURL : nil
            )
        }

        guard self.sourceURL == sourceURL else { return resultURL }
        identity = EditorSaveIdentity.afterSave(editing: sourceURL, savedTo: resultURL,
                                                isHistory: ScreenshotHistoryStore.shared.isHistoryURL)
        if identity != sourceURL {
            self.sourceURL = identity
            // The capture began with this save, so there is no earlier session of it to keep.
            keptOpeningSession = true
        }
        // A crop or undo/redo during the render owns the live base now.
        if baseImageURL == baseURL {
            let storedBase = hasContent ? ScreenshotHistoryStore.baseImageURL(for: resultURL) : resultURL
            rebaseHistoryImage(from: baseURL, to: storedBase)
            baseImageURL = storedBase
            committedSnapshot.baseImageURL = storedBase
            syncPreviewSurfaceRefillURL()
        }
        isLegacyDocument = false
        savedSnapshot = committedSnapshot
        saved = true
        // Undo can briefly return to the old saved baseline mid-render, leaving
        // no queued request until this older snapshot becomes the saved one.
        if idle, hasUnsavedChanges, idleSaveTask == nil { scheduleIdleSave() }
        return resultURL
    }

    // MARK: - Unsaved changes

    /// Everything a commit would persist. The crop rides along as the base
    /// image URL, since cropping replaces the image the annotations render on
    /// rather than adding anything to the document.
    private struct EditSnapshot: Equatable {
        var baseImageURL: URL?
        var imageSize: CGSize
        var isCropped: Bool
        var shapes: [AnnoShape]
        var bindings: [ArrowBinding]
        var background: StoredBackground
    }

    private var savedSnapshot: EditSnapshot?

    private func currentSnapshot() -> EditSnapshot {
        EditSnapshot(
            baseImageURL: baseImageURL,
            imageSize: imageSize,
            isCropped: croppedInSession,
            shapes: shapes,
            bindings: bindings,
            background: StoredBackground(backgroundSettings)
        )
    }

    /// What a save would write now. Two compare equal when nothing was edited
    /// in between; hovering or selecting a shape doesn't count.
    var editState: some Equatable {
        _ = revision
        return currentSnapshot()
    }

    /// Whether closing now would throw work away. The baseline is taken at the
    /// end of `load` rather than from an empty document, so a background
    /// preset applied automatically on open is not mistaken for a user edit.
    var hasUnsavedChanges: Bool {
        // The engine isn't observable; touching `revision` is what makes this
        // recompute when a shape is drawn, moved, or deleted.
        _ = revision
        guard sourceURL != nil, let savedSnapshot else { return false }
        return currentSnapshot() != savedSnapshot
    }

    /// Whether the last commit in this window worked; nil before the first.
    private(set) var lastSaveSucceeded: Bool?

    /// The window subtitle. Nothing on open, since load's default style is
    /// baselined, not written; then Edited, Saving…, Saved (until the next
    /// edit) or Not Saved (until a save works or nothing is left unsaved).
    var saveStatus: String {
        if isCommitting { return "Saving…" }
        guard hasUnsavedChanges else { return lastSaveSucceeded == true ? "Saved" : "" }
        return lastSaveSucceeded == false ? "Not Saved" : "Edited"
    }

    /// A background snapshot must not end canvas text editing or split a
    /// pointer/inspector gesture. Native IME composition and sheets also wait.
    private var isIdleForSaving: Bool {
        guard !isCropping, editingTextID == nil, !isPointerDown, !isInspectorEditing,
              case .idle = engine.interaction else { return false }
        return allowsIdleSave()
    }

    /// Whether a save nobody asked for may start: dirty, no save or explicit
    /// request in progress, and no unfinished interaction. Editing stays enabled.
    var canSaveInBackground: Bool {
        hasUnsavedChanges && !isCommitting && !isBlockingCommit && isIdleForSaving
    }

    /// Re-baselines after a successful commit, and at the end of a load,
    /// where the first baseline is also what Last Opened returns to.
    func markSaved() {
        savedSnapshot = currentSnapshot()
        if history.isEmpty {
            history = [currentSnapshot()]
            historyIndex = 0
            openedSnapshot = savedSnapshot
            sessionOpenedAt = Date()
            openedSessionDocument = AnnotationDocument(
                shapes: shapes, bindings: bindings, background: backgroundSettings,
                images: AnnotationDocument.images(for: shapes, from: engine.imageAssets)
            )
            if let sourceURL {
                do { sessionSnapshots = try sessionStore(for: sourceURL).entries() }
                catch { errorMessage = "Unable to read session snapshots: \(error.localizedDescription)" }
            }
        }
    }

    /// A continuous inspector drag is one document edit.
    func setInspectorEditing(_ editing: Bool) {
        if editing {
            recordHistoryChange(force: true)
            inspectorEditingDepth += 1
        } else if inspectorEditingDepth > 0 {
            inspectorEditingDepth -= 1
            if !isInspectorEditing { recordHistoryChange(force: true) }
        }
    }

    private func recordHistoryChange(force: Bool = false) {
        guard !isRestoringHistory, !history.isEmpty else { return }
        if !force {
            guard !isInspectorEditing, !isPointerDown, editingTextID == nil,
                  case .idle = engine.interaction else { return }
        }
        let snapshot = currentSnapshot()
        defer { scheduleIdleSave() }
        guard snapshot != history[historyIndex] else { return }
        do { try keepOpeningSession() }
        catch {
            let message = "Unable to keep the opening session: \(error.localizedDescription)"
            if sessionSnapshotFailureMessage != message {
                sessionSnapshotFailureMessage = message
                errorMessage = message
            }
        }
        history.removeSubrange((historyIndex + 1)..<history.count)
        history.append(snapshot)
        if history.count > 201 { history.removeFirst() }
        historyIndex = history.count - 1
        removeOwnedCropFiles(keepingHistory: true)
    }

    // MARK: - Pointer

    /// Keep the engine's camera in step with where the canvas is drawing the image.
    func updateViewport(imageFrame: CGRect) {
        engine.viewport = AnnoViewport(imageFrame: imageFrame, imageSize: imageSize)
    }

    private func pointer(at location: CGPoint) -> PointerInfo {
        let flags = NSEvent.modifierFlags
        let screenPoint = Vec(location)
        return PointerInfo(
            screenPoint: screenPoint,
            pagePoint: engine.screenToPage(screenPoint),
            shift: flags.contains(.shift),
            alt: flags.contains(.option),
            command: flags.contains(.command)
        )
    }

    func beginInteraction(at location: CGPoint, imageFrame: CGRect, boundaryFrame: CGRect) {
        guard !isCropping else { return }
        isPointerDown = true
        updateViewport(imageFrame: imageFrame)
        var info = pointer(at: location)
        // SwiftUI's drag gesture does not carry a click count. The mouse event
        // that opened it does, and a double-click is a second press with count 2.
        if let event = NSApp.currentEvent, event.type == .leftMouseDown || event.type == .leftMouseDragged {
            info.clickCount = event.clickCount
        }
        engine.pointerDown(info)
        selectedTool = engine.tool
        syncStyleFromSelection(includingFill: engine.choseSelection)
    }

    func updateInteraction(to location: CGPoint, imageFrame: CGRect, boundaryFrame: CGRect) {
        guard !isCropping else { return }
        updateViewport(imageFrame: imageFrame)
        engine.pointerMove(pointer(at: location))
        selectedTool = engine.tool
    }

    func endInteraction(at location: CGPoint, imageFrame: CGRect, boundaryFrame: CGRect) {
        // pointerUp's closing notification, once the engine is idle, then
        // recomputes the growth.
        isPointerDown = false
        guard !isCropping else { return }
        updateViewport(imageFrame: imageFrame)
        // A shape snapped from a stroke is already in the current style, apart from its empty
        // fill, which must not become the next rectangle's.
        let snapped = if case .snapped = engine.interaction { true } else { false }
        engine.pointerUp(pointer(at: location))
        selectedTool = engine.tool
        if !snapped { syncStyleFromSelection(includingFill: engine.choseSelection) }
    }

    func hoveredAnnotation(at location: CGPoint, imageFrame: CGRect, boundaryFrame: CGRect) -> AnnoShape? {
        guard !isCropping, boundaryFrame.contains(location) else { return nil }
        updateViewport(imageFrame: imageFrame)
        return engine.hitShape(at: engine.screenToPage(Vec(location)))
    }

    func updateHoveredAnnotation(at location: CGPoint?, imageFrame: CGRect, boundaryFrame: CGRect) {
        guard !isPointerDown, !NSEvent.modifierFlags.contains(.command), let location else {
            engine.setHoveredShape(nil)
            return
        }
        engine.setHoveredShape(hoveredAnnotation(at: location, imageFrame: imageFrame, boundaryFrame: boundaryFrame)?.id)
    }

    /// Whether a selection handle sits under the pointer, so the canvas can show a resize cursor.
    func hoveredHandle(at location: CGPoint, imageFrame: CGRect) -> AnnoSelectionHandle? {
        updateViewport(imageFrame: imageFrame)
        return engine.handle(at: Vec(location))
    }

    // MARK: - Tools and style

    /// True when a selection handled Copy, including a failure that mustn't finish the editor.
    func copySelectedAnnotations(to pasteboard: NSPasteboard = .general) -> Bool {
        guard !engine.selectedShapes.isEmpty else { return false }
        if !engine.copySelection(to: pasteboard) { errorMessage = "Unable to copy the selected annotations." }
        return true
    }

    func paste(from pasteboard: NSPasteboard = .general) -> Bool {
        guard !isCropping, imageSize != .zero else { return false }
        if pasteboard.availableType(from: [AnnoEditor.annotationPasteboardType]) != nil {
            guard engine.pasteAnnotations(from: pasteboard) else {
                errorMessage = "Unable to paste the copied annotations."
                return false
            }
            syncStyleFromSelection()
            return true
        }
        return pasteImage(from: pasteboard)
    }

    /// Cmd-V with a picture on the pasteboard adds it as an annotation, selected (sd-eec). False
    /// without one, or with no screenshot to put it on, so the key passes on.
    func pasteImage(from pasteboard: NSPasteboard = .general) -> Bool {
        guard !isCropping, imageSize != .zero,
              let data = AnnoImageAsset.pasteboardData(pasteboard),
              let asset = AnnoImageAsset(data: data) else { return false }
        commitTextEditing()
        engine.insertImage(asset)
        return true
    }

    func selectTool(_ tool: AnnotationTool) {
        rememberDrawingStyle()
        if tool.supportsColorStyle {
            isHighlighterStyle = tool == .highlighter
            let style = isHighlighterStyle ? highlighterStyle : penStyle
            selectedSwatch = style.swatch
            strokeWidth = style.width
        }
        if tool == .filledRectangle { geoFill = .solid; engine.currentGeoFill = .solid }
        selectedTool = tool.paletteTool
        engine.tool = selectedTool
        saveAnnotationPreset()
    }

    func setGeoFill(_ fill: AnnoFillStyle) {
        geoFill = fill
        engine.currentGeoFill = fill
        saveAnnotationPreset()
        engine.applyStyleToSelection { shape in
            if case var .geo(props) = shape.kind {
                props.fill = fill
                shape.kind = .geo(props)
            }
        }
    }

    func setMagnifierZoom(_ zoom: CGFloat) {
        guard zoom.isFinite, (1...8).contains(zoom) else { return }
        magnifierZoom = zoom
        engine.currentMagnifierZoom = Double(zoom)
        engine.applyStyleToSelection { shape in
            if case var .magnifier(props) = shape.kind {
                props.loupeSize = props.ringSize * Double(zoom)
                shape.kind = .magnifier(props)
            }
        }
    }

    func setMagnifierShape(_ shape: MagnifierShape) {
        magnifierShape = shape
        engine.currentMagnifierShape = shape
        engine.applyStyleToSelection { annotation in
            if case var .magnifier(props) = annotation.kind {
                props.shape = shape
                annotation.kind = .magnifier(props)
            }
        }
    }

    func setHandDrawn(_ enabled: Bool) {
        handDrawn = enabled
        engine.currentDash = enabled ? .draw : .solid
        saveAnnotationPreset()
        engine.applyStyleToSelection { shape in
            switch shape.kind {
            case var .geo(props): props.dash = enabled ? .draw : .solid; shape.kind = .geo(props)
            case var .arrow(props) where props.isHighlighter != true:
                props.dash = enabled ? .draw : .solid; shape.kind = .arrow(props)
            default: break
            }
        }
    }

    func setSwatch(_ swatch: AnnotationSwatch) {
        selectedSwatch = swatch
        engine.currentSwatch = swatch
        saveAnnotationPreset()

        engine.applyStyleToSelection { shape in
            switch shape.kind {
            case var .geo(p): p.swatch = swatch; shape.kind = .geo(p)
            case var .draw(p): p.swatch = swatch; shape.kind = .draw(p)
            case var .arrow(p): p.swatch = swatch; shape.kind = .arrow(p)
            case var .text(p): p.swatch = swatch; shape.kind = .text(p)
            case var .numbered(p): p.swatch = swatch; shape.kind = .numbered(p)
            case var .magnifier(p): p.swatch = swatch; shape.kind = .magnifier(p)
            case .redaction, .highlight, .image: break
            }
        }
    }

    func setSwatchAlpha(_ alpha: CGFloat) {
        guard alpha.isFinite else { return }
        selectedSwatch = selectedSwatch.withAlpha(alpha)
        engine.currentSwatch = selectedSwatch
        saveAnnotationPreset()

        // A mixed-colour selection keeps each shape's own RGB.
        engine.applyStyleToSelection { shape in
            switch shape.kind {
            case var .geo(p): p.swatch = p.swatch.withAlpha(alpha); shape.kind = .geo(p)
            case var .draw(p): p.swatch = p.swatch.withAlpha(alpha); shape.kind = .draw(p)
            case var .arrow(p): p.swatch = p.swatch.withAlpha(alpha); shape.kind = .arrow(p)
            case var .text(p): p.swatch = p.swatch.withAlpha(alpha); shape.kind = .text(p)
            case var .numbered(p): p.swatch = p.swatch.withAlpha(alpha); shape.kind = .numbered(p)
            case var .magnifier(p): p.swatch = p.swatch.withAlpha(alpha); shape.kind = .magnifier(p)
            case .redaction, .highlight, .image: break
            }
        }
    }

    func setStrokeWidth(_ width: CGFloat) {
        strokeWidth = width
        engine.currentStrokeWidth = Double(width)
        saveAnnotationPreset()

        let pageWidth = engine.pageStrokeWidth(Double(width))
        engine.applyStyleToSelection { shape in
            switch shape.kind {
            case var .geo(p): p.strokeWidth = pageWidth; shape.kind = .geo(p)
            case var .draw(p): p.strokeWidth = pageWidth; shape.kind = .draw(p)
            case var .arrow(p): p.strokeWidth = pageWidth; shape.kind = .arrow(p)
            case var .magnifier(p): p.strokeWidth = pageWidth; shape.kind = .magnifier(p)
            default: break
            }
        }
    }

    func setRedactionDensity(_ density: CGFloat) {
        redactionDensity = density
        engine.currentRedactionDensity = Double(density)
        saveAnnotationPreset()

        engine.applyStyleToSelection { shape in
            if case var .redaction(p) = shape.kind {
                p.density = Double(density)
                shape.kind = .redaction(p)
            }
        }
    }

    /// Pull the inspector's values from whatever is selected, so selecting a shape shows its style.
    private func syncStyleFromSelection(includingFill: Bool = true) {
        guard let shape = engine.selectedShapes.first else { return }
        if shape.tool.supportsHandDrawnStyle, let dash = shape.geoProps?.dash ?? shape.arrowProps?.dash {
            handDrawn = dash == .draw
            engine.currentDash = dash
        }
        if case let .magnifier(props) = shape.kind {
            magnifierZoom = CGFloat(props.zoom)
            engine.currentMagnifierZoom = props.zoom
            magnifierShape = props.shape ?? .roundedSquare
            engine.currentMagnifierShape = magnifierShape
        }
        // Not on a move or resize: a snapped outline would turn Fill from Solid to Outline.
        if includingFill, case let .geo(props) = shape.kind {
            geoFill = props.fill
            engine.currentGeoFill = props.fill
        }
        if let swatch = shape.swatch, shape.tool.supportsColorStyle {
            rememberDrawingStyle()
            isHighlighterStyle = shape.tool == .highlighter
            selectedSwatch = swatch
            engine.currentSwatch = swatch
        }
        if shape.tool.supportsStrokeStyle, shape.strokeWidth > 0 {
            strokeWidth = CGFloat(engine.sliderStrokeWidth(shape.strokeWidth))
            engine.currentStrokeWidth = Double(strokeWidth)
        }
        if let props = shape.redactionProps {
            redactionDensity = CGFloat(props.density)
            engine.currentRedactionDensity = props.density
        }
        if let props = shape.textProps {
            // New text starts in the style last given to a label, by picking it or by its
            // handles: the engine, which makes the next label, takes it as well as the inspector.
            // Two tuples: Swift compares tuples of up to six.
            func style() -> ((AnnoFontFamily, String?, CGFloat, Bool), (Bool, Bool, NSTextAlignment, TextBoxStyle)) {
                ((textFontFamily, textFontFace, textFontSize, textIsBold),
                 (textIsItalic, textIsUnderline, textAlignment, textBoxStyle))
            }
            let before = style()
            let haloBefore = textHalo
            textFontFamily = props.fontFamily
            textFontFace = props.fontFace
            textFontSize = CGFloat(props.fontSize)
            textIsBold = props.isBold
            textIsItalic = props.isItalic
            textIsUnderline = props.isUnderline
            textAlignment = props.align.nsTextAlignment
            textBoxStyle = props.boxStyle ?? .plain
            if !props.hasBox { textHalo = props.halo == true }
            engine.currentFontFamily = textFontFamily
            engine.currentFontFace = textFontFace
            engine.currentTextFontSize = props.fontSize
            engine.currentTextIsBold = textIsBold
            engine.currentTextIsItalic = textIsItalic
            engine.currentTextIsUnderline = textIsUnderline
            engine.currentTextAlign = props.align
            engine.currentTextBoxStyle = textBoxStyle
            engine.currentTextHalo = textHalo
            let after = style()
            if before.0 != after.0 || before.1 != after.1 || haloBefore != textHalo { saveAnnotationPreset() }
        }
        rememberDrawingStyle()
        syncArmedDrawingStyle()
    }

    // MARK: - Editing commands

    func deleteSelectedAnnotation() {
        engine.deleteSelected()
    }

    func selectAllAnnotations() {
        engine.selectAll()
    }

    func escapeSelectionOrDisarm() {
        engine.escapeSelectionOrDisarm()
        selectedTool = engine.tool
    }

    @ObservationIgnored private var nudgeRun: (revision: Int, at: Date)?

    /// The arrow keys with annotations selected: moves them by `dx`, `dy`
    /// image pixels. Nudges less than 0.8 s apart, held repeats included,
    /// are one undo step, unless anything else touched the history between
    /// them. Returns false with nothing selected, so the arrows measure.
    func nudgeSelection(dx: CGFloat, dy: CGFloat) -> Bool {
        guard !engine.selectedIds.isEmpty else { return false }
        let now = Date()
        let continuing = nudgeRun.map {
            $0.revision == engine.historyRevision && now.timeIntervalSince($0.at) < 0.8
        } ?? false
        engine.nudgeSelected(dx: Double(dx), dy: Double(dy), recordingUndo: !continuing)
        nudgeRun = (engine.historyRevision, now)
        return true
    }

    func commitTextEditing() {
        engine.stopEditingText()
    }

    func undo() {
        guard !isCropping else { return }
        let previousSnapshot = history.indices.contains(historyIndex) ? history[historyIndex] : nil
        let editingId = editingTextID
        let editingWasNew = editingId.map { id in
            previousSnapshot?.shapes.contains(where: { $0.id == id }) != true
        } ?? false
        commitTextEditing()
        inspectorEditingDepth = 0
        // Dismissing a brand-new empty text box IS the undo; don't also undo the previous edit.
        let discardedNewEmptyText = editingWasNew
            && editingId.map { engine.document.shape($0) == nil } == true
            && currentSnapshot() == previousSnapshot
        if discardedNewEmptyText {
            scheduleIdleSave()
            return
        }
        recordHistoryChange(force: true)
        guard historyIndex > 0 else { return }
        guard history[historyIndex - 1].baseImageURL == baseImageURL || preserveHistoryImage() else {
            errorMessage = "Unable to preserve the image for redo."
            return
        }
        historyIndex -= 1
        restore(history[historyIndex])
        scheduleIdleSave()
    }

    func redo() {
        guard !isCropping else { return }
        commitTextEditing()
        inspectorEditingDepth = 0
        recordHistoryChange(force: true)
        guard historyIndex + 1 < history.count else { return }
        guard history[historyIndex + 1].baseImageURL == baseImageURL || preserveHistoryImage() else {
            errorMessage = "Unable to preserve the image for undo."
            return
        }
        historyIndex += 1
        restore(history[historyIndex])
        scheduleIdleSave()
    }

    // MARK: - Smart redaction

    func smartRedact(using tool: AnnotationTool) {
        guard tool.isRedactionTool,
              !isSmartRedacting,
              let recognitionURL = baseImageURL ?? sourceURL else {
            return
        }

        let loadedSourceURL = sourceURL
        isSmartRedacting = true
        smartRedactionMessage = nil

        let generation = UUID()
        smartRedactionGeneration = generation
        smartRedactionTask = Task { @MainActor [weak self] in
            let regions = await SmartRedactionRecognizer.sensitiveRegions(at: recognitionURL)

            guard !Task.isCancelled, let self, self.smartRedactionGeneration == generation else { return }
            self.smartRedactionTask = nil
            self.isSmartRedacting = false
            guard self.sourceURL == loadedSourceURL,
                  self.baseImageURL == recognitionURL || self.sourceURL == recognitionURL else { return }

            self.applySmartRedactionRegions(regions, tool: tool)
        }
    }

    private func cancelSmartRedaction() {
        smartRedactionGeneration = UUID()
        smartRedactionTask?.cancel()
        smartRedactionTask = nil
        isSmartRedacting = false
    }

    private func applySmartRedactionRegions(_ regions: [SmartRedactionRegion], tool: AnnotationTool) {
        // Recognition reports normalized rects; page space is image pixels.
        let renderable = regions.compactMap { region -> AnnoShape? in
            let rect = CGRect(
                x: region.bounds.minX * imageSize.width,
                y: region.bounds.minY * imageSize.height,
                width: region.bounds.width * imageSize.width,
                height: region.bounds.height * imageSize.height
            )
            guard rect.width >= 2, rect.height >= 2 else { return nil }
            var props = RedactionProps()
            props.kind = tool == .blur ? .blur : .pixelate
            props.density = Double(redactionDensity)
            props.w = Double(rect.width)
            props.h = Double(rect.height)
            return AnnoShape(x: Double(rect.minX), y: Double(rect.minY), kind: .redaction(props))
        }

        guard !renderable.isEmpty else {
            smartRedactionMessage = "No sensitive text found."
            return
        }

        engine.markUndo()
        for shape in renderable { engine.document.add(shape) }
        engine.selectedIds = Set(renderable.map(\.id))
        selectedTool = tool
        engine.tool = tool
        engine.notifyChanged()
        smartRedactionMessage = "Added \(renderable.count) redaction\(renderable.count == 1 ? "" : "s")."
    }

    // MARK: - Bounds

    func annotationBounds(for imageFrame: CGRect, boundaryFrame: CGRect) -> CGRect {
        guard imageFrame.width > 0, imageFrame.height > 0 else {
            return CGRect(x: 0, y: 0, width: 1, height: 1)
        }
        return CGRect(
            x: (boundaryFrame.minX - imageFrame.minX) / imageFrame.width,
            y: (boundaryFrame.minY - imageFrame.minY) / imageFrame.height,
            width: boundaryFrame.width / imageFrame.width,
            height: boundaryFrame.height / imageFrame.height
        )
    }

    // MARK: - Presets

    private func applyAnnotationPreset() {
        let preset = AnnotationPresetStore.load()
        selectedTool = .select
        selectedSwatch = preset.swatch
        strokeWidth = CGFloat(preset.strokeWidth)
        penStyle = (selectedSwatch, strokeWidth)
        highlighterStyle = (preset.highlighterSwatch?.annotationSwatch ?? AnnotationStylePreset.defaultHighlighterSwatch,
                            CGFloat(preset.highlighterStrokeWidth ?? Double(AnnotationSizeStops.defaultHighlighterWidth)))
        isHighlighterStyle = false
        geoFill = preset.geoFill
        handDrawn = preset.handDrawn ?? false
        redactionDensity = CGFloat(preset.redactionDensity)
        textFontFamily = AnnoFontFamily(rawValue: preset.textFontName) ?? .pro
        textFontFace = preset.textFontFace
        // Clamped here too, so a preset saved out of range by an older build heals on open.
        textFontSize = AnnotationTextMetrics.clampedFontSize(CGFloat(preset.textFontSize))
        textIsBold = preset.textIsBold
        textIsItalic = preset.textIsItalic
        textIsUnderline = preset.textIsUnderline
        textAlignment = preset.textAlignment
        textBoxStyle = preset.textBoxStyle
        textHalo = preset.textHalo ?? true

        engine.tool = selectedTool
        engine.currentSwatch = selectedSwatch
        engine.currentStrokeWidth = Double(strokeWidth)
        engine.currentGeoFill = geoFill
        engine.currentDash = handDrawn ? .draw : .solid
        engine.currentRedactionDensity = Double(redactionDensity)
        engine.currentFontFamily = textFontFamily
        engine.currentFontFace = textFontFace
        engine.currentTextFontSize = Double(textFontSize)
        engine.currentTextIsBold = textIsBold
        engine.currentTextIsItalic = textIsItalic
        engine.currentTextIsUnderline = textIsUnderline
        engine.currentTextAlign = TextAlign(textAlignment)
        engine.currentTextBoxStyle = textBoxStyle
        engine.currentTextHalo = textHalo
    }

    private func rememberDrawingStyle() {
        if isHighlighterStyle {
            highlighterStyle = (selectedSwatch, strokeWidth)
        } else {
            penStyle = (selectedSwatch, strokeWidth)
        }
    }

    private func syncArmedDrawingStyle() {
        let style = selectedTool == .highlighter ? highlighterStyle : penStyle
        engine.currentSwatch = style.swatch
        engine.currentStrokeWidth = Double(style.width)
    }

    func saveAnnotationPreset() {
        rememberDrawingStyle()
        let customSwatch = AnnotationSwatch.allCases.contains(penStyle.swatch) ? nil : CodableSwatch(swatch: penStyle.swatch)
        let preset = AnnotationStylePreset(
            selectedToolRawValue: selectedTool.rawValue,
            swatchID: penStyle.swatch.id,
            customSwatch: customSwatch,
            strokeWidth: Double(penStyle.width),
            redactionDensity: Double(redactionDensity),
            textFontName: textFontFamily.rawValue,
            textFontFace: textFontFace,
            textFontSize: Double(textFontSize),
            textIsBold: textIsBold,
            textIsItalic: textIsItalic,
            textIsUnderline: textIsUnderline,
            textAlignmentRawValue: textAlignment.rawValue,
            textBoxStyleRawValue: textBoxStyle.rawValue,
            geoFillRawValue: geoFill.rawValue,
            handDrawn: handDrawn,
            highlighterSwatch: CodableSwatch(swatch: highlighterStyle.swatch),
            highlighterStrokeWidth: Double(highlighterStyle.width),
            textHalo: textHalo
        )
        AnnotationPresetStore.save(preset)
        syncArmedDrawingStyle()
    }

    /// Applies the complete reusable background recipe to this editor.
    func applyBackgroundPreset(_ preset: AnnotationBackgroundPreset) {
        backgroundSettings = preset.settings
        appliedBackgroundPresetID = preset.id
    }
}

// MARK: - Crop

extension AnnotationEditorModel {
    /// Whether the image has been cropped in this editing session (and can be undone).
    var isCropped: Bool { croppedInSession }

    /// Bake the crop into a new full-resolution base image, move the shapes with it, and exit crop
    /// mode. Page space is image pixels, so a crop is a translation plus a scale on every shape.
    func applyCrop() {
        guard isCropping else { return }

        let bounds = cropBounds
        let requested = cropPixelRect.standardized.intersection(bounds)
        // Leaving starts from what is on screen: the whole image, or after a
        // crop, the box it was cut from.
        let shownImageFrame = displayedImageFrame
        var revealFrom = shownImageFrame
        defer {
            isCropping = false
            cropDrag = nil
            // The fading box settles on the whole (new) image.
            cropPixelRect = cropBounds
            cropAspect = .freeform
            revealCanvasLeavingCrop(imageAt: revealFrom)
        }

        guard !requested.isNull, !requested.isEmpty, requested != bounds else { return }

        guard let baseURL = baseImageURL,
              let result = AnnotationImageCropper.crop(url: baseURL, pixelRect: requested) else {
            errorMessage = "Unable to crop the image."
            return
        }

        guard preserveHistoryImage() else {
            try? FileManager.default.removeItem(at: result.url)
            errorMessage = "Unable to preserve the image for crop undo."
            return
        }

        let usedCrop = result.normalizedRect
        let usedPixels = result.pixelRect
        let newImageSize = result.pixelSize

        let offsetX = Double(usedPixels.minX)
        let offsetY = Double(usedPixels.minY)
        let scaleX = usedPixels.width > 0 ? Double(newImageSize.width) / Double(usedPixels.width) : 1
        let scaleY = usedPixels.height > 0 ? Double(newImageSize.height) / Double(usedPixels.height) : 1
        let uniform = (scaleX + scaleY) / 2

        let moved = engine.shapes.map { shape -> AnnoShape in
            var shape = shape
            shape.x = (shape.x - offsetX) * scaleX
            shape.y = (shape.y - offsetY) * scaleY
            scaleShapeContents(&shape, sx: scaleX, sy: scaleY, uniform: uniform)
            return shape
        }

        // Annotations the crop leaves entirely outside the image go with the
        // part cut away; kept, they'd grow the canvas straight back out.
        // Undoing the crop brings them back.
        let cropped = AnnoDocument()
        cropped.restore(AnnoDocument.Snapshot(shapes: moved, bindings: engine.document.bindings))
        let image = Box(0, 0, Double(newImageSize.width), Double(newImageSize.height))
        cropped.delete(Set(moved.compactMap { shape in
            cropped.pageBounds(shape.id)?.collides(image) == false ? shape.id : nil
        }))

        croppedInSession = true
        baseImageURL = result.url
        ownedCropURLs.insert(result.url)
        showImage(decodeImage(at: result.url))
        imageSize = newImageSize
        engine.viewport = AnnoViewport(imageFrame: engine.viewport.imageFrame, imageSize: imageSize)
        engine.replaceDocument(shapes: cropped.shapes, bindings: cropped.bindings)

        recordHistoryChange()

        revealFrom = shownImageFrame.map { frame in
            CGRect(x: frame.minX + usedCrop.minX * frame.width,
                   y: frame.minY + usedCrop.minY * frame.height,
                   width: usedCrop.width * frame.width,
                   height: usedCrop.height * frame.height)
        }
        errorMessage = nil
    }

    /// Scale a shape's own dimensions, so a crop that changes the image's resolution keeps
    /// annotations the same size relative to the picture.
    private func scaleShapeContents(_ shape: inout AnnoShape, sx: Double, sy: Double, uniform: Double) {
        switch shape.kind {
        case var .geo(p):
            p.w *= sx; p.h *= sy
            p.strokeWidth *= uniform
            p.cornerRadius *= uniform
            shape.kind = .geo(p)
        case var .redaction(p):
            p.w *= sx; p.h *= sy
            shape.kind = .redaction(p)
        case var .highlight(p):
            p.w *= sx; p.h *= sy
            shape.kind = .highlight(p)
        case var .image(p):
            p.w *= sx; p.h *= sy
            shape.kind = .image(p)
        case var .numbered(p):
            p.diameter *= uniform
            shape.kind = .numbered(p)
        case var .magnifier(p):
            p.ring = Vec(p.ring.x * sx, p.ring.y * sy)
            p.loupe = Vec(p.loupe.x * sx, p.loupe.y * sy)
            p.ringSize *= uniform; p.loupeSize *= uniform; p.strokeWidth *= uniform
            shape.kind = .magnifier(p)
        case var .draw(p):
            p.points = p.points.map { Vec($0.x * sx, $0.y * sy, $0.z) }
            p.strokeWidth *= uniform
            shape.kind = .draw(p)
        case var .arrow(p):
            p.start = Vec(p.start.x * sx, p.start.y * sy)
            p.end = Vec(p.end.x * sx, p.end.y * sy)
            p.bend *= uniform
            p.strokeWidth *= uniform
            shape.kind = .arrow(p)
        case var .text(p):
            p.fontSize *= uniform
            p.w *= sx
            p.tail = p.tail.map { Vec($0.x * sx, $0.y * sy) }
            shape.kind = .text(p)
        }
    }

    private func sessionStore(for url: URL) -> CaptureSessionSnapshots {
        CaptureSessionSnapshots(directory: ScreenshotHistoryStore.sessionSnapshotsURL(for: url))
    }

    private func keepOpeningSession() throws {
        guard !keptOpeningSession, let sourceURL, let openedSnapshot,
              ScreenshotHistoryStore.shared.isHistoryURL(sourceURL),
              let base = openedSnapshot.baseImageURL, let document = openedSessionDocument else { return }
        sessionSnapshots = try sessionStore(for: sourceURL).keep(
            document: CaptureSessionSnapshots.encode(document), baseImage: base, openedAt: sessionOpenedAt
        )
        keptOpeningSession = true
        if errorMessage == sessionSnapshotFailureMessage { errorMessage = nil }
        sessionSnapshotFailureMessage = nil
    }

    func revertToSession(_ session: CaptureSessionSnapshot) {
        guard let sourceURL, !isCropping, !isBlockingCommit else { return }
        do {
            let stored = try sessionStore(for: sourceURL).read(session)
            let document = try CaptureSessionSnapshots.decode(AnnotationDocument.self, from: stored.document)
            guard let base = stored.baseImage, let size = ScreenshotImageLoader.imageSize(at: base) else {
                throw CocoaError(.fileReadCorruptFile)
            }
            let assets = document.images.compactMapValues(AnnoImageAsset.init(data:))
            guard assets.count == document.images.count else { throw CocoaError(.fileReadCorruptFile) }
            guard prepareRevert() else { return }
            // The first edit can prune this entry; Undo must own its image first.
            let original = ScreenshotHistoryStore.originalImageURL(for: sourceURL)
            let isOriginal = document.shapes.isEmpty && !document.background.settings.hasRenderableContent
                && FileManager.default.contentsEqual(atPath: base.path, andPath: original.path)
            guard let retainedBase = isOriginal ? original : stableCropSnapshotURL(for: base) else {
                throw CocoaError(.fileWriteUnknown)
            }
            engine.imageAssets.merge(assets) { _, restored in restored }
            revert(to: EditSnapshot(baseImageURL: retainedBase, imageSize: size, isCropped: false,
                                    shapes: document.shapes, bindings: document.bindings, background: document.background))
        } catch {
            errorMessage = "Unable to restore the session: \(error.localizedDescription)"
        }
    }

    // MARK: - Revert To

    /// Off while cropping or during an explicit save, and when the editor
    /// already shows the kept original with nothing on it.
    var canRevertToOriginal: Bool {
        _ = revision
        guard let sourceURL, !isCropping, !isBlockingCommit else { return false }
        return baseImageURL != ScreenshotHistoryStore.originalImageURL(for: sourceURL)
            || !shapes.isEmpty || backgroundSettings.hasRenderableContent
    }

    /// Off when nothing changed since the window opened.
    var canRevertToLastOpened: Bool {
        _ = revision
        guard let openedSnapshot, sourceURL != nil, !isCropping, !isBlockingCommit else { return false }
        return currentSnapshot() != openedSnapshot
    }

    /// File › Revert To › Original: the capture as captured, with no marks,
    /// background or crop. One step Undo takes back; the next save writes it.
    func revertToOriginal() {
        guard canRevertToOriginal, let sourceURL, prepareRevert() else { return }
        let original: URL
        do {
            original = try ScreenshotHistoryStore.shared.originalImage(for: sourceURL)
        } catch {
            errorMessage = "Unable to find the original image: \(error.localizedDescription)"
            return
        }
        guard let size = ScreenshotImageLoader.imageSize(at: original) else {
            errorMessage = "Unable to read the original image."
            return
        }
        revert(to: EditSnapshot(
            baseImageURL: original, imageSize: size, isCropped: false, shapes: [], bindings: [],
            background: StoredBackground(AnnotationBackgroundSettings())
        ))
    }

    /// File › Revert To › Last Opened: the state this window opened on.
    func revertToLastOpened() {
        guard canRevertToLastOpened, prepareRevert(), let openedSnapshot else { return }
        revert(to: openedSnapshot)
    }

    /// Ends text editing, and keeps the image being replaced for Undo, as a
    /// crop does.
    private func prepareRevert() -> Bool {
        commitTextEditing()
        guard preserveHistoryImage() else {
            errorMessage = "Unable to preserve the image for undo."
            return false
        }
        return true
    }

    private func revert(to snapshot: EditSnapshot) {
        guard snapshot != currentSnapshot() else { return }
        restore(snapshot)
        recordHistoryChange(force: true)
    }

    private func preserveHistoryImage() -> Bool {
        guard let baseImageURL else { return true }
        guard let stableURL = stableCropSnapshotURL(for: baseImageURL) else { return false }
        rebaseHistoryImage(from: baseImageURL, to: stableURL)
        self.baseImageURL = stableURL
        syncPreviewSurfaceRefillURL()
        return true
    }

    private func syncPreviewSurfaceRefillURL() {
        guard let previewSurface, let baseImageURL else { return }
        ScreenshotImageLoader.installEditorRefill(on: previewSurface, url: baseImageURL, downscaled: isPreviewDownscaled)
    }

    private func rebaseHistoryImage(from oldURL: URL?, to newURL: URL?) {
        for index in history.indices where history[index].baseImageURL == oldURL {
            history[index].baseImageURL = newURL
        }
        if savedSnapshot?.baseImageURL == oldURL { savedSnapshot?.baseImageURL = newURL }
        if openedSnapshot?.baseImageURL == oldURL { openedSnapshot?.baseImageURL = newURL }
    }

    /// History must never retain a mutable image URL, because annotation commits can
    /// replace that file while this editor stays open.
    private func stableCropSnapshotURL(for url: URL) -> URL? {
        if ownedCropURLs.contains(url) { return url }
        // The kept original is never replaced, and a revert is found by its URL.
        if let sourceURL, url == ScreenshotHistoryStore.originalImageURL(for: sourceURL) { return url }

        let fileExtension = url.pathExtension.isEmpty ? "png" : url.pathExtension
        let destinationURL = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("\(SukushoFileNames.prefix)_CropSnapshot_\(UUID().uuidString.prefix(8))")
            .appendingPathExtension(fileExtension)

        do {
            try FileManager.default.copyItem(at: url, to: destinationURL)
            ownedCropURLs.insert(destinationURL)
            return destinationURL
        } catch {
            try? FileManager.default.removeItem(at: destinationURL)
            return nil
        }
    }

    private func restore(_ snapshot: EditSnapshot) {
        isRestoringHistory = true
        defer { isRestoringHistory = false }
        let imageChanged = baseImageURL != snapshot.baseImageURL || imageSize != snapshot.imageSize
        if imageChanged {
            baseImageURL = snapshot.baseImageURL
            showImage(snapshot.baseImageURL.flatMap(decodeImage(at:)))
            imageSize = snapshot.imageSize
            engine.viewport = AnnoViewport(imageFrame: engine.viewport.imageFrame, imageSize: imageSize)
            cropPixelRect = cropBounds
            resetZoom()
        }
        croppedInSession = snapshot.isCropped
        backgroundSettings = snapshot.background.settings
        let selection = engine.selectedIds
        engine.replaceDocument(shapes: snapshot.shapes, bindings: snapshot.bindings)
        engine.selectedIds = selection.filter { engine.document.shape($0) != nil }
        syncStyleFromSelection()
    }

    private func removeOwnedCropFiles(keepingHistory: Bool = false) {
        var retainedURLs = Set(pendingSaveBaseURL.map { [$0] } ?? [])
        if keepingHistory {
            retainedURLs.formUnion(history.compactMap(\.baseImageURL))
            if let baseImageURL { retainedURLs.insert(baseImageURL) }
            if let savedURL = savedSnapshot?.baseImageURL { retainedURLs.insert(savedURL) }
            if let openedURL = openedSnapshot?.baseImageURL { retainedURLs.insert(openedURL) }
        }
        for url in ownedCropURLs.subtracting(retainedURLs) {
            do {
                try FileManager.default.removeItem(at: url)
                ownedCropURLs.remove(url)
            } catch {
                // Keep failed deletions owned so close can retry.
            }
        }
    }
}

// MARK: - Background preview

extension AnnotationEditorModel {
    /// Shows or clears a hovered fill. Leaving one fill can arrive after
    /// entering the next, so only the fill being left is cleared.
    var isCameraOn: Bool { AnnotationCameraSwitch.isOn(backgroundSettings.camera) }

    func setCameraOn(_ isOn: Bool) {
        var camera = backgroundSettings.camera
        cameraSwitch.turn(isOn, camera: &camera)
        backgroundSettings.camera = camera
    }

    func previewBackground(_ background: AnnotationBackgroundStyle, isHovering: Bool) {
        if isHovering {
            previewBackground = background
        } else if previewBackground == background {
            previewBackground = nil
        }
    }

    /// The fill the canvas draws. A preview only swaps one fill for another:
    /// adding or removing the background would resize the canvas under the
    /// pointer, so those wait for the click.
    var displayedBackgroundStyle: AnnotationBackgroundStyle {
        guard let previewBackground, previewBackground != .none,
              backgroundSettings.style != .none
        else { return backgroundSettings.style }
        return previewBackground
    }
}

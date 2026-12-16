//
//  AnnotationCanvas.swift
//  Screendrop
//

import AppKit
import QuartzCore
import SwiftUI

private enum AnnotationCanvasCursor: Equatable {
    case arrow
    case placement
    case openHand
    case closedHand
    case crosshair
    case resize(CropHandle)

    var nsCursor: NSCursor {
        switch self {
        case .arrow:
            .arrow
        case .placement:
            .annotationPlus
        case .openHand:
            .openHand
        case .closedHand:
            .closedHand
        case .crosshair:
            .crosshair
        case .resize(let handle):
            .frameResize(position: handle.frameResizePosition, directions: .all)
        }
    }
}

extension CropHandle {
    var frameResizePosition: NSCursor.FrameResizePosition {
        switch self {
        case .topLeft: .topLeft
        case .top: .top
        case .topRight: .topRight
        case .left: .left
        case .right: .right
        case .bottomLeft: .bottomLeft
        case .bottom: .bottom
        case .bottomRight: .bottomRight
        }
    }
}

struct AnnotationCanvas: View {
    @Bindable var model: AnnotationEditorModel
    let image: NSImage
    let onEditorInteraction: () -> Void

    @Environment(\.displayScale) private var displayScale
    @Environment(PixelProbe.self) private var probe: PixelProbe?
    @State private var hasActiveInteraction = false
    /// The active drag began in crop mode, so it ends there too.
    @State private var isCropGesture = false
    /// A click that picked a colour, cropped or landed while measuring, kept
    /// from the drawing tools until the mouse comes up.
    @State private var swallowsPress = false
    @State private var hoveredLocation: CGPoint?
    @State private var currentCursor: AnnotationCanvasCursor = .arrow
    @State private var progressivelyBlurredImage: NSImage?
    @State private var progressivelyBlurredSourceID: ObjectIdentifier?
    @State private var settledScene: AnnotationSceneSettleResult?

    var body: some View {
        GeometryReader { proxy in
            let backgroundLayout = AnnotationBackgroundLayout.make(
                contentSize: model.canvasContentSize,
                settings: model.backgroundSettings
            )
            let viewport = configuredViewport(in: proxy.size)
            let canvasFrame = viewport.frame
            let displayLayout = backgroundLayout.scaled(to: canvasFrame)
            // The layout's content is the grown canvas; the screenshot sits inside it.
            let imageFrame = model.canvasExpansion.imageFrame(in: displayLayout.imageFrame, imageSize: model.imageSize)
            let boundaryFrame = model.backgroundSettings.usesCanvasLayout ? displayLayout.canvasFrame : displayLayout.imageFrame
            let allowedBounds = model.annotationBounds(for: imageFrame, boundaryFrame: boundaryFrame)
            let screenshotGeometry = AnnotationScreenshotFrameGeometry(
                imageRect: displayLayout.imageFrame,
                cardRect: displayLayout.cardFrame,
                settings: model.backgroundSettings
            )
            let clipCorners = swiftUICornerRadii(screenshotGeometry.imageCornerRadii)
            let effectiveCamera = model.isCropping || model.editingTextID != nil
                ? AnnotationCameraSettings()
                : model.backgroundSettings.camera
            // Pivots on the grown canvas, as the export's camera does, not the screenshot inside it.
            let projection = AnnotationCameraGeometry.projection(
                sourceRect: CGRect(origin: .zero, size: proxy.size),
                imageRect: displayLayout.imageFrame,
                canvasSize: displayLayout.canvasFrame.size,
                settings: effectiveCamera
            )
            let previewPixelWidth = previewContentPixelWidth(
                imageFrame: imageFrame,
                canvasFrame: displayLayout.canvasFrame,
                viewportSize: proxy.size,
                projection: projection
            )
            let blurPreviewKey = AnnotationProgressiveBlurPreviewKey(
                image: image,
                settings: model.backgroundSettings.progressiveBlur,
                contentPixelWidth: previewPixelWidth
            )
            let usesSceneBlur = model.backgroundSettings.progressiveBlur.isActive
                && model.backgroundSettings.progressiveBlur.edgeMode == .bleed
                && !model.isCropping
                && model.editingTextID == nil
            let displayedImage = model.backgroundSettings.progressiveBlur.isActive
                && model.backgroundSettings.progressiveBlur.edgeMode == .clipped
                && !model.isCropping
                && progressivelyBlurredSourceID == ObjectIdentifier(image)
                ? progressivelyBlurredImage ?? image
                : image
            let sceneSettleKey = AnnotationSceneSettleKey(
                sourceID: ObjectIdentifier(image),
                shapes: model.shapes,
                bindings: model.bindings,
                settings: model.backgroundSettings,
                expansion: model.canvasExpansion,
                contentPixelWidth: previewPixelWidth,
                isEligible: usesSceneBlur
                    && !hasActiveInteraction
                    && !model.isTransformingExistingAnnotation
                    && model.selectionCount == 0
                    // The settled frame is the saved fill; a hovered one
                    // shows through the live approximation instead.
                    && model.previewBackground == nil
            )

            ZStack(alignment: .topLeading) {
                sceneStage(
                    viewportSize: proxy.size,
                    canvasFrame: displayLayout.canvasFrame,
                    backgroundStyle: model.displayedBackgroundStyle,
                    showsBackground: model.backgroundSettings.isEnabled,
                    screenshotGeometry: screenshotGeometry,
                    allowedBounds: allowedBounds,
                    clipCorners: clipCorners,
                    displayedImage: displayedImage,
                    projection: projection,
                    clipsForegroundToCanvas: effectiveCamera.hasEffect || usesSceneBlur,
                    sceneBlurSettings: usesSceneBlur
                        ? model.backgroundSettings.progressiveBlur
                        : nil,
                    settledSceneImage: settledScene.flatMap {
                        $0.key == sceneSettleKey ? $0.image : nil
                    }
                )

                if model.backgroundSettings.watermark.isVisible {
                    AnnotationWatermarkOverlay(
                        settings: model.backgroundSettings.watermark,
                        fontScale: displayLayout.scale
                    )
                    .frame(width: boundaryFrame.width, height: boundaryFrame.height)
                    .position(x: boundaryFrame.midX, y: boundaryFrame.midY)
                    .allowsHitTesting(false)
                }

                // The ruler: the dock's crosshair, which also measures between two
                // clicked points with a loupe (sd-855v), or one way while 1, 2 or an
                // arrow is held. Over the scene, not inside it: the camera's clip and
                // Bleed's blur and settled frame hid its labels and loupe (Sol's
                // review). Its lines still tilt and clip with the image.
                if !model.isCropping, let probe, probe.isMeasuringTool || probe.measuring != nil {
                    PixelMeasureOverlay(
                        probe: probe, axis: probe.measuring ?? .horizontal, imageFrame: imageFrame,
                        pointer: hoveredLocation, projection: projection,
                        clip: effectiveCamera.hasEffect || usesSceneBlur ? displayLayout.canvasFrame : nil,
                        crossAxis: probe.isMeasuringTool && probe.measuring == nil ? .vertical : nil,
                        placesPoints: probe.isMeasuringTool
                    )
                }
            }
            .frame(width: proxy.size.width, height: proxy.size.height, alignment: .topLeading)
            // Image, background, AppKit annotations, crop and watermark share
            // this viewport. Fit padding belongs to the camera, not the view.
            .clipped()
            .coordinateSpace(.named(AnnotationCanvasCoordinateSpace.name))
            .contentShape(Rectangle())
            .background(
                AnnotationCanvasInputHandler(
                    onPan: { dx, dy in model.panBy(dx: dx, dy: dy) },
                    onZoom: { factor, anchor in model.zoomBy(factor, anchor: anchor) },
                    onBeginPinch: { anchor in
                        model.beginCanvasPinch(at: anchor, visibleViewport: viewport)
                    },
                    onPinch: model.updateCanvasPinch,
                    onEndPinch: model.endCanvasPinch
                )
            )
            .gesture(interactionGesture(
                imageFrame: imageFrame,
                boundaryFrame: boundaryFrame,
                projection: projection,
                visibleCanvasFrame: effectiveCamera.hasEffect ? displayLayout.canvasFrame : nil
            ))
            .onChange(of: viewport.layout, initial: true) { _, layout in
                if let layout { model.canvasViewport.configure(layout) }
            }
            // The model has placed the image where it already shows; this
            // update rendered that, so the fit animates from it.
            .onChange(of: model.canvasRevealID) { _, _ in
                withAnimation(.canvasMoveIfAllowed) { model.fitCanvas() }
            }
            // Auto-scroll for a crop drag held near the viewport's edge.
            .task(id: model.isCropDragging) {
                guard model.isCropDragging else { return }
                let clock = ContinuousClock()
                var last = clock.now
                while !Task.isCancelled, model.isCropDragging {
                    try? await Task.sleep(for: .milliseconds(16))
                    let now = clock.now
                    let elapsed = (now - last) / .seconds(1)
                    last = now
                    model.autoscrollCropDrag(elapsed: min(elapsed, 0.05))
                }
            }
            .onContinuousHover { phase in
                switch phase {
                case .active(let location):
                    if effectiveCamera.hasEffect && !displayLayout.canvasFrame.contains(location) {
                        hoveredLocation = nil
                        probe?.hover(nil, imageFrame: imageFrame)
                        model.updateHoveredAnnotation(at: nil, imageFrame: imageFrame, boundaryFrame: boundaryFrame)
                        setCursor(.arrow)
                        return
                    }
                    let mappedLocation = projection.unproject(location)
                    hoveredLocation = mappedLocation
                    probe?.hover(mappedLocation, imageFrame: imageFrame)
                    model.updateHoveredAnnotation(at: mappedLocation, imageFrame: imageFrame, boundaryFrame: boundaryFrame)
                    updateCursor(at: mappedLocation, imageFrame: imageFrame, boundaryFrame: boundaryFrame)
                case .ended:
                    hoveredLocation = nil
                    probe?.hover(nil, imageFrame: imageFrame)
                    model.updateHoveredAnnotation(at: nil, imageFrame: imageFrame, boundaryFrame: boundaryFrame)
                    setCursor(.arrow)
                }
            }
            .onChange(of: model.selectedTool) { _, _ in
                refreshCursor(imageFrame: imageFrame, boundaryFrame: boundaryFrame)
            }
            // Zooming and scrolling move the image under a still pointer.
            .onChange(of: imageFrame) { _, frame in
                probe?.hover(hoveredLocation, imageFrame: frame)
                model.updateHoveredAnnotation(at: hoveredLocation, imageFrame: frame, boundaryFrame: boundaryFrame)
            }
            .onChange(of: model.revision) { _, _ in
                refreshCursor(imageFrame: imageFrame, boundaryFrame: boundaryFrame)
            }
            .onChange(of: model.selectionCount) { _, _ in
                refreshCursor(imageFrame: imageFrame, boundaryFrame: boundaryFrame)
            }
            .onChange(of: model.isCropping) { _, _ in
                refreshCursor(imageFrame: imageFrame, boundaryFrame: boundaryFrame)
            }
            .onDisappear {
                model.endCropDrag()
                isCropGesture = false
                model.endCanvasPinch()
                setCursor(.arrow)
                progressivelyBlurredImage = nil
                progressivelyBlurredSourceID = nil
                settledScene = nil
            }
            .task(id: blurPreviewKey) {
                await updateProgressiveBlurPreview(
                    for: image,
                    settings: model.backgroundSettings.progressiveBlur,
                    contentPixelWidth: blurPreviewKey.contentPixelWidth
                )
            }
            .task(id: sceneSettleKey) {
                await updateSceneSettlePreview(for: image, key: sceneSettleKey)
            }
        }
    }

    private func configuredViewport(in size: CGSize) -> AnnotationCanvasViewport {
        var viewport = model.canvasViewport
        let cropMargin = model.isCropping ? AnnotationEditorModel.cropHandleMargin : 0
        viewport.configure(.init(
            canvasSize: model.canvasPixelSize,
            viewportSize: size,
            displayScale: displayScale,
            fitInsets: CGSize(width: 34 + cropMargin, height: 28 + cropMargin),
            topReserve: AnnotationToolDock.canvasReserve,
            overscroll: cropMargin
        ))
        return viewport
    }

    @ViewBuilder
    private func sceneStage(
        viewportSize: CGSize,
        canvasFrame: CGRect,
        backgroundStyle: AnnotationBackgroundStyle,
        showsBackground: Bool,
        screenshotGeometry: AnnotationScreenshotFrameGeometry,
        allowedBounds: CGRect,
        clipCorners: RectangleCornerRadii,
        displayedImage: NSImage,
        projection: AnnotationCameraProjection,
        clipsForegroundToCanvas: Bool,
        sceneBlurSettings: AnnotationProgressiveBlurSettings?,
        settledSceneImage: NSImage? = nil
    ) -> some View {
        if let sceneBlurSettings {
            let blurRadius = max(
                0.5,
                sceneBlurSettings.strength * min(canvasFrame.width, canvasFrame.height) / 1000
            )

            ZStack(alignment: .topLeading) {
                sceneContent(
                    viewportSize: viewportSize,
                    canvasFrame: canvasFrame,
                    backgroundStyle: backgroundStyle,
                    showsBackground: showsBackground,
                    screenshotGeometry: screenshotGeometry,
                    allowedBounds: allowedBounds,
                    clipCorners: clipCorners,
                    displayedImage: displayedImage,
                    projection: projection,
                    clipsForegroundToCanvas: true
                )

                ForEach(0..<3, id: \.self) { level in
                    sceneContent(
                        viewportSize: viewportSize,
                        canvasFrame: canvasFrame,
                        backgroundStyle: backgroundStyle,
                        showsBackground: showsBackground,
                        screenshotGeometry: screenshotGeometry,
                        allowedBounds: allowedBounds,
                        clipCorners: clipCorners,
                        displayedImage: displayedImage,
                        projection: projection,
                        clipsForegroundToCanvas: true
                    )
                    .compositingGroup()
                    .blur(radius: blurRadius * CGFloat(level + 1) / 3)
                    .mask {
                        progressiveBlurBlendMask(
                            settings: sceneBlurSettings,
                            canvasFrame: canvasFrame,
                            level: level,
                            levelCount: 3
                        )
                    }
                    .allowsHitTesting(false)
                }

                // Export-exact frame rendered off-main once editing settles.
                // The gradient-band approximation above stays live underneath
                // so interaction never waits on a Core Image render.
                if let settledSceneImage {
                    Image(nsImage: settledSceneImage)
                        .resizable()
                        .interpolation(.high)
                        .frame(width: canvasFrame.width, height: canvasFrame.height)
                        .position(x: canvasFrame.midX, y: canvasFrame.midY)
                        .allowsHitTesting(false)
                        .transition(.opacity)
                }
            }
            .mask {
                Rectangle()
                    .frame(width: canvasFrame.width, height: canvasFrame.height)
                    .position(x: canvasFrame.midX, y: canvasFrame.midY)
            }
        } else {
            sceneContent(
                viewportSize: viewportSize,
                canvasFrame: canvasFrame,
                backgroundStyle: backgroundStyle,
                showsBackground: showsBackground,
                screenshotGeometry: screenshotGeometry,
                allowedBounds: allowedBounds,
                clipCorners: clipCorners,
                displayedImage: displayedImage,
                projection: projection,
                clipsForegroundToCanvas: clipsForegroundToCanvas
            )
        }
    }

    private func sceneContent(
        viewportSize: CGSize,
        canvasFrame: CGRect,
        backgroundStyle: AnnotationBackgroundStyle,
        showsBackground: Bool,
        screenshotGeometry: AnnotationScreenshotFrameGeometry,
        allowedBounds: CGRect,
        clipCorners: RectangleCornerRadii,
        displayedImage: NSImage,
        projection: AnnotationCameraProjection,
        clipsForegroundToCanvas: Bool
    ) -> some View {
        ZStack(alignment: .topLeading) {
            if showsBackground {
                AnnotationBackgroundStageFill(style: backgroundStyle)
                    .frame(width: canvasFrame.width, height: canvasFrame.height)
                    .position(x: canvasFrame.midX, y: canvasFrame.midY)
            }

            transformedCameraForeground(
                viewportSize: viewportSize,
                screenshotGeometry: screenshotGeometry,
                allowedBounds: allowedBounds,
                clipCorners: clipCorners,
                displayedImage: displayedImage,
                projection: projection,
                canvasFrame: canvasFrame,
                clipsToCanvas: clipsForegroundToCanvas
            )
        }
        .frame(width: viewportSize.width, height: viewportSize.height, alignment: .topLeading)
    }

    private func transformedCameraForeground(
        viewportSize: CGSize,
        screenshotGeometry: AnnotationScreenshotFrameGeometry,
        allowedBounds: CGRect,
        clipCorners: RectangleCornerRadii,
        displayedImage: NSImage,
        projection: AnnotationCameraProjection,
        canvasFrame: CGRect,
        clipsToCanvas: Bool
    ) -> some View {
        cameraForeground(
            viewportSize: viewportSize,
            screenshotGeometry: screenshotGeometry,
            allowedBounds: allowedBounds,
            clipCorners: clipCorners,
            displayedImage: displayedImage
        )
        .projectionEffect(projection.swiftUITransform)
        .mask {
            if clipsToCanvas {
                Rectangle()
                    .frame(width: canvasFrame.width, height: canvasFrame.height)
                    .position(x: canvasFrame.midX, y: canvasFrame.midY)
            } else {
                Rectangle()
            }
        }
    }

    private func progressiveBlurBlendMask(
        settings: AnnotationProgressiveBlurSettings,
        canvasFrame: CGRect,
        level: Int,
        levelCount: Int
    ) -> some View {
        AnnotationProgressiveBlurBlendMask(
            settings: settings,
            level: level,
            levelCount: levelCount
        )
        .frame(width: canvasFrame.width, height: canvasFrame.height)
        .position(x: canvasFrame.midX, y: canvasFrame.midY)
    }

    private func cameraForeground(
        viewportSize: CGSize,
        screenshotGeometry: AnnotationScreenshotFrameGeometry,
        allowedBounds: CGRect,
        clipCorners: RectangleCornerRadii,
        displayedImage: NSImage
    ) -> some View {
        let expansion = model.canvasExpansion
        let canvasRect = screenshotGeometry.imageRect
        let imageFrame = expansion.imageFrame(in: canvasRect, imageSize: model.imageSize)

        return ZStack(alignment: .topLeading) {
            // The export flattens a grown canvas onto its edge color, rounded
            // corners included, so they show that color here too. Not over a
            // background, which shows at the corners instead.
            if !expansion.isEmpty, !model.backgroundSettings.usesCanvasLayout {
                Rectangle()
                    .fill(Color(cgColor: model.canvasGrowthFill))
                    .frame(width: screenshotGeometry.cardRect.width, height: screenshotGeometry.cardRect.height)
                    .position(x: screenshotGeometry.cardRect.midX, y: screenshotGeometry.cardRect.midY)
            }

            screenshotFrameBacking(
                geometry: screenshotGeometry,
                imageCornerRadii: clipCorners
            )

            if expansion.isEmpty {
                screenshot(
                    displayedImage,
                    imageFrame: imageFrame,
                    clipCorners: clipCorners
                )
            } else {
                // The grown canvas takes the rounded corners, as one image
                // with the screenshot inside it, the way the export clips it.
                ZStack(alignment: .topLeading) {
                    Color(cgColor: model.canvasGrowthFill)
                    screenshotPixels(displayedImage)
                        .frame(width: imageFrame.width, height: imageFrame.height)
                        .offset(x: imageFrame.minX - canvasRect.minX, y: imageFrame.minY - canvasRect.minY)
                }
                .frame(width: canvasRect.width, height: canvasRect.height)
                .clipShape(UnevenRoundedRectangle(cornerRadii: clipCorners, style: .continuous))
                .position(x: canvasRect.midX, y: canvasRect.midY)
            }

            // One engine-drawn layer for every annotation: redactions under the spotlight,
            // then the spotlight, then the vector shapes and the selection chrome. Replaces the
            // per-item SwiftUI views, which each owned their own geometry and could not agree
            // with the exporter.
            AnimatedAnnoCanvasLayer(
                editor: model.engine,
                sourceImage: model.previewCGImage,
                fullResolutionSource: probe?.image(for: model.previewCGImage),
                imageFrame: imageFrame,
                imageSize: model.imageSize,
                revision: model.revision
            )
            // Hit testing is declined everywhere except the text caret, so the drag gesture that
            // drives the engine still receives everything else.
            .frame(width: viewportSize.width, height: viewportSize.height)

            // Always mounted, so the box rides the image's move into and out
            // of crop mode instead of appearing at its destination.
            AnnotationCropOverlay(
                model: model,
                imageFrame: imageFrame,
                visibleRect: CGRect(
                    x: 0,
                    y: AnnotationToolDock.canvasReserve,
                    width: viewportSize.width,
                    height: max(0, viewportSize.height - AnnotationToolDock.canvasReserve)
                )
            )
            .animation(.canvasMoveIfAllowed) { $0.opacity(model.isCropping ? 1 : 0) }

            // The ruler is drawn over the whole scene, in the body.
            if !model.isCropping, let probe, probe.measuring == nil, !probe.isMeasuringTool,
               probe.isPicking || probe.copiedHex != nil,
               let color = probe.hovered, let pointer = hoveredLocation {
                PixelColorBadge(color: color, copied: probe.copiedHex != nil)
                    .fixedSize()
                    .position(x: pointer.x + 64, y: pointer.y - 22)
            }
        }
        .frame(width: viewportSize.width, height: viewportSize.height, alignment: .topLeading)
    }

    private func screenshot(
        _ displayedImage: NSImage,
        imageFrame: CGRect,
        clipCorners: RectangleCornerRadii
    ) -> some View {
        screenshotPixels(displayedImage)
            .frame(width: imageFrame.width, height: imageFrame.height)
            .clipShape(UnevenRoundedRectangle(cornerRadii: clipCorners, style: .continuous))
            .position(x: imageFrame.midX, y: imageFrame.midY)
    }

    /// The base image straight from its IOSurface, so Core Animation keeps no copy of it; a derived
    /// image (the progressive blur's) or one too large for a layer goes through SwiftUI as before.
    @ViewBuilder
    private func screenshotPixels(_ displayedImage: NSImage) -> some View {
        if displayedImage === image, let surface = model.previewSurface, surface.isDisplayable {
            IOSurfaceLayerView(surface: surface)
        } else {
            Image(nsImage: displayedImage)
                .resizable()
                .background {
                    // Keep `model.previewSurface` counted as visible while Clipped Progressive Blur
                    // renders a derived image, so CPU readers (blur worker, redactions, PixelProbe)
                    // don't see the live surface go volatile on screen.
                    if let surface = model.previewSurface {
                        IOSurfaceLayerView(surface: surface, drawsContents: false)
                    }
                }
        }
    }

    @MainActor
    private func updateProgressiveBlurPreview(
        for sourceImage: NSImage,
        settings: AnnotationProgressiveBlurSettings,
        contentPixelWidth: CGFloat
    ) async {
        guard settings.isActive, settings.edgeMode == .clipped else {
            progressivelyBlurredImage = nil
            progressivelyBlurredSourceID = nil
            return
        }

        // Coalesce high-frequency focus-pad and slider updates before entering
        // the serialized Core Image worker.
        do {
            try await Task.sleep(for: .milliseconds(12))
        } catch {
            return
        }
        guard !Task.isCancelled,
              let source = sourceImage.cgImage(
                forProposedRect: nil,
                context: nil,
                hints: nil
              ) else {
            return
        }

        let colorSpace = source.colorSpace ?? CGColorSpaceCreateDeviceRGB()
        guard let output = await AnnotationProgressiveBlurPreviewWorker.shared.render(
            source: source,
            settings: settings,
            contentPixelWidth: contentPixelWidth,
            colorSpace: colorSpace
        ) else {
            if !Task.isCancelled {
                progressivelyBlurredImage = nil
                progressivelyBlurredSourceID = nil
            }
            return
        }
        guard !Task.isCancelled else {
            return
        }

        progressivelyBlurredImage = NSImage(cgImage: output, size: sourceImage.size)
        progressivelyBlurredSourceID = ObjectIdentifier(sourceImage)
    }

    /// Pixel width for preview renders (settled scene and clipped blur):
    /// exactly the pixels the image occupies on screen, including any
    /// enlargement from the camera projection, so rendered previews are
    /// indistinguishable from the live view. A generous budget only guards
    /// pathological canvas sizes; renders are debounced, never per frame.
    private func previewContentPixelWidth(
        imageFrame: CGRect,
        canvasFrame: CGRect,
        viewportSize: CGSize,
        projection: AnnotationCameraProjection
    ) -> CGFloat {
        // The projection maps the viewport rect onto a quad; the ratio of the
        // quad's edges to the viewport approximates how much the camera
        // magnifies the content on screen.
        let quad = projection.quad
        let topWidth = hypot(
            quad.topRight.x - quad.topLeft.x,
            quad.topRight.y - quad.topLeft.y
        )
        let bottomWidth = hypot(
            quad.bottomRight.x - quad.bottomLeft.x,
            quad.bottomRight.y - quad.bottomLeft.y
        )
        let leftHeight = hypot(
            quad.bottomLeft.x - quad.topLeft.x,
            quad.bottomLeft.y - quad.topLeft.y
        )
        let rightHeight = hypot(
            quad.bottomRight.x - quad.topRight.x,
            quad.bottomRight.y - quad.topRight.y
        )
        let magnification = min(3, max(
            1,
            max(topWidth, bottomWidth) / max(viewportSize.width, 1),
            max(leftHeight, rightHeight) / max(viewportSize.height, 1)
        ))

        let renderScale = displayScale * magnification
        let canvasPixelArea = canvasFrame.width * canvasFrame.height * renderScale * renderScale
        let budget: CGFloat = 12_000_000
        let budgetScale = min(1, (budget / max(canvasPixelArea, 1)).squareRoot())
        return max(1, (imageFrame.width * renderScale * budgetScale).rounded())
    }

    @MainActor
    private func updateSceneSettlePreview(
        for sourceImage: NSImage,
        key: AnnotationSceneSettleKey
    ) async {
        guard key.isEligible else {
            settledScene = nil
            return
        }

        // Let slider and focus-pad streams go quiet before paying for an
        // export-exact render; every keystroke restarts this task.
        do {
            try await Task.sleep(for: .milliseconds(200))
        } catch {
            return
        }
        guard !Task.isCancelled,
              let source = sourceImage.cgImage(
                forProposedRect: nil,
                context: nil,
                hints: nil
              ) else {
            return
        }

        let colorSpace = source.colorSpace ?? CGColorSpaceCreateDeviceRGB()
        guard let output = await AnnotationProgressiveBlurPreviewWorker.shared.renderScene(
            source: source,
            shapes: key.shapes,
            bindings: key.bindings,
            images: model.engine.images,
            settings: key.settings,
            expansion: key.expansion,
            contentPixelWidth: key.contentPixelWidth,
            colorSpace: colorSpace
        ), !Task.isCancelled else {
            return
        }

        withAnimation(.fade) {
            settledScene = AnnotationSceneSettleResult(
                key: key,
                image: NSImage(
                    cgImage: output,
                    size: NSSize(
                        width: CGFloat(output.width) / displayScale,
                        height: CGFloat(output.height) / displayScale
                    )
                )
            )
        }
    }

    @ViewBuilder
    private func screenshotFrameBacking(
        geometry: AnnotationScreenshotFrameGeometry,
        imageCornerRadii: RectangleCornerRadii
    ) -> some View {
        let settings = model.backgroundSettings
        let castsShadow = settings.castsCanvasShadow

        if settings.border.isVisible, geometry.borderWidth > 0 {
            let cardCornerRadii = swiftUICornerRadii(geometry.cardCornerRadii)
            ZStack {
                AnnotationCardShadowBackdrop(
                    cornerRadii: cardCornerRadii,
                    size: geometry.cardRect.size,
                    strength: castsShadow ? settings.shadow : 0,
                    style: settings.shadowStyle
                )
                UnevenRoundedRectangle(cornerRadii: cardCornerRadii, style: .continuous)
                    .fill(settings.border.color.color.opacity(min(max(settings.border.opacity, 0), 1)))
            }
            .frame(width: geometry.cardRect.width, height: geometry.cardRect.height)
            .position(x: geometry.cardRect.midX, y: geometry.cardRect.midY)
        } else if castsShadow {
            AnnotationCardShadowBackdrop(
                cornerRadii: imageCornerRadii,
                size: geometry.imageRect.size,
                strength: settings.shadow,
                style: settings.shadowStyle
            )
            .position(x: geometry.imageRect.midX, y: geometry.imageRect.midY)
        }
    }

    private func swiftUICornerRadii(_ radii: PerCornerRadii) -> RectangleCornerRadii {
        RectangleCornerRadii(
            topLeading: radii.topLeft,
            bottomLeading: radii.bottomLeft,
            bottomTrailing: radii.bottomRight,
            topTrailing: radii.topRight
        )
    }

    private func interactionGesture(
        imageFrame: CGRect,
        boundaryFrame: CGRect,
        projection: AnnotationCameraProjection,
        visibleCanvasFrame: CGRect?
    ) -> some Gesture {
        DragGesture(minimumDistance: 0, coordinateSpace: .local)
            .onChanged { value in
                // Crop mode has no camera effect, so viewport points are used as is.
                if isCropGesture || (!hasActiveInteraction && !swallowsPress && model.isCropping) {
                    if !hasActiveInteraction {
                        hasActiveInteraction = true
                        isCropGesture = true
                        onEditorInteraction()
                        takeKeyboardFocusFromInspector()
                        model.beginCropDrag(at: value.startLocation)
                    }
                    model.updateCropDrag(to: value.location)
                    updateCursor(at: value.location, imageFrame: imageFrame, boundaryFrame: boundaryFrame)
                    return
                }
                guard hasActiveInteraction || visibleCanvasFrame?.contains(value.startLocation) != false else {
                    return
                }
                guard !swallowsPress else { return }
                let startLocation = projection.unproject(value.startLocation)
                let location = projection.unproject(value.location)
                if !hasActiveInteraction, pickColor()
                    || cropToRegion(at: startLocation, imageFrame: imageFrame)
                    || measuringClick(at: startLocation, imageFrame: imageFrame) {
                    swallowsPress = true
                    return
                }
                if !hasActiveInteraction {
                    hasActiveInteraction = true
                    onEditorInteraction()
                    takeKeyboardFocusFromInspector()
                    model.beginInteraction(at: startLocation, imageFrame: imageFrame, boundaryFrame: boundaryFrame)
                }

                model.updateInteraction(to: location, imageFrame: imageFrame, boundaryFrame: boundaryFrame)
                updateCursor(at: location, imageFrame: imageFrame, boundaryFrame: boundaryFrame)
            }
            .onEnded { value in
                if swallowsPress {
                    swallowsPress = false
                    return
                }
                guard hasActiveInteraction else { return }
                if isCropGesture {
                    model.endCropDrag(at: value.location)
                    isCropGesture = false
                    hasActiveInteraction = false
                    updateCursor(at: value.location, imageFrame: imageFrame, boundaryFrame: boundaryFrame)
                    return
                }
                let location = projection.unproject(value.location)
                model.endInteraction(at: location, imageFrame: imageFrame, boundaryFrame: boundaryFrame)
                hasActiveInteraction = false
                updateCursor(at: location, imageFrame: imageFrame, boundaryFrame: boundaryFrame)
            }
    }

    /// A press on the canvas takes keyboard focus back from the inspector:
    /// a slider or a number field otherwise keeps it (clearing the window's
    /// focus state doesn't reach them), and with it Tab, the arrow keys and
    /// any letters typed. An annotation's own text keeps its commit handling.
    private func takeKeyboardFocusFromInspector() {
        guard let window = NSApp.currentEvent?.window,
              !(window.firstResponder is AnnoTextEditorOverlay) else { return }
        window.makeFirstResponder(nil)
    }

    /// With the eyedropper armed, a press copies the colour under it and
    /// disarms, instead of drawing. False when the eyedropper is off.
    private func pickColor() -> Bool {
        guard !model.isCropping, let probe, probe.isPicking else { return false }
        takeKeyboardFocusFromInspector()
        _ = probe.copyHovered()
        probe.isPicking = false
        return true
    }

    /// Command-click with Select starts a crop around the box under the
    /// pointer, as in Shottr (sd-qid): uses the sensitive faint-edge walk so
    /// low-contrast UI boxes keep cropping as before. On a downscaled capture
    /// not yet decoded, starts the decode and crops once ready.
    private func cropToRegion(at location: CGPoint, imageFrame: CGRect) -> Bool {
        guard !model.isCropping, model.selectedTool == .select, NSEvent.modifierFlags.contains(.command),
              let probe else { return false }
        let window = NSApp.currentEvent?.window
        if let buffer = probe.buffer {
            return applyRegionCrop(buffer: buffer, at: location, imageFrame: imageFrame, window: window)
        }
        guard imageFrame.contains(location) else { return false }
        let onEditorInteraction = self.onEditorInteraction
        return probe.queueFullResolutionAction { [weak model, weak window] buffer in
            guard let model, !model.isCropping, model.selectedTool == .select else { return }
            _ = Self.applyRegionCrop(
                model: model,
                buffer: buffer,
                at: location,
                imageFrame: imageFrame,
                window: window,
                onEditorInteraction: onEditorInteraction
            )
        }
    }

    private func applyRegionCrop(
        buffer: PixelBuffer,
        at location: CGPoint,
        imageFrame: CGRect,
        window: NSWindow?
    ) -> Bool {
        Self.applyRegionCrop(
            model: model,
            buffer: buffer,
            at: location,
            imageFrame: imageFrame,
            window: window,
            onEditorInteraction: onEditorInteraction
        )
    }

    private static func applyRegionCrop(
        model: AnnotationEditorModel,
        buffer: PixelBuffer,
        at location: CGPoint,
        imageFrame: CGRect,
        window: NSWindow?,
        onEditorInteraction: () -> Void
    ) -> Bool {
        guard buffer.width > 0, buffer.height > 0,
              let pixel = buffer.pixel(at: location, imageFrame: imageFrame),
              let span = buffer.span(x: pixel.x, y: pixel.y, sensitivity: .sensitive) else { return false }
        let scaleX = model.imageSize.width / CGFloat(buffer.width)
        let scaleY = model.imageSize.height / CGFloat(buffer.height)
        let region = CGRect(
            x: CGFloat(span.horizontal.lowerBound) * scaleX,
            y: CGFloat(span.vertical.lowerBound) * scaleY,
            width: CGFloat(span.horizontal.count) * scaleX,
            height: CGFloat(span.vertical.count) * scaleY
        )
        onEditorInteraction()
        // Return and Escape must reach the crop, not a number field.
        if let window, !(window.firstResponder is AnnoTextEditorOverlay) {
            window.makeFirstResponder(nil)
        }
        withAnimation(.canvasMoveIfAllowed) {
            model.beginCropping()
            model.cropPixelRect = CropGeometry.snapped(region, in: model.cropBounds)
        }
        return true
    }

    /// With the dock's ruler armed, a click places a two-point measurement's
    /// start or end (sd-855v). While 1, 2 or an arrow key measures with
    /// another tool, a click does nothing. Either way it never draws: the
    /// measurement stays over the image, not in it (the user, 2026-10-13).
    /// False when nothing measures.
    private func measuringClick(at location: CGPoint, imageFrame: CGRect) -> Bool {
        guard !model.isCropping, let probe, probe.measuring != nil || probe.isMeasuringTool else { return false }
        // Still the canvas's click: Escape and Tab must come here, not stay in an inspector field.
        onEditorInteraction()
        takeKeyboardFocusFromInspector()
        if probe.isMeasuringTool { probe.placeMeasurePoint(at: location, imageFrame: imageFrame) }
        return true
    }

    private func refreshCursor(imageFrame: CGRect, boundaryFrame: CGRect) {
        guard let hoveredLocation else { return }
        model.updateHoveredAnnotation(at: hoveredLocation, imageFrame: imageFrame, boundaryFrame: boundaryFrame)
        updateCursor(at: hoveredLocation, imageFrame: imageFrame, boundaryFrame: boundaryFrame)
    }

    private func updateCursor(at location: CGPoint, imageFrame: CGRect, boundaryFrame: CGRect) {
        if model.isCropping {
            setCursor(cropCursor(at: location))
            return
        }
        guard boundaryFrame.contains(location) else {
            setCursor(.arrow)
            return
        }

        if probe?.isPicking == true || probe?.isMeasuringTool == true {
            setCursor(.crosshair)
        } else if hasActiveInteraction {
            setCursor(model.isTransformingExistingAnnotation ? .arrow : .placement)
        } else if NSEvent.modifierFlags.contains(.command), model.selectedTool.createsAnnotation {
            setCursor(.crosshair)
        } else if model.selectedTool == .select
                    || model.hoveredHandle(at: location, imageFrame: imageFrame) != nil
                    || model.hoveredAnnotation(at: location, imageFrame: imageFrame, boundaryFrame: boundaryFrame) != nil {
            // The pointer over shapes and handles too, never a hand, like the Select tool's icon.
            setCursor(.arrow)
        } else {
            setCursor(.placement)
        }
    }

    /// The drag's own cursor while dragging, so a fast pointer can't flicker
    /// it through other zones; otherwise whatever a press would grab.
    private func cropCursor(at location: CGPoint) -> AnnotationCanvasCursor {
        switch model.cropDrag?.target ?? model.cropTarget(at: location) {
        case .handle(let handle): .resize(handle)
        case .move: model.isCropDragging ? .closedHand : .openHand
        case .newSelection: .crosshair
        }
    }

    private func setCursor(_ cursor: AnnotationCanvasCursor) {
        guard currentCursor != cursor else { return }
        currentCursor = cursor
        cursor.nsCursor.set()
    }
}

/// The annotation layer is AppKit, so SwiftUI cannot interpolate it. As an
/// animatable view it receives every in-between frame of a canvas animation
/// and draws the annotations with the image instead of at its destination.
private struct AnimatedAnnoCanvasLayer: View, Animatable {
    let editor: AnnoEditor
    let sourceImage: CGImage?
    let fullResolutionSource: CGImage?
    var imageFrame: CGRect
    let imageSize: CGSize
    let revision: Int

    var animatableData: CGRect.AnimatableData {
        get { imageFrame.animatableData }
        set { imageFrame.animatableData = newValue }
    }

    var body: some View {
        AnnoCanvasLayer(
            editor: editor,
            sourceImage: sourceImage,
            fullResolutionSource: fullResolutionSource,
            imageFrame: imageFrame,
            imageSize: imageSize,
            spotlightClip: nil,
            revision: revision
        )
    }
}

/// Shows a `PurgeableIOSurface` as its layer's contents: Core Animation draws the surface itself and keeps no copy
/// (a `CGImage` given to SwiftUI or a layer is copied once more). It counts as one of the surface's visible holders
/// while its window is on screen and not covered, so a surface nobody can see is volatile and costs nothing until
/// the kernel needs the memory; coming back, an untouched surface shows at once and a purged one is refilled first.
struct IOSurfaceLayerView: NSViewRepresentable {
    let surface: PurgeableIOSurface
    var gravity: CALayerContentsGravity = .resize
    /// When false, participates in window visibility/occlusion tracking without assigning `layer.contents`
    /// (used when SwiftUI `Image` renders a blurred or derived view backed by `surface`).
    var drawsContents = true

    func makeNSView(context: Context) -> SurfaceView {
        let view = SurfaceView()
        view.show(surface, gravity: gravity, drawsContents: drawsContents)
        return view
    }

    func updateNSView(_ view: SurfaceView, context: Context) {
        view.show(surface, gravity: gravity, drawsContents: drawsContents)
    }

    static func dismantleNSView(_ view: SurfaceView, coordinator: ()) {
        view.show(nil, gravity: .resize, drawsContents: false)
    }

    final class SurfaceView: NSView {
        private let holder = SurfaceHolder()
        private var drawsContents = true
        private var observers: [NSObjectProtocol] = []
        /// Runs only while AppKit calls the window visible but other windows cover all of it (`WindowCoverage`):
        /// nothing tells the app when they move away, so it looks again each second.
        private var coverCheck: Timer?

        override init(frame: NSRect) {
            super.init(frame: frame)
            wantsLayer = true
            layerContentsRedrawPolicy = .never
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

        override var wantsUpdateLayer: Bool { true }
        // Pointer events belong to the canvas's gestures and the workspace beneath.
        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func updateLayer() {
            guard let layer else { return }
            guard drawsContents else {
                layer.contents = nil
                return
            }
            // Smooth when zoomed in and mipmapped when shrunk, as SwiftUI's resizable image is. The `.resize`
            // gravities scale the surface to the layer's bounds, so `contentsScale` plays no part in sharpness.
            layer.magnificationFilter = .linear
            layer.minificationFilter = .trilinear
            layer.contents = holder.surface?.surface
        }

        func show(_ newSurface: PurgeableIOSurface?, gravity: CALayerContentsGravity, drawsContents: Bool = true) {
            if layer?.contentsGravity != gravity { layer?.contentsGravity = gravity }
            let drawChanged = self.drawsContents != drawsContents
            self.drawsContents = drawsContents
            guard newSurface !== holder.surface || drawChanged else { return }
            holder.hold(newSurface)
            needsDisplay = true
            updateVisibility()
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            observers.forEach(NotificationCenter.default.removeObserver)
            observers = []
            if let window {
                let center = NotificationCenter.default
                let update: @Sendable (Notification) -> Void = { [weak self] _ in
                    MainActor.assumeIsolated { self?.updateVisibility() }
                }
                observers = [
                    center.addObserver(forName: NSWindow.didChangeOcclusionStateNotification, object: window,
                                       queue: .main, using: update),
                    center.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil,
                                       queue: .main, using: update),
                    // Another app's windows come forward as it activates; look once they have.
                    center.addObserver(forName: NSApplication.didResignActiveNotification, object: nil,
                                       queue: .main) { [weak self] _ in
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { self?.updateVisibility() }
                    }
                ]
            }
            updateVisibility()
        }

        private func updateVisibility() {
            var covered = false
            let showing = WindowCoverage.isShowing(
                occlusionVisible: window?.occlusionState.contains(.visible) == true,
                appIsActive: NSApp.isActive
            ) {
                covered = WindowCoverage.isCovered(
                    windowNumber: window?.windowNumber ?? 0,
                    ownOpaqueWindows: Set(NSApp.windows.lazy.filter(\.isOpaque).map(\.windowNumber)))
                return covered
            }
            setCoverCheck(covered && holder.surface != nil)
            if holder.setShowing(showing), drawsContents, let layer {
                // Refilled in place: the same surface object, so Core Animation must be told to read it again.
                layer.contents = nil
                layer.contents = holder.surface?.surface
            }
        }

        private func setCoverCheck(_ on: Bool) {
            guard on != (coverCheck != nil) else { return }
            coverCheck?.invalidate()
            coverCheck = nil
            guard on else { return }
            let timer = Timer(timeInterval: 1, repeats: true) { [weak self] timer in
                MainActor.assumeIsolated {
                    guard let self else { return timer.invalidate() }
                    self.updateVisibility()
                }
            }
            timer.tolerance = 0.5
            RunLoop.main.add(timer, forMode: .common)
            coverCheck = timer
        }

        isolated deinit {
            observers.forEach(NotificationCenter.default.removeObserver)
            coverCheck?.invalidate()
        }
    }
}


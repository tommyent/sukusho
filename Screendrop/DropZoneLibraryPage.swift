//
//  DropZoneLibraryPage.swift
//  Screendrop
//
//  Library › Drop Zone page and right-hand Inspector chain editor.
//  Shows saved pipeline presets as cards that both select for editing and
//  accept direct file drops, a drop area for the active preset,
//  and live multi-file progress & result summary. Adapts to every Sukusho
//  theme (Classic, Glass, Chip — light & dark) and Reduce Transparency.
//

import AppKit
import SwiftUI

@MainActor
@Observable
final class DropZoneLibraryModel {
    static let shared = DropZoneLibraryModel()
    var isShown = false
    private init() {}
}

struct DropZoneLibraryPage: View {
    @State private var store = DropPipelineStore.shared
    @State private var coordinator = DropZoneCoordinator.shared
    @State private var library = CaptureLibraryModel.shared
    @State private var hoveredPresetID: UUID?
    @State private var isDropCanvasTargeted = false
    @AppStorage(OptimizePreferences.webPQualityKey) private var webPQuality = OptimizePreferences.defaultQuality
    @AppStorage(OptimizePreferences.webPLosslessKey) private var defaultWebPLossless = true
    @AppStorage(OptimizePreferences.jpegQualityKey) private var jpegQuality = OptimizePreferences.defaultQuality
    @CurrentTheme private var theme
    @DrawnGlass private var glass
    @FloatingGlassChrome private var floatingChrome
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    private var activePipeline: DropPipeline? { store.selectedPipeline }

    private var filteredPipelines: [DropPipeline] {
        let query = library.searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return store.pipelines }
        return store.pipelines.filter { pipeline in
            pipeline.name.localizedStandardContains(query)
                || pipeline.finish.destinationSummary.localizedStandardContains(query)
                || stepChips(for: pipeline).contains { $0.localizedStandardContains(query) }
        }
    }

    private func stepChips(for pipeline: DropPipeline) -> [String] {
        pipeline.stepChips(
            defaultWebPLossless: defaultWebPLossless,
            webPQuality: Int(webPQuality),
            jpegQuality: Int(jpegQuality)
        )
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: DS.Space.xl) {
                headerRow
                presetsSection
                if let active = activePipeline {
                    activeDropCanvas(for: active)
                }
                if let run = coordinator.activeRun {
                    runSection(run)
                }
            }
            .padding(.horizontal, DS.Space.xxl)
            .padding(.top, floatingChrome ? 58 : DS.Space.xl)
            .padding(.bottom, DS.Space.xxl)
            .frame(maxWidth: 960, alignment: .leading)
            .frame(maxWidth: .infinity, alignment: .center)
        }
        .sheet(isPresented: shareOptionsPresented) {
            if let run = coordinator.activeRun,
               case .needsShareOptions(let files, let gallery) = run.phase {
                CloudUploadOptionsPopover(
                    suggestedTitle: gallery ? "\(files.count) images" : "",
                    showsTitle: gallery || files.count == 1,
                    encryptionUnavailable: gallery ? "Galleries can’t be end-to-end encrypted yet." : CloudShareSeal.unavailableReason(fileURLs: files),
                    onCancel: { run.stop() }
                ) { options in
                    coordinator.resumeShare(for: run, files: files, gallery: gallery, options: options)
                }
            }
        }
    }

    private var shareOptionsPresented: Binding<Bool> {
        Binding(
            get: {
                guard let run = coordinator.activeRun else { return false }
                if case .needsShareOptions = run.phase { return true }
                return false
            },
            set: { shown in
                if !shown, let run = coordinator.activeRun, case .needsShareOptions = run.phase {
                    run.stop()
                }
            }
        )
    }

    private var headerRow: some View {
        HStack(spacing: DS.Space.m) {
            Text("Select a preset to edit, or drop files on any card.")
                .font(DS.TypeScale.secondary)
                .foregroundStyle(Palette.secondaryLabel)
                .padding(DS.Space.xs)
                .glassFrostBacking(in: Capsule())
            Spacer(minLength: DS.Space.m)
            GlassCapsuleButton(title: "Add Files…", systemImage: "plus.rectangle.on.folder", height: 30) {
                chooseFilesForActivePipeline()
            }
            .disabled(activePipeline == nil || coordinator.isRunning)
            GlassCapsuleButton(title: "New Pipeline", systemImage: "plus", height: 30, isProminent: true) {
                _ = store.createNew()
            }
        }
    }

    private var presetsSection: some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 255, maximum: 450), spacing: DS.Space.l)], spacing: DS.Space.l) {
            ForEach(filteredPipelines) { pipeline in
                presetCard(pipeline)
            }
        }
    }

    private func presetCard(_ pipeline: DropPipeline) -> some View {
        let isSelected = store.selectedPipeline?.id == pipeline.id
        let isDropHovered = hoveredPresetID == pipeline.id
        let shape = cardShape(radius: DS.Radius.card)
        let transforms = displayTransforms(for: pipeline)

        return VStack(alignment: .leading, spacing: DS.Space.s) {
            HStack(spacing: DS.Space.s) {
                Image(systemName: pipeline.symbol)
                    .font(DS.TypeScale.cardTitle)
                Text(pipeline.name)
                    .font(DS.TypeScale.cardTitle)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: DS.Space.xs)
                if isDropHovered {
                    Text("Drop")
                        .font(DS.TypeScale.badge)
                        .padding(.horizontal, DS.Space.s)
                        .padding(.vertical, DS.Space.xxs)
                        .background(Palette.onAccent.opacity(0.24), in: Capsule())
                }
            }
            .foregroundStyle(isDropHovered ? Palette.onAccent : Palette.label)

            FlowLayout(spacing: DS.Space.xs) {
                ForEach(Array(transforms.enumerated()), id: \.offset) { _, step in
                    Text(step)
                        .font(DS.TypeScale.badge)
                        .foregroundStyle(isDropHovered ? Palette.onAccent : Palette.label)
                        .padding(.horizontal, DS.Space.s)
                        .padding(.vertical, DS.Space.xxs)
                        .background(isDropHovered ? Palette.onAccent.opacity(0.22) : Palette.fill, in: Capsule())
                }
            }

            Label(pipeline.finish.destinationSummary, systemImage: pipeline.finish.symbol)
                .font(DS.TypeScale.label)
                .foregroundStyle(isDropHovered ? Palette.onAccent.opacity(0.9) : Palette.secondaryLabel)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(DS.Space.l)
        .frame(maxWidth: .infinity, minHeight: 92, alignment: .topLeading)
        .background {
            if isDropHovered {
                shape.fill(Palette.accent)
            } else {
                themedCardSurface(shape: shape)
            }
        }
        .overlay {
            if isDropHovered {
                shape.strokeBorder(Palette.onAccent.opacity(0.9), lineWidth: 2)
            } else {
                LibraryCardBorder(selected: isSelected, shape: shape)
            }
        }
        .shadow(color: isDropHovered ? Palette.accent.opacity(0.42) : .clear, radius: 10)
        .contentShape(shape)
        .onTapGesture {
            store.selectedID = pipeline.id
        }
        .overlay {
            AppKitFileDropOverlay(
                onHoverChange: { hovering in
                    if hovering { hoveredPresetID = pipeline.id }
                    else if hoveredPresetID == pipeline.id { hoveredPresetID = nil }
                },
                onDrop: { urls, optionHeld in
                    store.selectedID = pipeline.id
                    startDrop(urls: urls, pipeline: pipeline, optionHeld: optionHeld)
                }
            )
        }
        .contextMenu {
            Button("Run with Files…") {
                store.selectedID = pipeline.id
                chooseFilesForActivePipeline()
            }
            Button("Duplicate") { _ = store.duplicate(pipeline.id) }
            Divider()
            Button("Delete", role: .destructive) { _ = store.delete(pipeline.id) }
                .disabled(store.pipelines.count <= 1)
        }
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    private func displayTransforms(for pipeline: DropPipeline) -> [String] {
        var transforms = Array(stepChips(for: pipeline).dropLast())
        if pipeline.format == .jpeg, pipeline.skipTransparentImages {
            transforms.append("Skip alpha")
        }
        return transforms
    }

    private func activeDropCanvas(for pipeline: DropPipeline) -> some View {
        let shape = cardShape(radius: DS.Radius.panel)
        let destination = (displayTransforms(for: pipeline) + [pipeline.finish.destinationSummary]).joined(separator: " · ")

        return VStack(spacing: DS.Space.s) {
            Image(systemName: "arrow.down.to.line")
                .font(DS.TypeScale.cardTitle)
                .padding(DS.Space.s)
                .background(Palette.fill, in: Circle())
            Text(isDropCanvasTargeted ? "Drop to run “\(pipeline.name)”" : "Drop files to run “\(pipeline.name)”")
                .font(DS.TypeScale.cardTitle)
            Text(pipeline.requiresCloud ? "\(destination) · Hold ⌥ to toggle Share Options" : destination)
                .font(DS.TypeScale.label)
                .foregroundStyle(isDropCanvasTargeted ? Palette.onAccent : Palette.secondaryLabel)
        }
        .foregroundStyle(isDropCanvasTargeted ? Palette.onAccent : Palette.label)
        .multilineTextAlignment(.center)
        .padding(.vertical, DS.Space.xl)
        .padding(.horizontal, DS.Space.l)
        .frame(maxWidth: .infinity, minHeight: 100)
        .background {
            if isDropCanvasTargeted {
                shape.fill(Palette.accent)
            } else {
                themedCardSurface(shape: shape)
            }
        }
        .overlay {
            if isDropCanvasTargeted {
                shape.strokeBorder(Palette.accent, lineWidth: 2)
            } else {
                shape.strokeBorder(Palette.strongHairline, style: StrokeStyle(lineWidth: 1.25, dash: [6, 5]))
            }
        }
        .shadow(color: isDropCanvasTargeted ? Palette.accent.opacity(0.28) : .clear, radius: 14)
        .animation(.easeOut(duration: 0.14), value: isDropCanvasTargeted)
        .overlay {
            AppKitFileDropOverlay(
                onHoverChange: { isDropCanvasTargeted = $0 },
                onDrop: { urls, optionHeld in
                    startDrop(urls: urls, pipeline: pipeline, optionHeld: optionHeld)
                }
            )
        }
    }

    private func runSection(_ run: DropPipelineRun) -> some View {
        let shape = cardShape(radius: DS.Radius.card)
        return DropPipelineRunCard(
            run: run,
            compact: false,
            onDismiss: run.phase.isActive ? nil : { coordinator.clearFinishedRun() },
            onRunAgain: run.phase.isActive ? nil : {
                let urls = run.rows.map(\.source)
                let chosen = store.selectedPipeline ?? run.pipeline
                startDrop(urls: urls, pipeline: chosen, optionHeld: false)
            }
        )
        .padding(DS.Space.l)
        .background { themedCardSurface(shape: shape) }
        .overlay { LibraryCardBorder(selected: false, shape: shape) }
    }

    private func cardShape(radius: CGFloat) -> RoundedRectangle {
        RoundedRectangle(cornerRadius: theme.card.recipe.flatEdge == nil ? radius : 0, style: .continuous)
    }

    @ViewBuilder
    private func themedCardSurface(shape: RoundedRectangle) -> some View {
        if let frost = theme.card.recipe.frost, glass != nil, !reduceTransparency {
            shape.fill(frost.material.material)
                .overlay { shape.fill(frost.tint.color) }
        } else {
            shape.fill(LinearGradient(colors: theme.card.face.map(\.color), startPoint: .top, endPoint: .bottom))
                .shadow(color: .black.opacity(theme.card.shadow * 0.65), radius: 2, y: 2)
        }
    }

    private func chooseFilesForActivePipeline() {
        guard let pipeline = activePipeline else { return }
        let openPanel = NSOpenPanel()
        openPanel.title = "Choose Files for “\(pipeline.name)”"
        openPanel.prompt = "Run Pipeline"
        openPanel.canChooseFiles = true
        openPanel.canChooseDirectories = false
        openPanel.allowsMultipleSelection = true
        guard openPanel.runModal() == .OK, !openPanel.urls.isEmpty else { return }
        startDrop(urls: openPanel.urls, pipeline: pipeline, optionHeld: NSEvent.modifierFlags.contains(.option))
    }

    private func startDrop(urls: [URL], pipeline: DropPipeline, optionHeld: Bool) {
        if pipeline.requiresCloud && !CloudUploader.shared.isConfigured {
            CaptureTextFeedbackPresenter.shared.showDone(
                "Cloud Not Set Up",
                detail: "Configure Cloud in Settings › Cloud, or pick a local finish.",
                symbol: "icloud.slash",
                displayID: ActiveDisplayResolver.activeDisplayID(preferPointer: true)
            )
            return
        }
        Task {
            let files = await ShelfOptimization.regularFiles(urls)
            if files.count < urls.count {
                CaptureTextFeedbackPresenter.shared.showDone(
                    "Folders Are Left Out",
                    detail: "Drop the files inside them instead.",
                    symbol: "folder",
                    displayID: ActiveDisplayResolver.activeDisplayID(preferPointer: true)
                )
            }
            guard !files.isEmpty else { return }
            coordinator.startRun(files: files, pipeline: pipeline, optionOverridesShare: optionHeld)
        }
    }
}

/// Right-hand Library Inspector for editing and saving the selected `DropPipeline`.
struct DropZoneLibraryInspector: View {
    @State private var store = DropPipelineStore.shared
    @State private var confirmingReset = false
    @AppStorage(OptimizePreferences.webPQualityKey) private var webPQuality = OptimizePreferences.defaultQuality
    @AppStorage(OptimizePreferences.webPLosslessKey) private var defaultWebPLossless = true

    private var jpegQuality: Int {
        Int((UserDefaults.standard.object(forKey: OptimizePreferences.jpegQualityKey) as? NSNumber)?.doubleValue
            ?? OptimizePreferences.defaultQuality)
    }

    var body: some View {
        if let pipeline = store.selectedPipeline {
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    InspectorSection("Pipeline") {
                        TextField("Pipeline Name", text: binding(for: pipeline, \.name))
                            .textFieldStyle(.plain)
                            .font(DS.TypeScale.body)
                            .padding(.horizontal, InspectorMetrics.fieldInset)
                            .inspectorField()
                    }

                    InspectorSection("Resize", accessory: {
                        Text("Optional").font(.inspectorLabel).foregroundStyle(.secondary)
                    }) {
                        DropInspectorSegments("Resize", options: DropResizeLimit.allCases,
                                              selection: binding(for: pipeline, \.resize), accessibilityTitle: \.title) {
                            $0 == .original ? $0.title : String($0.rawValue)
                        }
                    }

                    InspectorSection("Optimize & Format") {
                        DropInspectorSegments("Format", options: [.same, .webP, .jpeg],
                                              selection: binding(for: pipeline, \.format)) {
                            switch $0 {
                            case .same: "Same"
                            case .webP: "WebP"
                            case .jpeg: "JPEG"
                            }
                        }

                        if pipeline.format == .webP {
                            InspectorHint(defaultWebPLossless
                                          ? "WebP mode · Lossless in Settings"
                                          : "WebP mode · Smaller at \(Int(webPQuality))% in Settings")
                            DropInspectorSegments("WebP mode", options: DropWebPMode.allCases,
                                                  selection: binding(for: pipeline, \.webPMode), title: \.title)
                        } else if pipeline.format == .jpeg {
                            InspectorHint("Uses JPEG quality \(jpegQuality)% from Settings › Optimize.")
                            InspectorToggleRow("Skip images with transparency", isOn: binding(for: pipeline, \.skipTransparentImages))
                        }

                        if pipeline.allowsDualOutput {
                            InspectorToggleRow("Keep optimized original",
                                               isOn: binding(for: pipeline, \.keepOptimizedOriginal),
                                               hint: "Also runs oxipng / jpegtran.")
                        }
                        InspectorToggleRow("Extract text (OCR)", isOn: binding(for: pipeline, \.extractOCRText),
                                           hint: "Copy recognized text to clipboard.")
                    }

                    InspectorSection("Destination") {
                        LazyVGrid(columns: [GridItem(.flexible(), spacing: DS.Space.s), GridItem(.flexible(), spacing: DS.Space.s)],
                                  spacing: DS.Space.s) {
                            finishOption(.saveBeside, current: pipeline)
                            finishOption(.saveToFolder(path: folderPath(of: pipeline)), current: pipeline)
                            finishOption(.replaceOriginals, current: pipeline)
                            finishOption(.copyFiles, current: pipeline)
                            finishOption(.uploadNow, current: pipeline)
                            finishOption(.shareOptions, current: pipeline)
                            finishOption(.gallery, current: pipeline)
                        }

                        if case .saveToFolder(let customPath) = pipeline.finish {
                            folderPickerRow(customPath: customPath, pipeline: pipeline)
                        }

                        InspectorHint("Larger outputs keep the original. Replace swaps only smaller files and moves originals to Trash.")
                    }

                    InspectorSection(accessibilityLabel: "Manage Pipeline") {
                        HStack(spacing: DS.Space.s) {
                            InspectorActionButton("Duplicate", systemImage: "plus.square.on.square") { _ = store.duplicate(pipeline.id) }
                            InspectorActionButton("Delete", systemImage: "trash", role: .destructive) { _ = store.delete(pipeline.id) }
                                .disabled(store.pipelines.count <= 1)
                            InspectorActionButton("Reset", systemImage: "arrow.counterclockwise") { confirmingReset = true }
                                .help("Restore the 4 built-in presets")
                        }
                    }
                }
            }
            .confirmationDialog("Reset Drop Zone chains?", isPresented: $confirmingReset, titleVisibility: .visible) {
                Button("Reset to Defaults", role: .destructive) { store.resetToDefaults() }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("This removes any custom chains you created and restores the 4 built-in presets.")
            }
        } else {
            LibraryInspectorPlaceholder(symbol: "tray.and.arrow.down", title: "Pipeline Details",
                                        message: "Select a pipeline to edit.")
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func folderPath(of pipeline: DropPipeline) -> String? {
        if case .saveToFolder(let path) = pipeline.finish { return path }
        return nil
    }

    private func folderPickerRow(customPath: String?, pipeline: DropPipeline) -> some View {
        let resolved = pipeline.finish.resolvedFolder(defaultFolder: ScreendropPreferences.exportDirectory) ?? ScreendropPreferences.exportDirectory
        return HStack(spacing: 6) {
            Image(systemName: "folder.fill")
                .font(.system(size: 11))
                .foregroundStyle(Palette.secondaryLabel)
            Text(resolved.lastPathComponent)
                .font(DS.TypeScale.caption.weight(.medium))
                .lineLimit(1)
                .truncationMode(.middle)
                .help(resolved.path)
            Spacer()
            if customPath != nil {
                Button("Default") {
                    var updated = pipeline
                    updated.finish = .saveToFolder(path: nil)
                    store.update(updated)
                }
                .controlSize(.mini)
            }
            Button("Choose…") {
                let openPanel = NSOpenPanel()
                openPanel.title = "Choose Save Folder"
                openPanel.prompt = "Choose"
                openPanel.canChooseFiles = false
                openPanel.canChooseDirectories = true
                openPanel.canCreateDirectories = true
                openPanel.allowsMultipleSelection = false
                openPanel.directoryURL = resolved
                if openPanel.runModal() == .OK, let url = openPanel.url {
                    var updated = pipeline
                    updated.finish = .saveToFolder(path: url.path)
                    store.update(updated)
                }
            }
            .controlSize(.mini)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .background(Palette.fill, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
    }

    private func finishOption(_ finish: DropPipelineFinish, current: DropPipeline) -> some View {
        DropDestinationButton(finish: finish, selected: current.finish.kind == finish.kind) {
            var updated = current
            updated.finish = finish
            updated.symbol = finish.symbol
            store.update(updated)
        }
    }

    private func binding<Value>(for pipeline: DropPipeline, _ keyPath: WritableKeyPath<DropPipeline, Value>) -> Binding<Value> {
        Binding(
            get: { store.pipeline(id: pipeline.id)?[keyPath: keyPath] ?? pipeline[keyPath: keyPath] },
            set: { newValue in
                guard var updated = store.pipeline(id: pipeline.id) else { return }
                updated[keyPath: keyPath] = newValue
                store.update(updated)
            }
        )
    }
}

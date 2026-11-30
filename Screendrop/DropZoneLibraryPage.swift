//
//  DropZoneLibraryPage.swift
//  Screendrop
//
//  Library › Drop Zone page and right-hand Inspector chain editor.
//  Shows saved pipeline presets as cards that both select for editing and
//  accept direct file drops, a large drop canvas for the active preset,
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
    @CurrentTheme private var theme
    @DrawnGlass private var glass
    @FloatingGlassChrome private var floatingChrome
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    private var activePipeline: DropPipeline? { store.selectedPipeline }

    private var filteredPipelines: [DropPipeline] {
        let query = library.searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return store.pipelines }
        return store.pipelines.filter { pipeline in
            pipeline.name.localizedStandardContains(query)
                || pipeline.finish.destinationSummary.localizedStandardContains(query)
                || pipeline.stepChips().contains { $0.localizedStandardContains(query) }
        }
    }

    private var webPQuality: Int {
        Int((UserDefaults.standard.object(forKey: OptimizePreferences.webPQualityKey) as? NSNumber)?.doubleValue
            ?? OptimizePreferences.defaultQuality)
    }

    private var jpegQuality: Int {
        Int((UserDefaults.standard.object(forKey: OptimizePreferences.jpegQualityKey) as? NSNumber)?.doubleValue
            ?? OptimizePreferences.defaultQuality)
    }

    private var defaultWebPLossless: Bool {
        UserDefaults.standard.object(forKey: OptimizePreferences.webPLosslessKey) as? Bool ?? true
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
            VStack(alignment: .leading, spacing: 2) {
                Text("Saved Pipelines")
                    .font(DS.TypeScale.title)
                    .foregroundStyle(Palette.label)
                Text("Click a preset to edit it in the Inspector, or drop files straight onto any card.")
                    .font(DS.TypeScale.secondary)
                    .foregroundStyle(Palette.secondaryLabel)
            }
            .workspaceTextPlate()
            Spacer(minLength: 8)
            Button {
                chooseFilesForActivePipeline()
            } label: {
                Label("Add Files…", systemImage: "plus.rectangle.on.folder")
            }
            .controlSize(.regular)
            .disabled(activePipeline == nil || coordinator.isRunning)

            Button {
                _ = store.createNew()
            } label: {
                Label("New Pipeline", systemImage: "plus")
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.regular)
        }
    }

    private var presetsSection: some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 244, maximum: 320), spacing: DS.Space.m)], spacing: DS.Space.m) {
            ForEach(filteredPipelines) { pipeline in
                presetCard(pipeline)
            }
        }
    }

    private func presetCard(_ pipeline: DropPipeline) -> some View {
        let isSelected = store.selectedPipeline?.id == pipeline.id
        let isDropHovered = hoveredPresetID == pipeline.id
        let shape = RoundedRectangle(cornerRadius: DS.Radius.card, style: .continuous)
        let chips = pipeline.stepChips(
            defaultWebPLossless: defaultWebPLossless,
            webPQuality: webPQuality,
            jpegQuality: jpegQuality
        )

        return VStack(alignment: .leading, spacing: DS.Space.s) {
            HStack(spacing: 6) {
                Image(systemName: pipeline.symbol)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(isDropHovered ? Palette.onAccent : (isSelected ? Palette.accent : Palette.label))
                Text(pipeline.name)
                    .font(DS.TypeScale.body.weight(.semibold))
                    .foregroundStyle(isDropHovered ? Palette.onAccent : Palette.label)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 4)
                if isDropHovered {
                    Text("Drop")
                        .font(.system(size: 9.5, weight: .bold))
                        .foregroundStyle(Palette.onAccent)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Palette.onAccent.opacity(0.24), in: Capsule())
                } else if isSelected {
                    Text("Active")
                        .font(.system(size: 9.5, weight: .semibold))
                        .foregroundStyle(Palette.accent)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Palette.accent.opacity(0.16), in: Capsule())
                }
            }

            FlowLayout(spacing: 4) {
                ForEach(Array(chips.enumerated()), id: \.offset) { idx, chip in
                    HStack(spacing: 4) {
                        if idx > 0 {
                            Text("→")
                                .font(.system(size: 9))
                                .foregroundStyle(isDropHovered ? Palette.onAccent.opacity(0.75) : Palette.tertiaryLabel)
                        }
                        Text(chip)
                            .font(.system(size: 10, weight: .medium))
                            .foregroundStyle(isDropHovered ? Palette.onAccent : Palette.label)
                            .padding(.horizontal, 5.5)
                            .padding(.vertical, 2)
                            .background(isDropHovered ? Palette.onAccent.opacity(0.22) : Palette.selectedFill,
                                        in: RoundedRectangle(cornerRadius: 5, style: .continuous))
                    }
                }
            }

            Text(pipeline.finish.destinationSummary)
                .font(DS.TypeScale.caption)
                .foregroundStyle(isDropHovered ? Palette.onAccent.opacity(0.9) : Palette.secondaryLabel)
                .lineLimit(1)
        }
        .padding(DS.Space.l)
        .frame(maxWidth: .infinity, minHeight: 80, alignment: .topLeading)
        .background {
            if isDropHovered {
                shape.fill(Palette.accent)
            } else {
                themedCardSurface(shape: shape, highlighted: isSelected)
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
    }

    private func activeDropCanvas(for pipeline: DropPipeline) -> some View {
        let shape = RoundedRectangle(cornerRadius: DS.Radius.panel, style: .continuous)
        let chips = pipeline.stepChips(
            defaultWebPLossless: defaultWebPLossless,
            webPQuality: webPQuality,
            jpegQuality: jpegQuality
        )

        return VStack(spacing: DS.Space.m) {
            HStack(spacing: 6) {
                Image(systemName: isDropCanvasTargeted ? "arrow.down.circle.fill" : pipeline.symbol)
                    .font(.system(size: 13, weight: .semibold))
                Text(isDropCanvasTargeted ? "Drop to run “\(pipeline.name)”" : "Drop files here to run “\(pipeline.name)”")
                    .font(DS.TypeScale.secondary.weight(.semibold))
            }
            .foregroundStyle(isDropCanvasTargeted ? Palette.onAccent : Palette.accent)
            .padding(.horizontal, 12)
            .padding(.vertical, 5)
            .background(isDropCanvasTargeted ? Palette.accent : Palette.accent.opacity(0.14), in: Capsule())

            HStack(spacing: 8) {
                ForEach(Array(chips.enumerated()), id: \.offset) { idx, chip in
                    if idx > 0 {
                        Image(systemName: "arrow.right")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(Palette.tertiaryLabel)
                    }
                    HStack(spacing: 5) {
                        Text("\(idx + 1)")
                            .font(.system(size: 9.5, weight: .bold))
                            .foregroundStyle(Palette.onAccent)
                            .frame(width: 16, height: 16)
                            .background(Palette.accent, in: Circle())
                        Text(chip)
                            .font(DS.TypeScale.secondary.weight(.semibold))
                            .foregroundStyle(Palette.label)
                    }
                    .padding(.horizontal, 9)
                    .padding(.vertical, 5)
                    .background(Palette.selectedFill, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                }
            }

            Text(pipeline.requiresCloud
                ? "\(pipeline.finish.destinationSummary) · Hold ⌥ on drop to toggle Share Options"
                : "\(pipeline.finish.destinationSummary) · Larger outputs automatically keep the original")
                .font(DS.TypeScale.label)
                .foregroundStyle(Palette.secondaryLabel)
                .multilineTextAlignment(.center)
        }
        .padding(.vertical, 28)
        .padding(.horizontal, DS.Space.xl)
        .frame(maxWidth: .infinity, minHeight: 168)
        .background {
            if isDropCanvasTargeted {
                shape.fill(Palette.accent.opacity(0.16))
            } else {
                themedCardSurface(shape: shape, highlighted: false)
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
        let shape = RoundedRectangle(cornerRadius: DS.Radius.card, style: .continuous)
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
        .background { themedCardSurface(shape: shape, highlighted: false) }
        .overlay { LibraryCardBorder(selected: false, shape: shape) }
    }

    @ViewBuilder
    private func themedCardSurface(shape: RoundedRectangle, highlighted: Bool) -> some View {
        if let frost = (reduceTransparency ? nil : theme.card.recipe.frost) {
            ZStack {
                shape.fill(.regularMaterial)
                shape.fill(frost.tint.color)
                if highlighted {
                    shape.fill(Palette.accent.opacity(0.10))
                }
            }
        } else {
            ZStack {
                shape.fill(colorScheme == .dark ? Color(nsColor: .controlBackgroundColor) : Color(nsColor: .windowBackgroundColor))
                if highlighted {
                    shape.fill(Palette.accent.opacity(0.08))
                }
            }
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

    private var webPQuality: Int {
        Int((UserDefaults.standard.object(forKey: OptimizePreferences.webPQualityKey) as? NSNumber)?.doubleValue
            ?? OptimizePreferences.defaultQuality)
    }

    private var jpegQuality: Int {
        Int((UserDefaults.standard.object(forKey: OptimizePreferences.jpegQualityKey) as? NSNumber)?.doubleValue
            ?? OptimizePreferences.defaultQuality)
    }

    var body: some View {
        if let pipeline = store.selectedPipeline {
            ScrollView {
                VStack(alignment: .leading, spacing: DS.Space.l) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Edit Pipeline")
                            .font(DS.TypeScale.body.weight(.semibold))
                            .foregroundStyle(Palette.label)
                        Text("Runs in order on each dropped file.")
                            .font(DS.TypeScale.caption)
                            .foregroundStyle(Palette.secondaryLabel)
                    }

                    TextField("Pipeline Name", text: binding(for: pipeline, \.name))
                        .textFieldStyle(.roundedBorder)

                    Divider()

                    VStack(alignment: .leading, spacing: 6) {
                        sectionHeader("1 · Resize (Optional)")
                        Picker("Resize", selection: binding(for: pipeline, \.resize)) {
                            ForEach(DropResizeLimit.allCases) { limit in
                                Text(limit.title).tag(limit)
                            }
                        }
                        .pickerStyle(.segmented)
                        .labelsHidden()
                        .controlSize(.small)
                    }

                    Divider()

                    VStack(alignment: .leading, spacing: DS.Space.m) {
                        sectionHeader("2 · Optimize & Format")
                        Picker("Format", selection: binding(for: pipeline, \.format)) {
                            Text("Same").tag(ShelfOptimization.Format.same)
                            Text("WebP").tag(ShelfOptimization.Format.webP)
                            Text("JPEG").tag(ShelfOptimization.Format.jpeg)
                        }
                        .pickerStyle(.segmented)
                        .labelsHidden()
                        .controlSize(.small)

                        if pipeline.format == .webP {
                            VStack(alignment: .leading, spacing: 4) {
                                Text("WebP Mode (Quality \(webPQuality)% in Settings)")
                                    .font(DS.TypeScale.caption)
                                    .foregroundStyle(Palette.secondaryLabel)
                                Picker("WebP Mode", selection: binding(for: pipeline, \.webPMode)) {
                                    ForEach(DropWebPMode.allCases) { mode in
                                        Text(mode.title).tag(mode)
                                    }
                                }
                                .pickerStyle(.segmented)
                                .labelsHidden()
                                .controlSize(.small)
                            }
                        } else if pipeline.format == .jpeg {
                            Text("Uses JPEG quality \(jpegQuality)% from Settings › Optimize.")
                                .font(DS.TypeScale.caption)
                                .foregroundStyle(Palette.secondaryLabel)
                        }

                        if pipeline.format == .jpeg {
                            Toggle("Skip images with transparency", isOn: Binding(
                                get: { pipeline.skipTransparentImages },
                                set: { value in
                                    var updated = pipeline
                                    updated.skipTransparentImages = value
                                    store.update(updated)
                                }
                            ))
                            .font(DS.TypeScale.secondary)
                            .toggleStyle(.checkbox)
                        }

                        if pipeline.allowsDualOutput {
                            Toggle(isOn: binding(for: pipeline, \.keepOptimizedOriginal)) {
                                VStack(alignment: .leading, spacing: 1) {
                                    Text("Also keep optimized original")
                                        .font(DS.TypeScale.secondary)
                                    Text("Runs oxipng / jpegtran alongside \(pipeline.format == .webP ? "WebP" : "JPEG")")
                                        .font(DS.TypeScale.caption)
                                        .foregroundStyle(Palette.secondaryLabel)
                                }
                            }
                            .toggleStyle(.switch)
                            .controlSize(.small)
                        }

                        Toggle(isOn: binding(for: pipeline, \.extractOCRText)) {
                            VStack(alignment: .leading, spacing: 1) {
                                Text("Extract text (OCR)")
                                    .font(DS.TypeScale.secondary)
                                Text("Copy recognized text to clipboard")
                                    .font(DS.TypeScale.caption)
                                    .foregroundStyle(Palette.secondaryLabel)
                            }
                        }
                        .toggleStyle(.switch)
                        .controlSize(.small)
                    }

                    Divider()

                    VStack(alignment: .leading, spacing: DS.Space.s) {
                        sectionHeader("3 · Finish With")
                        LazyVGrid(columns: [GridItem(.flexible(), spacing: 6), GridItem(.flexible(), spacing: 6)], spacing: 6) {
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

                        Text("If a converted file comes out larger than its original, Sukusho keeps the original. Replace only swaps strictly smaller files and moves originals to Trash.")
                            .font(DS.TypeScale.caption)
                            .foregroundStyle(Palette.secondaryLabel)
                            .padding(.top, 2)
                    }

                    Divider()

                    HStack(spacing: DS.Space.s) {
                        Button("Duplicate") { _ = store.duplicate(pipeline.id) }
                            .controlSize(.small)
                        Button("Delete", role: .destructive) { _ = store.delete(pipeline.id) }
                            .controlSize(.small)
                            .disabled(store.pipelines.count <= 1)
                        Spacer()
                        Button("Reset") { confirmingReset = true }
                            .controlSize(.small)
                            .help("Restore the 4 built-in presets")
                    }
                }
                .padding(DS.Space.l)
            }
            .confirmationDialog("Reset Drop Zone chains?", isPresented: $confirmingReset, titleVisibility: .visible) {
                Button("Reset to Defaults", role: .destructive) { store.resetToDefaults() }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("This removes any custom chains you created and restores the 4 built-in presets.")
            }
        } else {
            Text("Select a pipeline to edit.")
                .foregroundStyle(Palette.secondaryLabel)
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
        let selected = current.finish.kind == finish.kind
        return Button {
            var updated = current
            updated.finish = finish
            updated.symbol = finish.symbol
            store.update(updated)
        } label: {
            HStack(spacing: 5) {
                Image(systemName: finish.symbol)
                    .font(.system(size: 10.5, weight: .semibold))
                Text(finish.title)
                    .font(DS.TypeScale.label.weight(selected ? .semibold : .medium))
                    .lineLimit(1)
                Spacer(minLength: 0)
            }
            .foregroundStyle(selected ? Palette.onAccent : Palette.label)
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .background(selected ? Palette.accent : Palette.selectedFill,
                        in: RoundedRectangle(cornerRadius: 7, style: .continuous))
        }
        .buttonStyle(.plain)
    }

    private func sectionHeader(_ text: String) -> some View {
        Text(text.uppercased())
            .font(.system(size: 10, weight: .bold))
            .tracking(0.35)
            .foregroundStyle(Palette.secondaryLabel)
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

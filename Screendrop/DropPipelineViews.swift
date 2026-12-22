//
//  DropPipelineViews.swift
//  Screendrop
//
//  Shared UI components for Sukusho's Drop Zone:
//  - `AppKitFileDropOverlay`: AppKit NSDraggingDestination wrapper so file drops
//    work identically on macOS 26 and macOS 27 (avoiding SwiftUI `.dropDestination`'s
//    macOS 26 quirk).
//  - `DropStageTrayView`: inline chain builder when files land on the Stage Tray tile.
//  - `DropPipelineRunCard`: live multi-file step progress & finished result summary,
//    used in both the floating drop panel and the Library Drop Zone page.
//

import AppKit
import SwiftUI

/// AppKit file-drop overlay for Library preset cards and drop zones so drags work
/// consistently on macOS 26 and macOS 27 and pass clicks through normally.
struct AppKitFileDropOverlay: NSViewRepresentable {
    let onHoverChange: (Bool) -> Void
    let onDrop: ([URL], Bool) -> Void

    func makeNSView(context: Context) -> DropReceiverView {
        let view = DropReceiverView()
        view.onHoverChange = onHoverChange
        view.onDrop = onDrop
        view.registerForDraggedTypes([.fileURL])
        return view
    }

    func updateNSView(_ view: DropReceiverView, context: Context) {
        view.onHoverChange = onHoverChange
        view.onDrop = onDrop
    }

    final class DropReceiverView: NSView {
        var onHoverChange: ((Bool) -> Void)?
        var onDrop: (([URL], Bool) -> Void)?

        // Never block normal clicks or SwiftUI button taps underneath; AppKit still
        // delivers dragging callbacks to registered dragging destinations.
        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
            guard sender.draggingPasteboard.canReadObject(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) else {
                return []
            }
            onHoverChange?(true)
            return sender.draggingSourceOperationMask.contains(.copy) ? .copy : .generic
        }

        override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
            guard sender.draggingPasteboard.canReadObject(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) else {
                return []
            }
            return sender.draggingSourceOperationMask.contains(.copy) ? .copy : .generic
        }

        override func draggingExited(_ sender: NSDraggingInfo?) {
            onHoverChange?(false)
        }

        override func draggingEnded(_ sender: NSDraggingInfo) {
            onHoverChange?(false)
        }

        override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
            onHoverChange?(false)
            let urls = ShakeShelfFiles.fileURLs(on: sender.draggingPasteboard)
            guard !urls.isEmpty else { return false }
            let optionHeld = NSEvent.modifierFlags.contains(.option)
            DispatchQueue.main.async { [onDrop] in onDrop?(urls, optionHeld) }
            return true
        }
    }
}

struct DropInspectorSegments<Option: Hashable>: View {
    let label: String
    let options: [Option]
    @Binding var selection: Option
    let title: (Option) -> String
    let accessibilityTitle: ((Option) -> String)?

    init(
        _ label: String,
        options: [Option],
        selection: Binding<Option>,
        accessibilityTitle: ((Option) -> String)? = nil,
        title: @escaping (Option) -> String
    ) {
        self.label = label
        self.options = options
        self._selection = selection
        self.title = title
        self.accessibilityTitle = accessibilityTitle
    }

    var body: some View {
        InspectorSegmented(
            options: options,
            isSelected: { $0 == selection },
            onTap: { if $0 != selection { selection = $0 } },
            label: { Text(title($0)).font(.inspectorSegment).lineLimit(1).minimumScaleFactor(0.8) }
        )
        .accessibilityRepresentation {
            Picker(label, selection: $selection) {
                ForEach(options, id: \.self) { Text(accessibilityTitle?($0) ?? title($0)).tag($0) }
            }
            .pickerStyle(.segmented)
        }
    }
}

struct DropDestinationButton: View {
    let finish: DropPipelineFinish
    let selected: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Label(finish.title, systemImage: finish.symbol)
                .font(.inspectorValue)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
                .foregroundStyle(selected ? Palette.label : .secondary)
                .padding(.horizontal, InspectorMetrics.fieldInset)
                .frame(maxWidth: .infinity, alignment: .leading)
                .inspectorField()
                .overlay {
                    if selected {
                        Capsule().strokeBorder(Palette.accent, lineWidth: 1.5)
                    }
                }
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

/// Ad-hoc chain builder opened when files drop onto the Stage Tray tile.
struct DropStageTrayView: View {
    static let width: CGFloat = 376

    let tray: StageTray
    let offersCloud: Bool
    let workerSupportsGalleries: Bool
    let onRun: (DropPipeline, Bool) -> Void
    let onCancel: () -> Void

    @State private var resize: DropResizeLimit = .original
    @State private var format: ShelfOptimization.Format = .webP
    @State private var webPMode: DropWebPMode = .smaller
    @State private var keepOptimizedOriginal = false
    @State private var extractOCRText = false
    @State private var finish: DropPipelineFinish = .saveBeside
    @State private var saveAsPreset = false
    @State private var presetName = ""

    /// What Run takes.
    private var files: [URL] { tray.chosen.map(\.url) }

    private var canOfferGallery: Bool {
        offersCloud && ShakeShelfFiles.canShareGallery(files, workerSupportsGalleries: workerSupportsGalleries)
    }

    private var hasOriginals: Bool { !ShelfFileSave.goToSaveFolder(files) }
    private var canSaveBeside: Bool { files.isEmpty || files.contains { !ShelfFileSave.goToSaveFolder([$0]) } }

    private var draftPipeline: DropPipeline {
        DropPipeline(
            name: presetName.trimmingCharacters(in: .whitespacesAndNewlines),
            symbol: finish.symbol,
            resize: resize,
            format: format,
            webPMode: webPMode,
            keepOptimizedOriginal: keepOptimizedOriginal,
            extractOCRText: extractOCRText,
            finish: finish,
            isBuiltIn: false
        ).normalized()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: DS.Space.m) {
            header
            stagedFilesStrip
            stepControls
                // The files change while the tray is open, and with them what can be done.
                .onChange(of: [hasOriginals, canSaveBeside], initial: true) {
                    if (finish == .replaceOriginals && !hasOriginals) || (finish == .saveBeside && !canSaveBeside) {
                        finish = canSaveBeside ? .saveBeside : .saveToFolder(path: nil)
                    }
                }
            saveRow
            footerButtons
        }
        .padding(DS.Space.l)
        .frame(width: Self.width)
        .glassEffect(.regular, in: RoundedRectangle(cornerRadius: DS.Radius.panel, style: .continuous))
        .padding(DS.Space.l)
    }

    private var header: some View {
        HStack {
            VStack(alignment: .leading, spacing: 1) {
                Text("Stage Tray")
                    .font(DS.TypeScale.body.weight(.semibold))
                    .foregroundStyle(Palette.label)
                Text("Pick steps to run on \(files.count == 1 ? "1 file" : "\(files.count) files")")
                    .font(DS.TypeScale.caption)
                    .foregroundStyle(Palette.secondaryLabel)
            }
            Spacer()
            Button(action: onCancel) {
                Image(systemName: "xmark")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(Palette.secondaryLabel)
                    .frame(width: 22, height: 22)
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .help("Dismiss (Esc)")
            .accessibilityLabel("Dismiss")
        }
    }

    private var stagedFilesStrip: some View {
        HStack(spacing: DS.Space.xs) {
            ForEach(Array(files.prefix(2)), id: \.self) { file in
                Text(file.lastPathComponent)
                    .font(DS.TypeScale.caption.weight(.medium))
                    .foregroundStyle(Palette.label)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 3)
                    .background(Palette.selectedFill, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
            }
            if files.count > 2 {
                Text("+\(files.count - 2)")
                    .font(DS.TypeScale.caption.weight(.semibold))
                    .foregroundStyle(Palette.secondaryLabel)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 3)
                    .background(Palette.selectedFill, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
            }
            Spacer(minLength: 0)
        }
    }

    private var stepControls: some View {
        VStack(alignment: .leading, spacing: DS.Space.m) {
            VStack(alignment: .leading, spacing: 4) {
                sectionLabel("Resize")
                DropInspectorSegments("Resize", options: DropResizeLimit.allCases, selection: $resize,
                                      accessibilityTitle: \.title) {
                    $0 == .original ? $0.title : String($0.rawValue)
                }
            }

            VStack(alignment: .leading, spacing: 6) {
                sectionLabel("Optimize & Format")
                DropInspectorSegments("Format", options: ShelfOptimization.Format.allCases, selection: $format) {
                    switch $0 {
                    case .same: "Same Format"
                    case .webP: "WebP"
                    case .jpeg: "JPEG"
                    }
                }

                if format == .webP {
                    DropInspectorSegments("WebP mode", options: DropWebPMode.allCases, selection: $webPMode, title: \.title)
                }

                if format != .same && finish != .replaceOriginals {
                    InspectorToggleRow("Also keep optimized original", isOn: $keepOptimizedOriginal)
                }

                InspectorToggleRow("Extract text (OCR)", isOn: $extractOCRText)
            }

            VStack(alignment: .leading, spacing: 5) {
                sectionLabel("Destination")
                LazyVGrid(columns: [GridItem(.flexible(), spacing: 5), GridItem(.flexible(), spacing: 5)], spacing: 5) {
                    if canSaveBeside { finishChip(.saveBeside) }
                    finishChip(.saveToFolder(path: nil))
                    if hasOriginals { finishChip(.replaceOriginals) }
                    finishChip(.copyFiles)
                    if offersCloud {
                        finishChip(.uploadNow)
                        finishChip(.shareOptions)
                    }
                    if canOfferGallery {
                        finishChip(.gallery)
                    }
                }
            }
        }
    }

    private func finishChip(_ option: DropPipelineFinish) -> some View {
        DropDestinationButton(finish: option, selected: finish.kind == option.kind) {
            finish = option
            if option == .replaceOriginals { keepOptimizedOriginal = false }
        }
    }

    private var saveRow: some View {
        VStack(alignment: .leading, spacing: 5) {
            InspectorToggleRow("Save as preset", isOn: $saveAsPreset)
            if saveAsPreset {
                TextField(draftPipeline.derivedName, text: $presetName)
                    .textFieldStyle(.plain)
                    .font(DS.TypeScale.body)
                    .padding(.horizontal, InspectorMetrics.fieldInset)
                    .inspectorField()
            }
        }
    }

    private var footerButtons: some View {
        HStack(spacing: DS.Space.s) {
            Button("Cancel", action: onCancel)
                .controlSize(.regular)
            Spacer()
            Button {
                let finalPipeline = draftPipeline
                if saveAsPreset {
                    DropPipelineStore.shared.add(finalPipeline)
                }
                onRun(finalPipeline, NSEvent.modifierFlags.contains(.option))
            } label: {
                Text("Run Chain on \(files.count == 1 ? "1 File" : "\(files.count) Files")")
                    .fontWeight(.semibold)
            }
            .buttonStyle(.borderedProminent)
            .keyboardShortcut(.return, modifiers: [])
            .disabled(files.isEmpty)
        }
    }

    private func sectionLabel(_ title: String) -> some View {
        Text(title)
            .font(.inspectorSectionHeader)
            .foregroundStyle(Palette.label)
            .accessibilityAddTraits(.isHeader)
    }
}

/// Multi-file progress and finished-result view for a `DropPipelineRun`, shared between the
/// floating shelf/menu-bar panel and the Library Drop Zone page.
struct DropPipelineRunCard: View {
    let run: DropPipelineRun
    var compact: Bool = true
    var onDismiss: (() -> Void)? = nil
    var onRunAgain: (() -> Void)? = nil

    private static let rowHeight: CGFloat = 44
    private static let maxVisibleRows = 6

    var body: some View {
        VStack(alignment: .leading, spacing: DS.Space.m) {
            header
            if run.phase.isActive {
                ProgressView(value: run.fraction)
                    .progressViewStyle(.linear)
                    .tint(Palette.accent)
            } else if let summary = run.summary {
                summaryBanner(summary)
            }

            ScrollView {
                VStack(spacing: 0) {
                    ForEach(Array(run.rows.enumerated()), id: \.element.id) { index, row in
                        if index > 0 { Divider() }
                        DropPipelineFileRowView(row: row, plannedSteps: run.plannedSteps)
                            .frame(minHeight: Self.rowHeight)
                    }
                }
            }
            .frame(height: CGFloat(min(run.rows.count, Self.maxVisibleRows)) * Self.rowHeight)
            .scrollBounceBehavior(.basedOnSize)

            if let summary = run.summary {
                resultActions(summary)
            }
        }
    }

    private var header: some View {
        HStack(spacing: DS.Space.s) {
            VStack(alignment: .leading, spacing: 1) {
                Text(headerTitle)
                    .font(DS.TypeScale.body.weight(.semibold))
                    .foregroundStyle(Palette.label)
                    .monospacedDigit()
                    .lineLimit(1)
                Text(run.subtitle)
                    .font(DS.TypeScale.caption)
                    .foregroundStyle(Palette.secondaryLabel)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            Spacer(minLength: 4)
            if run.phase == .running {
                GlassCapsuleButton(title: "Stop", height: GlassMetrics.compactHeight) { run.stop() }
                    .help("Keep what's finished; stop remaining files")
            } else if let totalDelta = totalSavingsLabel {
                Text(totalDelta)
                    .font(DS.TypeScale.body.weight(.bold))
                    .foregroundStyle(Palette.success)
                    .monospacedDigit()
            }
            if let onDismiss {
                Button(action: onDismiss) {
                    Image(systemName: "xmark")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(Palette.secondaryLabel)
                        .frame(width: 22, height: 22)
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .help("Dismiss (Esc)")
                .accessibilityLabel("Dismiss")
            }
        }
    }

    private var headerTitle: String {
        if run.phase.isActive {
            let current = (run.currentIndex ?? max(0, run.rows.count - 1)) + 1
            let pct = Int((run.fraction * 100).rounded())
            return "Running \(min(current, run.rows.count)) of \(run.rows.count) · \(pct)%"
        }
        let countLabel = run.rows.count == 1 ? "1 file" : "\(run.rows.count) files"
        if run.totalOriginalBytes > 0 && run.totalResultBytes < run.totalOriginalBytes {
            return "\(countLabel) · \(Self.size(run.totalOriginalBytes)) → \(Self.size(run.totalResultBytes))"
        }
        return countLabel
    }

    private var totalSavingsLabel: String? {
        guard run.totalOriginalBytes > 0, run.totalResultBytes < run.totalOriginalBytes else { return nil }
        return Self.percentChange(from: run.totalOriginalBytes, to: run.totalResultBytes)
    }

    private func summaryBanner(_ summary: DropPipelineRun.Summary) -> some View {
        let icon: String
        let tint: Color
        if case .stopped = run.phase {
            icon = "stop.circle"
            tint = Palette.secondaryLabel
        } else if summary.isFailure {
            icon = "exclamationmark.triangle.fill"
            tint = Palette.warning
        } else {
            icon = "checkmark.circle.fill"
            tint = Palette.success
        }
        return HStack(spacing: 6) {
            Image(systemName: icon)
                .font(.system(size: 12))
                .foregroundStyle(tint)
                .accessibilityHidden(true)
            Text("\(summary.title) · \(summary.detail)")
                .font(DS.TypeScale.label.weight(.medium))
                .foregroundStyle(Palette.label)
                .lineLimit(2)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 6)
        .background(tint.opacity(0.14), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
    }

    @ViewBuilder private func resultActions(_ summary: DropPipelineRun.Summary) -> some View {
        let row = HStack(spacing: DS.Space.s) {
            runActions(summary)
            Spacer(minLength: 0)
            doneAction
        }
        if compact {
            row
        } else {
            ViewThatFits(in: .horizontal) {
                row
                FlowLayout(spacing: DS.Space.s) {
                    runActions(summary)
                    doneAction
                }
            }
        }
    }

    @ViewBuilder private func runActions(_ summary: DropPipelineRun.Summary) -> some View {
        if !summary.savedURLs.isEmpty {
            GlassCapsuleButton(title: "Reveal in Finder", systemImage: "folder", height: GlassMetrics.compactHeight, isProminent: true) {
                NSWorkspace.shared.activateFileViewerSelecting(summary.savedURLs)
            }
        }
        if !summary.savedURLs.isEmpty || run.rows.contains(where: { $0.primaryResult != nil && !$0.status.isSkipped }) {
            GlassCapsuleButton(title: "Copy Files", systemImage: "doc.on.doc", height: GlassMetrics.compactHeight) {
                Task {
                    let (urls, omitted) = await run.filesForResultCopy()
                    guard !Task.isCancelled else { return }
                    let feedback = CaptureTextFeedbackPresenter.shared
                    let displayID = ActiveDisplayResolver.activeDisplayID(preferPointer: true)
                    let skipped = omitted == 1
                        ? "Skipped 1 original that changed or couldn’t be verified."
                        : "Skipped \(omitted) originals that changed or couldn’t be verified."
                    guard !urls.isEmpty else {
                        feedback.showFailed("Nothing to Copy", detail: omitted == 0 ? "No files are available." : skipped,
                                            displayID: displayID)
                        return
                    }
                    do {
                        try VideoFileActions.copyFilesToClipboard(from: urls)
                        feedback.showDone(urls.count == 1 ? "File Copied" : "\(urls.count) Files Copied",
                                          detail: omitted == 0 ? "Ready to paste" : skipped, displayID: displayID)
                    } catch {
                        feedback.showFailed("Couldn’t Copy", detail: error.localizedDescription, displayID: displayID)
                    }
                }
            }
        }
        if let onRunAgain {
            GlassCapsuleButton(title: "Run Again", height: GlassMetrics.compactHeight, action: onRunAgain)
        }
    }

    @ViewBuilder private var doneAction: some View {
        if let onDismiss {
            GlassCapsuleButton(title: "Done", height: GlassMetrics.compactHeight, action: onDismiss)
        }
    }

    static func size(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }

    static func percentChange(from original: Int64, to result: Int64) -> String {
        guard original > 0 else { return "" }
        let percent = Int((Double(result - original) / Double(original) * 100).rounded())
        return percent > 0 ? "+\(percent)%" : "−\(-percent)%"
    }
}

private struct DropPipelineFileRowView: View {
    let row: DropPipelineRun.FileRow
    let plannedSteps: [DropPipelineRun.StepKind]

    var body: some View {
        HStack(spacing: DS.Space.m) {
            DropRowThumbnail(url: row.source)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 4) {
                    Text(displayName)
                        .font(DS.TypeScale.secondary.weight(.medium))
                        .foregroundStyle(Palette.label)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    if row.hasNewSecondaryFile {
                        Text("+ opt")
                            .font(DS.TypeScale.badge)
                            .foregroundStyle(Palette.secondaryLabel)
                            .padding(.horizontal, 4)
                            .padding(.vertical, 1)
                            .background(Palette.selectedFill, in: RoundedRectangle(cornerRadius: 4, style: .continuous))
                    }
                }
                Text(subtitle)
                    .font(DS.TypeScale.caption)
                    .foregroundStyle(Palette.secondaryLabel)
                    .monospacedDigit()
                    .lineLimit(1)
            }
            Spacer(minLength: DS.Space.s)
            trailingStatus
        }
        .opacity(row.status == .waiting ? 0.55 : 1)
    }

    private var displayName: String {
        if let primary = row.primaryResult, row.hasNewPrimaryFile {
            let ext = primary.url.pathExtension
            if !ext.isEmpty && ext.lowercased() != row.source.pathExtension.lowercased() {
                return row.source.deletingPathExtension().lastPathComponent + "." + ext
            }
        }
        return row.source.lastPathComponent
    }

    private var subtitle: String {
        switch row.status {
        case .waiting:
            return row.originalBytes > 0 ? "\(DropPipelineRunCard.size(row.originalBytes)) · Waiting" : "Waiting"
        case .running(let step):
            let sizePrefix = row.originalBytes > 0 ? "\(DropPipelineRunCard.size(row.originalBytes)) · " : ""
            return sizePrefix + step.workingTitle
        case .done:
            if row.originalBytes > 0 && row.displayResultBytes != row.originalBytes {
                return "\(DropPipelineRunCard.size(row.originalBytes)) → \(DropPipelineRunCard.size(row.displayResultBytes))"
            }
            return row.originalBytes > 0 ? DropPipelineRunCard.size(row.originalBytes) : "Done"
        case .keptOriginal(let reason), .skipped(let reason):
            return reason
        case .stopped:
            return "Stopped"
        case .failed(let reason):
            return reason
        }
    }

    @ViewBuilder private var trailingStatus: some View {
        switch row.status {
        case .running(let step):
            HStack(spacing: 4) {
                ProgressView().controlSize(.mini)
                Text(step.shortLabel)
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(Palette.accent)
            }
        case .waiting:
            Text("Queued")
                .font(DS.TypeScale.caption)
                .foregroundStyle(Palette.secondaryLabel)
        case .done:
            if row.originalBytes > 0 && row.displayResultBytes < row.originalBytes {
                Text(DropPipelineRunCard.percentChange(from: row.originalBytes, to: row.displayResultBytes))
                    .font(DS.TypeScale.secondary.weight(.semibold))
                    .foregroundStyle(Palette.success)
                    .monospacedDigit()
            } else {
                Image(systemName: "checkmark.circle.fill")
                    .font(.system(size: 12))
                    .foregroundStyle(Palette.success)
            }
        case .keptOriginal:
            Text(row.originalBytes > 0 ? DropPipelineRunCard.size(row.originalBytes) : "Kept")
                .font(DS.TypeScale.caption)
                .foregroundStyle(Palette.secondaryLabel)
                .monospacedDigit()
        case .skipped:
            Text("Skipped")
                .font(DS.TypeScale.caption)
                .foregroundStyle(Palette.secondaryLabel)
        case .stopped:
            EmptyView()
        case .failed:
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 12))
                .foregroundStyle(Palette.warning)
        }
    }
}

private struct DropRowThumbnail: View {
    let url: URL
    @State private var image: CGImage?

    var body: some View {
        Group {
            if let image {
                Image(decorative: image, scale: 2).resizable().aspectRatio(contentMode: .fill)
            } else {
                Image(systemName: "doc").foregroundStyle(Palette.secondaryLabel)
            }
        }
        .frame(width: 34, height: 25)
        .clipShape(.rect(cornerRadius: 5))
        .task { image = await ShelfOptimization.thumbnail(of: url) }
        .accessibilityHidden(true)
    }
}

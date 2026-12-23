//
//  StageTrayView.swift
//  Screendrop
//
//  The Stage Tray on screen: the files it holds, and one line that says what
//  Run does with them. The line opens the steps in a second card beside it.
//

import AppKit
import SwiftUI

/// The steps Run takes. They stay as they were chosen until Sukusho quits.
@MainActor
@Observable
final class StageTraySteps {
    static let shared = StageTraySteps()

    var resize: DropResizeLimit = .original
    var format: ShelfOptimization.Format = .webP
    var webPMode: DropWebPMode = .smaller
    var keepOptimizedOriginal = false
    var extractOCRText = false
    var finish: DropPipelineFinish = .saveBeside
    var saveAsPreset = false
    var presetName = ""

    var pipeline: DropPipeline {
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

    /// "≤1920 px → WebP → OCR → Save Beside".
    var summary: String {
        var parts = [resize.shortChip].compactMap(\.self)
        if pipeline.keepOptimizedOriginal { parts.append("Optimize") }
        parts.append(format == .same ? "Optimize" : format.title)
        if extractOCRText { parts.append("OCR") }
        return (parts + [finish.title]).joined(separator: " → ")
    }

    /// Goes on to a destination these files can have.
    func fit(_ files: [URL], offersCloud: Bool, offersGallery: Bool) {
        let fits = switch finish {
        case .saveBeside: StageTrayDestinations.canSaveBeside(files)
        case .replaceOriginals: !ShelfFileSave.goToSaveFolder(files)
        case .uploadNow, .shareOptions: offersCloud
        case .gallery: offersGallery
        case .saveToFolder, .copyFiles: true
        }
        if !fits { finish = StageTrayDestinations.canSaveBeside(files) ? .saveBeside : .saveToFolder(path: nil) }
    }
}

enum StageTrayDestinations {
    static func canSaveBeside(_ files: [URL]) -> Bool {
        files.isEmpty || files.contains { !ShelfFileSave.goToSaveFolder([$0]) }
    }

    static func offered(for files: [URL], offersCloud: Bool, offersGallery: Bool) -> [DropPipelineFinish] {
        var list: [DropPipelineFinish] = canSaveBeside(files) ? [.saveBeside] : []
        list.append(.saveToFolder(path: nil))
        if !ShelfFileSave.goToSaveFolder(files) { list.append(.replaceOriginals) }
        list.append(.copyFiles)
        if offersCloud { list += [.uploadNow, .shareOptions] }
        if offersGallery { list.append(.gallery) }
        return list
    }
}

struct StageTrayView: View {
    static let width: CGFloat = 376

    let onRun: (DropPipeline, Bool) -> Void
    @State private var tray = StageTray.shared
    @State private var steps = StageTraySteps.shared
    @State private var shelf = ShakeToUpload.shared

    var body: some View {
        VStack(alignment: .leading, spacing: DS.Space.l) {
            header
            if tray.entries.isEmpty { emptyPlace } else { sheet }
            footer
        }
        .padding(DS.Space.l)
        .frame(width: Self.width)
        .shelfCardGlass()
        .overlay {
            if shelf.isDragOverTray { Self.shape.strokeBorder(Palette.accent, lineWidth: 2.5).allowsHitTesting(false) }
        }
        .padding(ShakeShelfView.margin)
        .fixedSize()
    }

    private static let shape = RoundedRectangle(cornerRadius: DS.Radius.panel, style: .continuous)

    private var header: some View {
        HStack(spacing: DS.Space.m) {
            VStack(alignment: .leading, spacing: 1) {
                Text("Stage Tray")
                    .font(DS.TypeScale.headline)
                    .foregroundStyle(Palette.label)
                    .accessibilityAddTraits(.isHeader)
                Text(status)
                    .font(DS.TypeScale.label)
                    .foregroundStyle(Palette.secondaryLabel)
                    .monospacedDigit()
                    .lineLimit(1)
            }
            Spacer(minLength: 0)
            if !shelf.trayReceipts.isEmpty {
                GlassCapsuleButton(title: "Stop", height: GlassMetrics.compactHeight) { shelf.trayReceipts.forEach { $0.finish() } }
                    .help("Go on with what has arrived")
            }
            if tray.entries.isEmpty, tray.canUndo {
                GlassCapsuleButton(title: "Undo", height: GlassMetrics.compactHeight) { tray.undo() }
                    .help("Bring the files back (⌘Z)")
            } else if !tray.entries.isEmpty {
                GlassCapsuleButton(title: "Clear", height: GlassMetrics.compactHeight) { tray.clear() }
                    .help("Empty the tray. The files stay where they are. ⌘Z brings them back.")
            }
            ShelfCloseButton(help: "Close (Esc). The files stay in the tray.") { shelf.dismiss() }
        }
    }

    private var status: String {
        let total = shelf.trayReceipts.reduce(0) { $0 + $1.total }
        if total > 0 {
            let settled = shelf.trayReceipts.reduce(0) { $0 + $1.settled }
            return total == 1 ? "Receiving 1 file" : "Receiving \(min(settled + 1, total)) of \(total)"
        }
        if shelf.isDragOverTray { return "Drop to add \(Self.files(shelf.trayDragCount))" }
        guard !tray.entries.isEmpty else { return "Empty" }
        let count = Self.files(tray.entries.count)
        if !tray.missing.isEmpty { return "\(count) · \(tray.missing.count) can’t be found" }
        let bytes = tray.entries.reduce(0) { $0 + ($1.bytes ?? 0) }
        return bytes > 0 ? "\(count) · \(ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file))" : count
    }

    static func files(_ count: Int) -> String { count == 1 ? "1 file" : "\(count) files" }

    private var sheet: some View {
        let isDragOver = shelf.isDragOverTray
        let bottom = StageTraySheet.bottomBleed(count: tray.entries.count, isDragOver: isDragOver)
        return StageTraySheet(entries: tray.entries, missing: tray.missing, found: tray.found, selection: tray.selection, isDragOver: isDragOver)
            .frame(width: Self.width - 2 * DS.Space.l + 2 * StageTraySheet.bleed,
                   height: StageTraySheet.height(count: tray.entries.count, isDragOver: isDragOver) + StageTraySheet.bleed + bottom)
            .padding([.horizontal, .top], -StageTraySheet.bleed)
            .padding(.bottom, -bottom)
    }

    private var emptyPlace: some View {
        StageTraySlot(isLarge: true, isHot: shelf.isDragOverTray)
            .frame(height: 128)
    }

    private var footer: some View {
        HStack(spacing: DS.Space.m) {
            Button { shelf.toggleTraySteps() } label: {
                HStack(spacing: DS.Space.s) {
                    Image(systemName: "slider.horizontal.3").font(.system(size: 11, weight: .medium))
                    Text(steps.summary).font(.inspectorValue).lineLimit(1).truncationMode(.middle)
                    Spacer(minLength: 0)
                    Image(systemName: "chevron.down").font(.system(size: 8, weight: .bold))
                }
                .foregroundStyle(Palette.label)
                .padding(.horizontal, InspectorMetrics.fieldInset)
                .frame(height: InspectorMetrics.controlHeight)
                .background(shelf.showsTraySteps ? Palette.pressedFill : Palette.hoverFill, in: Capsule())
                .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .help(shelf.showsTraySteps ? "Hide the steps" : "Change the steps")
            .accessibilityLabel("Steps: \(steps.summary)")

            let count = tray.chosen.count
            GlassCapsuleButton(title: count == 0 ? "Run" : "Run on \(count == 1 ? "1 File" : "\(count) Files")",
                               height: InspectorMetrics.controlHeight, isProminent: true) {
                onRun(steps.pipeline, NSEvent.modifierFlags.contains(.option))
            }
            .keyboardShortcut(.return, modifiers: [])
            .disabled(count == 0)
        }
        .onChange(of: tray.chosen.map(\.path), initial: true) {
            steps.fit(tray.chosen.map(\.url), offersCloud: shelf.offersCloud, offersGallery: shelf.offersTrayGallery)
        }
    }
}

/// The steps, in a card of their own beside the tray.
struct StageTrayStepsView: View {
    static let width: CGFloat = 290

    @State private var tray = StageTray.shared
    @State private var shelf = ShakeToUpload.shared
    @Bindable private var steps = StageTraySteps.shared

    var body: some View {
        VStack(alignment: .leading, spacing: DS.Space.m) {
            label("Resize")
            DropInspectorSegments("Resize", options: DropResizeLimit.allCases, selection: $steps.resize, accessibilityTitle: \.title) {
                $0 == .original ? $0.title : String($0.rawValue)
            }

            label("Optimize & Format")
            DropInspectorSegments("Format", options: ShelfOptimization.Format.allCases, selection: $steps.format, title: \.title)
            if steps.format == .webP {
                DropInspectorSegments("WebP mode", options: DropWebPMode.allCases, selection: $steps.webPMode, title: \.title)
            }
            if steps.format != .same && steps.finish != .replaceOriginals {
                InspectorToggleRow("Also keep optimized original", isOn: $steps.keepOptimizedOriginal)
            }
            InspectorToggleRow("Extract text (OCR)", isOn: $steps.extractOCRText)

            label("Destination")
            LazyVGrid(columns: [GridItem(.flexible(), spacing: DS.Space.s), GridItem(.flexible())], spacing: DS.Space.s) {
                ForEach(StageTrayDestinations.offered(for: tray.chosen.map(\.url), offersCloud: shelf.offersCloud,
                                                      offersGallery: shelf.offersTrayGallery), id: \.self) { destination($0) }
            }
            if steps.finish == .replaceOriginals {
                Text("The originals go to the Trash.")
                    .font(DS.TypeScale.label)
                    .foregroundStyle(Palette.secondaryLabel)
            }

            InspectorToggleRow("Save as preset", isOn: $steps.saveAsPreset)
            if steps.saveAsPreset {
                TextField(steps.pipeline.derivedName, text: $steps.presetName)
                    .textFieldStyle(.plain)
                    .font(DS.TypeScale.body)
                    .padding(.horizontal, InspectorMetrics.fieldInset)
                    .inspectorField()
            }
        }
        .padding(DS.Space.l)
        .frame(width: Self.width)
        .environment(\.lightensDarkChoices, true)
        .shelfCardGlass()
        .padding(ShakeShelfView.margin)
        .fixedSize()
    }

    private func label(_ title: String) -> some View {
        Text(title)
            .font(.inspectorSectionHeader)
            .foregroundStyle(Palette.label)
            .accessibilityAddTraits(.isHeader)
    }

    private func destination(_ option: DropPipelineFinish) -> some View {
        let isChosen = steps.finish.kind == option.kind
        return Button {
            steps.finish = option
            if option == .replaceOriginals { steps.keepOptimizedOriginal = false }
        } label: {
            HStack(spacing: DS.Space.s) {
                Image(systemName: option.symbol).frame(width: 14)
                Text(option.title).lineLimit(1).minimumScaleFactor(0.8)
                Spacer(minLength: 0)
                if isChosen { Image(systemName: "checkmark").font(.system(size: 9, weight: .bold)) }
            }
            .font(.inspectorValue)
            .foregroundStyle(Palette.label)
            .padding(.horizontal, InspectorMetrics.fieldInset)
            .frame(height: InspectorMetrics.controlHeight)
            .background { if !isChosen { Capsule().fill(Palette.fill) } }
            .contentShape(Capsule())
            .chosenGlass(isChosen)
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isChosen ? .isSelected : [])
    }
}

extension View {
    /// A shelf card's glass. Behind the content, not around it: glass inside glass loses its edge, and with it a
    /// button's shape and which choice is on.
    func shelfCardGlass() -> some View {
        background { Color.clear.floatingGlass(in: RoundedRectangle(cornerRadius: DS.Radius.panel, style: .continuous)) }
    }
}

/// The × of every card on the shelf.
struct ShelfCloseButton: View {
    var help = "Dismiss (Esc)"
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: "xmark")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(Palette.secondaryLabel)
                .frame(width: 22, height: 22)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .help(help)
        .accessibilityLabel("Dismiss")
    }
}

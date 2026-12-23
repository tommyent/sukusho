//
//  ShakeShelfOptimize.swift
//  Screendrop
//
//  The shake shelf after a drop on Optimize or WebP: the files wait in a short
//  list, each with its sizes as its result lands, and are then shared,
//  uploaded, copied or saved from there (see ShakeToUpload).
//

import AppKit
import ImageIO
import SwiftUI

extension ShelfOptimization.Format {
    var title: String {
        switch self {
        case .same: "Same Format"
        case .webP: "WebP"
        case .jpeg: "JPEG"
        }
    }

    /// On the list's popup, beside the files: what will be done, so a bare "JPEG" or "WebP" there isn't
    /// read as the kind of file that was dropped.
    var actionTitle: String {
        switch self {
        case .same: "Same Format"
        case .webP: "To WebP"
        case .jpeg: "To JPEG"
        }
    }

    /// What Settings › Optimize makes of each format.
    var target: ImageOptimizationTarget {
        switch self {
        case .same: OptimizePreferences.optimize
        case .webP: OptimizePreferences.webP
        case .jpeg: OptimizePreferences.jpeg
        }
    }

    /// Shown in a file's row when converting or optimizing to this format came out larger than the original.
    var largerNote: String {
        switch self {
        case .same: "Kept original · Result was larger"
        case .webP: "Kept original · WebP was larger"
        case .jpeg: "Kept original · JPEG was larger"
        }
    }
}

struct ShakeShelfHolding: View {
    static let width = StageTrayView.width
    private static let pictureSize = CGSize(width: 82, height: 62)
    private static let rowHeight = pictureSize.height + 34

    let model: ShelfOptimization
    let offersCloud: Bool
    let workerSupportsGalleries: Bool
    let finish: (ShakeToUpload.Finish) -> Void

    private var offersGallery: Bool {
        offersCloud && !model.isWorking
            && ShakeShelfFiles.canShareGallery(model.galleryCandidates, workerSupportsGalleries: workerSupportsGalleries)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: DS.Space.ml) {
            header
            if model.rows.count == 1 {
                ShelfSingleResult(row: model.rows[0], isCurrent: model.currentIndex == 0, isWaiting: model.isWorking)
            } else {
                results
            }
            buttons
        }
        .padding(DS.Space.l)
        .frame(width: Self.width)
        .shelfCardGlass()
        .padding(DS.Space.l)
        .fixedSize()
    }

    /// Four to a row; three rows, and then half of the next picture to say there are more.
    private var results: some View {
        let rows = (model.rows.count + 3) / 4
        let gap = DS.Space.ml
        return ScrollView {
            LazyVGrid(columns: Array(repeating: GridItem(.fixed(Self.pictureSize.width), spacing: DS.Space.m), count: 4), spacing: gap) {
                ForEach(Array(model.rows.enumerated()), id: \.element.id) { index, row in
                    ShelfResultCell(row: row, isCurrent: model.currentIndex == index, isWaiting: model.isWorking, size: Self.pictureSize)
                        .frame(height: Self.rowHeight, alignment: .top)
                }
            }
        }
        .frame(height: rows > 3 ? 3 * (Self.rowHeight + gap) + Self.pictureSize.height / 2
            : CGFloat(rows) * Self.rowHeight + CGFloat(rows - 1) * gap)
        .scrollBounceBehavior(.basedOnSize)
    }

    private var header: some View {
        HStack(spacing: DS.Space.s) {
            Text(title)
                .font(DS.TypeScale.body.weight(.semibold))
                .foregroundStyle(Palette.label)
                .monospacedDigit()
                .lineLimit(1)
            Spacer(minLength: 0)
            if model.isWorking {
                Button("Stop") { model.stop() }
                    .help("Keep what's finished; the rest go on as they are")
            } else {
                Menu(model.format.actionTitle) {
                    ForEach(ShelfOptimization.Format.allCases, id: \.self) { format in
                        Toggle(format.title, isOn: Binding(get: { model.format == format },
                                                           set: { if $0, model.format != format { model.rerun(as: format) } }))
                    }
                }
                .fixedSize()
                // Not while a choice is being carried out: it is working with these results.
                .disabled(model.isFinishing)
                .help("Run the files again in another format")
            }
            Button { finish(.done) } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(Palette.secondaryLabel)
                    .frame(width: 22, height: 22)
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .disabled(model.isFinishing)
            .help("Dismiss (Esc)")
            .accessibilityLabel("Dismiss")
        }
        .controlSize(.small)
    }

    private var title: String {
        if let index = model.currentIndex {
            return "\(model.format == .same ? "Optimizing" : "Converting") \(index + 1) of \(model.rows.count)"
        }
        let files = model.rows.count == 1 ? "1 file" : "\(model.rows.count) files"
        guard model.resultBytes < model.originalBytes else { return files }
        return "\(files) · \(ShelfRow.size(model.originalBytes)) → \(ShelfRow.size(model.resultBytes))"
    }

    private var buttons: some View {
        VStack(alignment: .leading, spacing: DS.Space.s) {
            HStack(spacing: DS.Space.s) {
                // A choice is on only when it has something to work with: Save and Replace need a smaller file
                // (Save takes a received one as it is), and Copy, Share and Upload need a file Sukusho could read.
                button("Save", "square.and.arrow.down", isProminent: true) {
                    let event = NSApp.currentEvent
                    let askWhere = ShakeShelfFiles.wantsFolderPicker(eventType: event?.type, modifiers: event?.modifierFlags ?? [])
                    finish(.save(replacing: false, askWhere: askWhere))
                }
                .accessibilityAction(named: "Save to Folder…") {
                    guard !model.isWorking, !model.isFinishing, model.canSave else { return }
                    finish(.save(replacing: false, askWhere: true))
                }
                .disabled(!model.canSave)
                .help("\(model.goesToSaveFolder ? "Save beside the originals, or in your save folder where that isn’t possible" : "Save beside the originals") (⌥-click or ⇧⌘S to choose a folder)")

                Group {
                    button("Copy", "doc.on.doc") { finish(.copy) }
                    if offersCloud {
                        button("Share…", "square.and.arrow.up") { finish(.share) }
                        button("Upload Now", "icloud.and.arrow.up") { finish(.upload) }
                    }
                }
                .disabled(!model.canHandOver)
                // Set apart: at the far end where Cloud's buttons leave room, else on a row of its own.
                if !offersCloud, !model.goesToSaveFolder {
                    replaceButton.padding(.leading, DS.Space.m)
                }
            }
            if offersCloud, !model.goesToSaveFolder || offersGallery {
                HStack(spacing: DS.Space.s) {
                    if !model.goesToSaveFolder { replaceButton }
                    if offersGallery {
                        button("Gallery…", "square.grid.2x2") { finish(.gallery) }
                            .disabled(!model.canHandOver)
                    }
                }
            }
            Text(model.goesToSaveFolder ? "Save keeps the originals." : "Save keeps the originals. Replace moves them to the Trash.")
                .font(DS.TypeScale.label)
                .foregroundStyle(Palette.secondaryLabel)
        }
        .disabled(model.isWorking || model.isFinishing)
    }

    private var replaceButton: some View {
        button("Replace Originals", "arrow.left.arrow.right") { finish(.save(replacing: true)) }
            .disabled(!model.canReplace)
    }

    private func button(_ title: String, _ symbol: String, isProminent: Bool = false, action: @escaping () -> Void) -> some View {
        GlassCapsuleButton(title: title, systemImage: symbol, height: GlassMetrics.compactHeight, isProminent: isProminent,
                           fillsWidth: isProminent, action: action)
    }
}

/// While the files of a drop are still coming from the app they were dragged from.
struct ShakeShelfReceiving: View {
    let receipt: ShelfReceipt
    let onDismiss: () -> Void

    var body: some View {
        HStack(spacing: DS.Space.s) {
            ProgressView().controlSize(.small)
            Text(receipt.total == 1 ? "Receiving 1 file" : "Receiving \(min(receipt.settled + 1, receipt.total)) of \(receipt.total)")
                .font(DS.TypeScale.body.weight(.semibold))
                .foregroundStyle(Palette.label)
                .monospacedDigit()
                .lineLimit(1)
            Spacer(minLength: 0)
            if !receipt.files.isEmpty {
                Button("Stop") { receipt.finish() }
                    .help("Go on with what has arrived")
            }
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
        .controlSize(.small)
        .padding(DS.Space.l)
        .frame(width: ShakeShelfHolding.width)
        .shelfCardGlass()
        .padding(DS.Space.l)
    }
}

/// One of several files: its picture, its name and what came of it.
private struct ShelfResultCell: View {
    let row: ShelfOptimization.Row
    let isCurrent: Bool
    let isWaiting: Bool
    let size: CGSize

    var body: some View {
        VStack(spacing: 1) {
            ShelfPicture(url: row.file, size: size)
                .overlay { if isCurrent { ProgressView().controlSize(.small) } }
                .padding(.bottom, DS.Space.xxs)
            Text(row.file.lastPathComponent)
                .font(DS.TypeScale.label)
                .foregroundStyle(Palette.label)
                .lineLimit(1)
                .truncationMode(.middle)
            let result = ShelfRow(row: row, isWaiting: isWaiting)
            Text(isCurrent ? " " : result.short)
                .font(result.isNew ? DS.TypeScale.labelSemibold : DS.TypeScale.label)
                .foregroundStyle(result.isNew ? Palette.label : Palette.secondaryLabel)
                .monospacedDigit()
                .lineLimit(1)
                .minimumScaleFactor(0.85)
                .help(result.detail)
        }
        .frame(width: size.width)
        .opacity(!row.isSettled && isWaiting && !isCurrent ? 0.55 : 1)
        .accessibilityElement(children: .combine)
        .accessibilityValue(result.detail)
    }

    private var result: ShelfRow { ShelfRow(row: row, isWaiting: isWaiting) }
}

/// The only file: a large picture, and the words beside it.
private struct ShelfSingleResult: View {
    let row: ShelfOptimization.Row
    let isCurrent: Bool
    let isWaiting: Bool

    var body: some View {
        let result = ShelfRow(row: row, isWaiting: isWaiting)
        HStack(spacing: DS.Space.l) {
            ShelfPicture(url: row.file, size: CGSize(width: 172, height: 128))
            VStack(alignment: .leading, spacing: DS.Space.xs) {
                Text(row.file.lastPathComponent)
                    .font(DS.TypeScale.body.weight(.semibold))
                    .foregroundStyle(Palette.label)
                    .lineLimit(2)
                    .truncationMode(.middle)
                Text(result.detail)
                    .font(DS.TypeScale.label)
                    .foregroundStyle(Palette.secondaryLabel)
                    .monospacedDigit()
                    .fixedSize(horizontal: false, vertical: true)
                if isCurrent {
                    ProgressView().controlSize(.small)
                } else if result.isNew {
                    Text(result.short)
                        .font(.system(size: 22, weight: .semibold))
                        .foregroundStyle(Palette.success)
                        .monospacedDigit()
                }
            }
            Spacer(minLength: 0)
        }
        .accessibilityElement(children: .combine)
    }
}

/// What a file's result reads as: in a word under a small picture, and in full.
private struct ShelfRow {
    let row: ShelfOptimization.Row
    let isWaiting: Bool

    var isNew: Bool {
        row.savedTo == nil && row.largerFormat == nil && (row.result?.outcome == .optimized || row.result?.outcome == .converted)
    }

    var short: String {
        if row.savedTo != nil { return "Saved" }
        if row.largerFormat != nil { return "Kept original" }
        return switch row.result?.outcome {
        case nil: isWaiting ? "Waiting" : "Not optimized"
        case .optimized, .converted: Self.change(from: row.result?.originalByteCount ?? 0, to: row.result?.resultByteCount ?? 0)
        case .alreadyOptimized: "Already small"
        case .timedOut: "Not optimized"
        case .failed(let reason):
            // Anything that isn't a picture goes on as it is, which is no failure. A file macOS won't let
            // Sukusho open, such as one in a folder the person said no for, says so.
            reason == ImageOptimizer.unreadableReason ? "Couldn’t read" : reason == ImageOptimizer.animatedReason ? "Animated"
                : reason.contains("isn't an image") ? "Not an image" : "Not optimized"
        }
    }

    var detail: String {
        if let larger = row.largerFormat { return larger.largerNote }
        let size = row.bytes > 0 ? Self.size(row.bytes) : ""
        let note: String
        switch row.result?.outcome {
        case .optimized, .converted:
            let sizes = "\(Self.size(row.result?.originalByteCount ?? 0)) → \(Self.size(row.result?.resultByteCount ?? 0))"
            return row.savedTo == nil ? sizes : "Saved · \(sizes)"
        case nil: note = row.savedTo != nil ? "Saved" : isWaiting ? "" : "Not optimized"
        case .alreadyOptimized: note = "Already optimized"
        case .timedOut: note = "Not optimized"
        case .failed(let reason):
            note = reason == ImageOptimizer.unreadableReason ? "Couldn’t read the file"
                : reason == ImageOptimizer.animatedReason ? "Animated, not converted"
                : reason.contains("isn't an image") ? "Not an image" : "Couldn’t optimize: \(reason)"
        }
        return [size, note].filter { !$0.isEmpty }.joined(separator: " · ")
    }

    static func size(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }

    /// "−18%".
    static func change(from original: Int64, to result: Int64) -> String {
        guard original > 0 else { return "" }
        let percent = Int((Double(result - original) / Double(original) * 100).rounded())
        return percent > 0 ? "+\(percent)%" : "−\(-percent)%"
    }
}

//
//  CaptureLibraryOptimize.swift
//  Screendrop
//
//  Optimize, Convert to WebP… and Convert to JPEG… for captures. Optimize
//  replaces a capture's stored file with a smaller one holding the same
//  pixels, or for a JPEG a re-encoded one once the original is kept for
//  Revert to Original…; converting makes a new file to copy or save and
//  leaves the capture as it is.
//

import AppKit
import SwiftUI
import UniformTypeIdentifiers

@MainActor
enum CaptureOptimizer {
    enum Outcome: Sendable {
        case optimized(ImageOptimizationResult)
        case alreadyOptimized
        case failed(String)
    }

    /// Replaces a capture's stored image with a smaller file that decodes to the same pixels, or with Optimize's
    /// `target` (`OptimizePreferences.optimize`) a re-encoded JPEG, once the capture as captured is kept for Revert
    /// to Original…. The capture is left alone when its editor is open, or when it changed while the encoder ran.
    /// `whileEditing` is for an editor that has sat idle: a save that lands meanwhile changes the file's contents,
    /// which is what is checked. New captures and edits stay `.lossless`: their passes promise the same pixels.
    ///
    /// On a JPEG, Optimize's note says the quality it last tried: the same quality again does nothing. At another
    /// quality, a capture that holds the re-encode Sukusho made from its kept original starts again from that original,
    /// never from the re-encode. Anything else starts from the image it shows.
    static func optimizeInPlace(_ url: URL, effort: ImageOptimizationEffort, target: ImageOptimizationTarget = .lossless,
                                whileEditing: Bool = false) async -> Outcome {
        guard whileEditing || !CaptureLibraryOpenEditors.isEditing(url) else {
            return .failed("Close the capture's editor before optimizing it.")
        }
        guard case .smaller(let quality) = target, ImageOptimizer.format(of: url)?.conforms(to: .jpeg) == true else {
            guard !OptimizedMark.isCurrent(url) else { return .alreadyOptimized }
            guard let result = try? await ImageOptimizer.shared.optimize(url, to: target, effort: effort) else { return .failed("Optimizing was stopped.") }
            return finishInPlace(result, at: url, effort: effort, whileEditing: whileEditing)
        }
        // A lossless pass's note says nothing about re-encoding, so it doesn't stop Optimize.
        let last = OptimizedMark.reencode(of: url)
        guard last?.quality != quality else { return .alreadyOptimized }
        // Only when the note says the file shown is a re-encode of exactly what the original slot holds now. An edited
        // capture's render, a crop whose annotations were cleared, or a file put there since, came from something else.
        let kept = ScreenshotHistoryStore.originalImageURL(for: url)
        let fromOriginal = last?.source != nil && last?.source == FileIdentity(kept)?.digest
        let shown = fromOriginal ? FileIdentity(url) : nil
        guard let result = try? await ImageOptimizer.shared.optimize(fromOriginal ? kept : url, to: target, effort: effort) else {
            return .failed("Optimizing was stopped.")
        }
        return finishInPlace(result, at: url, effort: effort, whileEditing: whileEditing, reencode: (quality, last?.source), over: shown)
    }

    /// `reencode` is Optimize's JPEG quality and, when the capture already holds a re-encode, what that was made from,
    /// for its note. `shown` is the capture's contents when `result` was made from its kept original instead: it must
    /// still hold them, and only a re-encode of the original replaces it (a repack of the original would undo the saving).
    static func finishInPlace(_ result: ImageOptimizationResult, at url: URL, effort: ImageOptimizationEffort, whileEditing: Bool,
                              reencode: (quality: Int, source: String?)? = nil, over shown: FileIdentity? = nil) -> Outcome {
        defer { result.discard() }
        // Trash claims the path on this same actor before its detached move and keeps it through rollback.
        // There is no suspension between this check and installing or marking the result.
        guard !CaptureLibraryFiles.movingToTrash.contains(url.standardizedFileURL) else {
            return .failed("The capture is being moved to Trash.")
        }
        // Either outcome below replaces or marks the capture only while it still holds the contents the
        // encoder read, by their hash: a save can keep a file's size and date.
        func unchanged() -> Bool {
            guard let expected = shown ?? result.source, expected == FileIdentity(url) else { return false }
            return whileEditing || !CaptureLibraryOpenEditors.isEditing(url)
        }
        // The source of the re-encode the capture will hold: this result's when it is installed, else the earlier one's.
        func note(installing: Bool) -> OptimizedMark.Reencode? {
            reencode.map { .init(quality: $0.quality, source: installing && result.isReencoded ? result.source?.digest : $0.source) }
        }
        switch result.outcome {
        case .optimized where shown != nil && !result.isReencoded:
            guard unchanged() else { return .failed("The capture changed while it was being optimized.") }
            OptimizedMark.set(result.originalByteCount, on: url, effort: effort, reencode: note(installing: false))
            return .alreadyOptimized
        case .optimized:
            guard unchanged() else { return .failed("The capture changed while it was being optimized.") }
            do {
                // A re-encode changes the pixels, so the capture as captured is kept first, where Revert to
                // Original… finds it. A kept original is never replaced: an edited capture already has one.
                if result.isReencoded,
                   try ScreenshotHistoryStore.shared.originalImage(for: url).standardizedFileURL == url.standardizedFileURL {
                    return .failed("Only a capture in the Library keeps its original, so this one is left as it is.")
                }
                try ScreenshotEditFileTransaction.apply(replacements: [(result.url, url)])
            } catch {
                return .failed(error.localizedDescription)
            }
            OptimizedMark.set(result.originalByteCount, on: url, effort: effort, reencode: note(installing: true))
            return .optimized(result)
        case .alreadyOptimized:
            // Nothing smaller came out: remembered, so the next pass doesn't run the encoder again. Not for a
            // file saved meanwhile, which the encoder never saw.
            guard unchanged() else { return .failed("The capture changed while it was being optimized.") }
            OptimizedMark.set(result.originalByteCount, on: url, effort: effort, reencode: note(installing: false))
            return .alreadyOptimized
        case .converted, .timedOut:
            return .alreadyOptimized
        case .failed(let reason):
            return .failed(reason)
        }
    }

    /// PNG or JPEG by the file's contents, as the optimizer reads it, not by its extension: a `.jpe` is a JPEG.
    private static func isPNGOrJPEG(_ url: URL) -> Bool {
        ImageOptimizer.format(of: url).map { $0.conforms(to: .png) || $0.conforms(to: .jpeg) } ?? false
    }

    /// Settings › Optimize › Optimize before sharing to Cloud: the smaller file to upload, or nil to upload
    /// the capture as it is (switched off, not a PNG or JPEG, already optimized, or nothing smaller came out).
    static func forCloud(_ url: URL) async -> ImageOptimizationResult? {
        guard OptimizePreferences.beforeCloud, isPNGOrJPEG(url),
              !OptimizedMark.isCurrent(url),
              let result = try? await ImageOptimizer.shared.optimize(url, effort: OptimizePreferences.quietEffort) else { return nil }
        guard result.outcome == .optimized else {
            result.discard()
            return nil
        }
        return result
    }

    /// How long an open editor must go without a save before its capture is optimized under it.
    static let editingIdle: Duration = .seconds(60)
    private static var afterEditing: [URL: Task<Void, Never>] = [:]

    /// An edited capture is optimized once its editing is over, never on each save: two seconds after its
    /// editor closes, or `editingIdle` after the last save while the editor stays open. Every save and the
    /// close call this, and each call replaces the wait before it. A capture that was only opened and closed
    /// is optimized the same way, since the background pass skipped it while its editor was up.
    static func editingChanged(_ url: URL, closed: Bool) {
        let key = url.standardizedFileURL
        afterEditing[key]?.cancel()
        afterEditing[key] = nil
        guard OptimizePreferences.newCaptures, ScreenshotHistoryStore.shared.isHistoryURL(key),
              isPNGOrJPEG(key) else { return }
        afterEditing[key] = Task(priority: .utility) {
            try? await Task.sleep(for: closed ? .seconds(2) : editingIdle)
            guard !Task.isCancelled else { return }
            afterEditing[key] = nil
            if case .optimized = await optimizeInPlace(key, effort: OptimizePreferences.quietEffort, whileEditing: !closed) {
                CaptureLibraryModel.shared.refresh()
            }
        }
    }

    /// New captures waiting for their one background pass.
    private static let newCaptures = ScheduledOnce<URL, (Outcome, ImageOptimizationEffort)>()

    /// Settings › Optimize › Optimize new captures: quietly, two seconds after a screenshot reaches the
    /// Library, unless the copy that follows the capture asks for it sooner (`firstCopy`).
    static func optimizeNewCapture(_ url: URL) {
        guard OptimizePreferences.newCaptures else { return }
        newCaptures.schedule(url.standardizedFileURL, after: .seconds(2)) {
            let effort = OptimizePreferences.quietEffort
            let outcome = await optimizeInPlace(url, effort: effort)
            if case .optimized = outcome { CaptureLibraryModel.shared.refresh() }
            return (outcome, effort)
        }
    }

    typealias CopyCandidate = (file: URL, saving: String, result: ImageOptimizationResult?, source: String?, output: String?)

    /// Take this ticket before the first clipboard read. The pass can finish during that read; the ticket,
    /// unlike the file mark, can prove exactly which input produced its installed output.
    static func firstCopy(_ url: URL) -> (Data?) async -> CopyCandidate? {
        let pass = newCaptures.request(url.standardizedFileURL)
        let effort = OptimizePreferences.quietEffort
        return { copied in
            guard isPNGOrJPEG(url) else { return nil }
            var installed: CopyCandidate?
            if let (outcome, used) = await pass?(), case .optimized(let result) = outcome {
                installed = (url, ImageOptimizationResult.saving(from: result.originalByteCount, to: result.resultByteCount),
                             nil, result.source?.digest, result.output?.digest)
                if used == effort { return installed }
            }
            if OptimizedMark.isCurrent(url, effort: effort) { return installed }
            // An open editor can refuse in-place optimization. A clipboard-only file is still safe.
            guard let result = try? await ImageOptimizer.shared.optimize(url, effort: effort) else { return installed }
            guard result.outcome == .optimized else {
                result.discard()
                return installed
            }
            var source = result.source?.digest
            var before = result.originalByteCount
            // When a lower-effort pass replaced the bytes we copied, join the two verified digest pairs.
            if let installed, let intermediate = installed.output, intermediate == source, let copied,
               await Task.detached(operation: { ClipboardPasteboardReader.digest(copied) }).value == installed.source {
                source = installed.source
                before = Int64(copied.count)
            }
            return (result.url, ImageOptimizationResult.saving(from: before, to: result.resultByteCount), result,
                    source, result.output?.digest)
        }
    }
}

/// What Convert to WebP… or Convert to JPEG… works on.
struct ImageConversion: Identifiable {
    /// The initial format is already known; only subsequent choices need time to settle.
    struct PreviewTiming {
        private var started = false

        mutating func nextDelay() -> Duration {
            defer { started = true }
            return started ? .milliseconds(250) : .zero
        }
    }

    @MainActor @Observable final class Preview {
        private(set) var results: [ImageOptimizationResult] = []
        var failure: String?
        private(set) var finishedTarget: ImageOptimizationTarget?
        private var generation = 0
        private var timing = PreviewTiming()

        func discard() {
            generation += 1
            results.forEach { $0.discard() }
            results = []
            failure = nil
            finishedTarget = nil
        }

        func convert(_ files: [URL], to target: ImageOptimizationTarget, effort: ImageOptimizationEffort,
                     isSelected: () -> Bool,
                     optimize: (URL, ImageOptimizationTarget, ImageOptimizationEffort) async throws -> ImageOptimizationResult = {
                         try await ImageOptimizer.shared.optimize($0, to: $1, effort: $2)
                     }) async {
            guard !Task.isCancelled, isSelected() else { return }
            discard()
            let mine = generation
            func current() -> Bool { mine == generation && !Task.isCancelled && isSelected() }
            let delay = timing.nextDelay()
            if delay > .zero { try? await Task.sleep(for: delay) }
            var batch: [ImageOptimizationResult] = []
            defer { batch.forEach { $0.discard() } }
            for file in files {
                guard current(), let result = try? await optimize(file, target, effort) else { return }
                batch.append(result)
                guard current() else { return }
                if case .failed(let reason) = result.outcome {
                    failure = reason
                    finishedTarget = target
                    return
                }
            }
            guard current() else { return }
            results = batch
            batch = [] // the preview now owns these files
            finishedTarget = target
        }
    }

    enum Format {
        case webP, jpeg

        var title: String { self == .webP ? "WebP" : "JPEG" }
        var contentType: UTType { self == .webP ? .webP : .jpeg }
    }

    let id = UUID()
    let format: Format
    /// Each file with the name its result takes, without an extension.
    let files: [(url: URL, name: String)]
    /// "pull-request.png · 2,560 × 1,600", or "3 captures".
    let subtitle: String
}

extension CaptureLibraryModel {
    /// The Optimize group in the captures' menu. Recordings have none.
    func optimizeMenuItems() -> [LibraryMenuItem] {
        let selected = selectedItems
        guard !selected.isEmpty, !selected.contains(where: \.isVideo) else { return [] }
        return [
            LibraryMenuItem(title: "Optimize", isEnabled: !isBusy, startsGroup: true) { self.optimize(selected) },
            LibraryMenuItem(title: "Convert to WebP…", isEnabled: !isBusy) { self.pendingConversion = Self.conversion(.webP, of: selected) },
            LibraryMenuItem(title: "Convert to JPEG…", isEnabled: !isBusy) { self.pendingConversion = Self.conversion(.jpeg, of: selected) },
        ]
    }

    private static func conversion(_ format: ImageConversion.Format, of items: [CaptureLibraryItem]) -> ImageConversion {
        let subtitle = items.count == 1 ? "\(items[0].fileURL.lastPathComponent) · \(items[0].dimensions)" : "\(items.count) captures"
        return ImageConversion(format: format, files: items.map { ($0.fileURL, ($0.name as NSString).deletingPathExtension) }, subtitle: subtitle)
    }

    func optimize(_ items: [CaptureLibraryItem]) {
        run(items.count == 1 ? "Optimizing…" : "Optimizing \(items.count) captures…") {
            var before: Int64 = 0, after: Int64 = 0, optimized = 0, failures: [String] = []
            for item in items {
                switch await CaptureOptimizer.optimizeInPlace(item.fileURL, effort: OptimizePreferences.effort,
                                                              target: OptimizePreferences.optimize) {
                case .optimized(let result):
                    optimized += 1
                    before += result.originalByteCount
                    after += result.resultByteCount
                case .alreadyOptimized:
                    break
                case .failed(let reason):
                    failures.append(reason)
                }
            }
            self.refresh()
            if let reason = failures.first, items.count == 1 {
                self.errorMessage = "The capture couldn't be optimized. \(reason)"
                return
            }
            let sizes = "\(ByteCountFormatter.string(fromByteCount: before, countStyle: .file)) → "
                + "\(ByteCountFormatter.string(fromByteCount: after, countStyle: .file)) · \(ImageOptimizationResult.saving(from: before, to: after))"
            var message = optimized == 0 ? "Already Optimized"
                : items.count == 1 ? "Optimized · \(sizes)" : "Optimized \(optimized) of \(items.count) · \(sizes)"
            if !failures.isEmpty { message += " · \(failures.count) couldn't be optimized" }
            self.actionFeedback.show(message)
        }
    }
}

/// The small sheet behind Convert to WebP… and Convert to JPEG…: one choice, the size it gives, then Copy File or Save….
struct ImageConversionSheet: View {
    let conversion: ImageConversion
    /// Says what happened, in the window that showed the sheet.
    let done: (String) -> Void

    @Environment(\.dismiss) private var dismiss
    @AppStorage(OptimizePreferences.webPLosslessKey) private var webPLossless = true
    @AppStorage(OptimizePreferences.webPQualityKey) private var webPQuality = OptimizePreferences.defaultQuality
    @AppStorage(OptimizePreferences.jpegQualityKey) private var jpegQuality = OptimizePreferences.defaultQuality
    @State private var preview = ImageConversion.Preview()
    private var results: [ImageOptimizationResult] { preview.results }
    private var isWorking: Bool { preview.finishedTarget != target }
    private var failure: String? { isWorking ? nil : preview.failure }

    private var isWebP: Bool { conversion.format == .webP }
    private var target: ImageOptimizationTarget {
        isWebP ? OptimizePreferences.webP(lossless: webPLossless, quality: Int(webPQuality)) : .jpeg(quality: Int(jpegQuality))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: DS.Space.l) {
            VStack(alignment: .leading, spacing: DS.Space.xxs) {
                Text("Convert to \(conversion.format.title)").font(DS.TypeScale.title)
                Text(conversion.subtitle).font(DS.TypeScale.secondary).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
            }
            Form {
                if isWebP {
                    Picker("Quality", selection: $webPLossless) {
                        Text("Lossless").tag(true)
                        Text("Smaller").tag(false)
                    }
                    .pickerStyle(.segmented)
                    // Shown with Lossless too: a photo converts at it.
                    OptimizeQualitySlider(title: "WebP quality", quality: $webPQuality)
                } else {
                    OptimizeQualitySlider(title: "JPEG quality", quality: $jpegQuality)
                }
            }
            .formStyle(.columns)
            Text(isWebP ? (webPLossless ? "Keeps a PNG's pixels and transparency, in 8-bit color. A photo converts at WebP quality." : "Smaller, with some detail lost.")
                        : "Smaller, with some detail lost. Transparent areas become white.")
                .font(.caption)
                .foregroundStyle(.secondary)
            result
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button(results.count > 1 ? "Copy Files" : "Copy File") { copyFiles() }
                    .disabled(isWorking || failure != nil)
                Button("Save…") { save() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(isWorking || failure != nil)
            }
        }
        .padding(DS.Space.xl)
        .frame(width: 400)
        .task(id: target) { [requested = target] in
            await preview.convert(conversion.files.map(\.url), to: requested, effort: OptimizePreferences.effort,
                                  isSelected: { requested == target })
        }
        .onDisappear { preview.discard() }
    }

    private var result: some View {
        HStack(spacing: DS.Space.ml) {
            if let failure {
                Label(failure, systemImage: "exclamationmark.triangle").foregroundStyle(.secondary)
            } else if isWorking {
                ProgressView().controlSize(.small)
                Text("Working out the size…").foregroundStyle(.secondary)
            } else {
                let before = results.reduce(0) { $0 + $1.originalByteCount }
                let after = results.reduce(0) { $0 + $1.resultByteCount }
                Text(ByteCountFormatter.string(fromByteCount: after, countStyle: .file)).font(DS.TypeScale.title).monospacedDigit()
                Text("from \(ByteCountFormatter.string(fromByteCount: before, countStyle: .file))").foregroundStyle(.secondary)
                Spacer(minLength: 0)
                if after < before {
                    Text(ImageOptimizationResult.saving(from: before, to: after)).fontWeight(.semibold).foregroundStyle(Palette.success)
                } else {
                    Text("Larger than the original").foregroundStyle(.secondary)
                }
            }
            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity, minHeight: 28, alignment: .leading)
        .padding(.horizontal, DS.Space.l)
        .padding(.vertical, DS.Space.m)
        .background(Palette.selectedFill, in: RoundedRectangle(cornerRadius: DS.Radius.l, style: .continuous))
    }

    /// The results under the names their captures have, in a folder of their own, so a pasted or saved file is well named.
    private func named() throws -> [URL] {
        let folder = FileManager.default.temporaryDirectory.appending(path: "SukushoConverted-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return try zip(results, conversion.files).map { result, file in
            try CaptureLibraryFiles.export(result.url, name: file.name, to: folder)
        }
    }

    private func copyFiles() {
        guard !isWorking, failure == nil else { return }
        do {
            let files = try named()
            defer { files.first.map { try? FileManager.default.removeItem(at: $0.deletingLastPathComponent()) } }
            try VideoFileActions.copyFilesToClipboard(from: files)
            done(files.count == 1 ? "\(conversion.format.title) File Copied" : "\(files.count) \(conversion.format.title) Files Copied")
            dismiss()
        } catch {
            preview.failure = error.localizedDescription
        }
    }

    private func save() {
        guard !isWorking, failure == nil else { return }
        do {
            let files = try named()
            defer { files.first.map { try? FileManager.default.removeItem(at: $0.deletingLastPathComponent()) } }
            var saved: [URL] = []
            if files.count == 1 {
                let panel = NSSavePanel()
                panel.allowedContentTypes = [conversion.format.contentType]
                panel.nameFieldStringValue = files[0].lastPathComponent
                panel.directoryURL = ScreendropPreferences.exportDirectory
                guard panel.runModal() == .OK, let destination = panel.url else { return }
                // The panel has already asked about replacing a file of that name. The new file is staged beside
                // it and swapped in whole, and the old one comes back if that fails: it is never deleted first.
                try ScreenshotEditFileTransaction.apply(replacements: [(files[0], destination)])
                saved = [destination]
            } else {
                let panel = NSOpenPanel()
                panel.canChooseDirectories = true
                panel.canChooseFiles = false
                panel.canCreateDirectories = true
                panel.prompt = "Save Here"
                panel.directoryURL = ScreendropPreferences.exportDirectory
                guard panel.runModal() == .OK, let folder = panel.url else { return }
                saved = try files.map { try CaptureLibraryFiles.export($0, name: $0.deletingPathExtension().lastPathComponent, to: folder) }
            }
            NSWorkspace.shared.activateFileViewerSelecting(saved)
            done(saved.count == 1 ? "Saved \(saved[0].lastPathComponent)" : "Saved \(saved.count) \(conversion.format.title) Files")
            dismiss()
        } catch {
            preview.failure = error.localizedDescription
        }
    }
}

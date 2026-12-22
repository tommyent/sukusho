//
//  DropPipelineRunner.swift
//  Screendrop
//
//  Executes a `DropPipeline` across one or more dropped files in order:
//  optional resize -> optimize / convert (with optional dual-output "Optimize + WebP")
//  -> optional OCR -> finish (save beside, save to folder, replace originals, copy,
//  upload now, share options, or gallery).
//
//  Preserves every existing shelf safety rule:
//  - No file reads on the main actor.
//  - Keep the original whenever the encoded result is larger (`ShelfOptimization.isLarger`).
//  - Replace originals only when strictly smaller, with originals moved to Trash via `ShelfFileSave`.
//  - Option-drop (`⌥`) flips between instant upload and Share Options.
//

import CoreGraphics
import Foundation
import ImageIO
import Observation
import UniformTypeIdentifiers

/// Dependency bundle for running a `DropPipeline` so hostless unit tests can exercise step ordering,
/// progress, Stop, larger-file guards, dual output, and replace-only-when-smaller without live encoders or Cloud.
nonisolated struct DropPipelineExecutor: Sendable {
    nonisolated struct ResizedImage: Sendable {
        let image: CGImage
        let originalBytes: Int64
        let sourceIdentity: FileIdentity
        let sourceType: UTType?
    }

    var defaultWebPLossless: @Sendable () -> Bool
    var webPQuality: @Sendable () -> Int
    var jpegQuality: @Sendable () -> Int
    var effort: @Sendable () -> ImageOptimizationEffort
    var defaultExportFolder: @Sendable () -> URL
    var resizeImage: @Sendable (URL, CGFloat) async -> ResizedImage?
    var hasTransparency: @Sendable (URL) async -> Bool = DropPipelineExecutor.defaultHasTransparency
    var optimizeFile: @Sendable (URL, ImageOptimizationTarget, ImageOptimizationEffort) async throws -> ImageOptimizationResult
    var optimizeImage: @Sendable (CGImage, String, ImageOptimizationTarget, ImageOptimizationEffort) async throws -> ImageOptimizationResult?
    var recognizeText: @Sendable (URL) async -> String?
    var saveFile: @Sendable (URL, URL, FileIdentity?, FileIdentity?, Bool, URL?) -> ShelfFileSave.Outcome
    var copyFiles: @Sendable ([URL]) throws -> Void
    var copyText: @Sendable (String) -> Void
    var uploadFiles: @Sendable ([URL], Bool, String?) async -> (copied: Int, failed: Bool)
    var canShareGallery: @Sendable ([URL]) -> Bool

    /// Default off-main-actor image resizer using Sukusho's `ScreenshotImageLoader` + `PixelBuffer.resized`.
    /// Returns `nil` when the image already fits within `maxPixelSize` so the untouched original file goes
    /// straight to the file optimizer (keeping EXIF, animation frames, and lossless repacking intact).
    static func defaultResize(url: URL, maxPixelSize: CGFloat) async -> ResizedImage? {
        await Task.detached(priority: .utility) {
            guard let sourceIdentity = FileIdentity(url),
                  let imageSource = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
            let sourceType = (CGImageSourceGetType(imageSource) as String?).flatMap { UTType($0) }
            guard let upright = ScreenshotImageLoader.uprightImage(at: url),
                  CGFloat(max(upright.width, upright.height)) > maxPixelSize,
                  let pixels = PixelBuffer(image: upright),
                  let resized = pixels.resized(maxPixelSize: maxPixelSize) else { return nil }
            return ResizedImage(
                image: resized,
                originalBytes: sourceIdentity.byteCount,
                sourceIdentity: sourceIdentity,
                sourceType: sourceType
            )
        }.value
    }

    /// True when the image at `url` contains any non-opaque pixel (alpha < 255).
    /// Checks header metadata and `CGImageAlphaInfo` first, then scans an 8-bit alpha-only
    /// plane off the main actor so opaque 32-bit RGBA PNGs (like fullscreen macOS screenshots)
    /// are not falsely skipped while window-shadow and transparent PNGs are detected accurately.
    static func defaultHasTransparency(url: URL) async -> Bool {
        await Task.detached(priority: .utility) {
            guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return false }
            if let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
               let hasAlphaProp = props[kCGImagePropertyHasAlpha] as? Bool,
               !hasAlphaProp {
                return false
            }
            guard let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else { return false }
            let opaqueInfos: [CGImageAlphaInfo] = [.none, .noneSkipFirst, .noneSkipLast]
            if opaqueInfos.contains(image.alphaInfo) {
                return false
            }
            let width = image.width
            let height = image.height
            guard width > 0, height > 0, width * height <= 100_000_000 else { return true }
            let byteCount = width * height * 4
            var rgba = [UInt8](repeating: 0, count: byteCount)
            let drawn = rgba.withUnsafeMutableBytes { raw -> Bool in
                guard let base = raw.baseAddress,
                      let ctx = CGContext(
                        data: base,
                        width: width,
                        height: height,
                        bitsPerComponent: 8,
                        bytesPerRow: width * 4,
                        space: CGColorSpaceCreateDeviceRGB(),
                        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
                      ) else { return false }
                ctx.setBlendMode(.copy)
                ctx.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
                return true
            }
            guard drawn else { return true }
            for index in stride(from: 3, to: byteCount, by: 4) {
                if rgba[index] < 255 { return true }
            }
            return false
        }.value
    }
}

@MainActor
@Observable
final class DropPipelineRun: Identifiable {
    let id = UUID()

    nonisolated enum StepKind: String, Sendable, Equatable {
        case resize
        case optimize
        case convertWebP
        case convertJPEG
        case ocr
        case finish

        var shortLabel: String {
            switch self {
            case .resize: "Resize"
            case .optimize: "Opt"
            case .convertWebP: "WebP"
            case .convertJPEG: "JPEG"
            case .ocr: "OCR"
            case .finish: "Finish"
            }
        }

        var workingTitle: String {
            switch self {
            case .resize: "Resizing…"
            case .optimize: "Optimizing…"
            case .convertWebP: "Converting to WebP…"
            case .convertJPEG: "Converting to JPEG…"
            case .ocr: "Reading text…"
            case .finish: "Finishing…"
            }
        }
    }

    nonisolated enum RowStatus: Equatable, Sendable {
        case waiting
        case running(StepKind)
        case done
        case keptOriginal(String)
        case skipped(String)
        case stopped
        case failed(String)

        var isSettled: Bool {
            switch self {
            case .waiting, .running: false
            case .done, .keptOriginal, .skipped, .stopped, .failed: true
            }
        }

        var isSkipped: Bool {
            if case .skipped = self { return true }
            return false
        }
    }

    nonisolated struct FileRow: Identifiable, Sendable {
        let id = UUID()
        let source: URL
        var sourceIdentity: FileIdentity?
        var originalBytes: Int64 = 0
        var activeStep: StepKind?
        var completedSteps: [StepKind] = []
        /// Primary encoded output (e.g. WebP, JPEG, or same-format optimized file).
        var primaryResult: ImageOptimizationResult?
        /// Secondary same-format optimized output when `keepOptimizedOriginal` is active ("Optimize + WebP").
        var secondaryResult: ImageOptimizationResult?
        var largerFormat: ShelfOptimization.Format?
        var skippedForTransparency = false
        var extractedText: String?
        var savedURLs: [URL] = []
        var status: RowStatus = .waiting

        var isUnreadable: Bool {
            primaryResult?.outcome == .failed(ImageOptimizer.unreadableReason)
        }

        var hasNewPrimaryFile: Bool {
            guard !status.isSkipped, let primaryResult else { return false }
            return ShelfOptimization.Row.canSave(outcome: primaryResult.outcome)
        }

        var isPrimaryStrictlySmaller: Bool {
            guard let primaryResult else { return false }
            return ShelfOptimization.Row.canReplace(
                outcome: primaryResult.outcome,
                originalBytes: originalBytes > 0 ? originalBytes : primaryResult.originalByteCount,
                resultBytes: primaryResult.resultByteCount
            )
        }

        var hasNewSecondaryFile: Bool {
            guard !status.isSkipped, let secondaryResult else { return false }
            return ShelfOptimization.Row.canSave(outcome: secondaryResult.outcome)
        }

        var displayResultBytes: Int64 {
            if let primaryResult, hasNewPrimaryFile {
                return primaryResult.resultByteCount
            }
            return originalBytes
        }

        func checkedHandover(includingSecondary: Bool) -> (files: [URL], skipReason: String?) {
            guard !status.isSkipped else { return ([], nil) }
            guard let original = sourceIdentity else {
                return ([], isUnreadable ? nil : "Couldn’t verify the original")
            }
            let encodedSources = [primaryResult?.source, secondaryResult?.source].compactMap { $0 }
            guard original == FileIdentity(source), encodedSources.allSatisfy({ $0 == original }) else {
                return ([], "Changed while processing")
            }

            var files: [URL] = []
            if !isUnreadable {
                if let primaryResult, hasNewPrimaryFile, primaryResult.source == original {
                    files.append(primaryResult.url)
                } else {
                    files.append(source)
                }
            }
            if includingSecondary, let secondaryResult, hasNewSecondaryFile, secondaryResult.source == original {
                files.append(secondaryResult.url)
            }
            return (files, nil)
        }
    }

    nonisolated struct Summary: Equatable, Sendable {
        let title: String
        let detail: String
        let isFailure: Bool
        let savedURLs: [URL]
        let copiedLinkCount: Int
        let copiedFilesCount: Int
        let extractedTextCount: Int
        let recoveryURLs: [URL]
    }

    enum Phase: Equatable {
        case running
        case finishing
        case needsShareOptions(files: [URL], gallery: Bool)
        case completed(Summary)
        case stopped(Summary)

        var isActive: Bool {
            switch self {
            case .running, .finishing: true
            case .needsShareOptions, .completed, .stopped: false
            }
        }
    }

    let pipeline: DropPipeline
    let optionOverridesShare: Bool
    let plannedSteps: [StepKind]

    private(set) var subtitle: String
    private(set) var rows: [FileRow]
    private(set) var phase: Phase = .running
    private(set) var currentIndex: Int?

    /// Told as Replace Originals puts a new file in an original's place.
    @ObservationIgnored var onReplace: ((_ original: URL, _ new: URL) -> Void)?
    @ObservationIgnored private let executor: DropPipelineExecutor
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var retainedForUpload = false
    @ObservationIgnored private var savedOutcomes: [ShelfFileSave.Outcome] = []

    init(
        files: [URL],
        pipeline: DropPipeline,
        optionOverridesShare: Bool = false,
        executor: DropPipelineExecutor
    ) {
        let clean = pipeline.normalized()
        self.pipeline = clean
        self.optionOverridesShare = optionOverridesShare
        self.executor = executor
        self.plannedSteps = Self.steps(for: clean)
        self.subtitle = clean.name
        self.rows = files.map { FileRow(source: $0) }
    }

    static func steps(for pipeline: DropPipeline) -> [StepKind] {
        var list: [StepKind] = []
        if pipeline.resize != .original { list.append(.resize) }
        switch pipeline.format {
        case .same:
            list.append(.optimize)
        case .webP:
            if pipeline.allowsDualOutput && pipeline.keepOptimizedOriginal { list.append(.optimize) }
            list.append(.convertWebP)
        case .jpeg:
            if pipeline.allowsDualOutput && pipeline.keepOptimizedOriginal { list.append(.optimize) }
            list.append(.convertJPEG)
        }
        if pipeline.extractOCRText { list.append(.ocr) }
        list.append(.finish)
        return list
    }

    var totalOriginalBytes: Int64 {
        rows.reduce(0) { $0 + $1.originalBytes }
    }

    var totalResultBytes: Int64 {
        rows.reduce(0) { $0 + $1.displayResultBytes }
    }

    /// Overall 0...1 progress for progress bars and the menu bar icon ring.
    var fraction: Double {
        guard !rows.isEmpty else { return phase.isActive ? 0 : 1 }
        switch phase {
        case .completed, .stopped:
            return 1
        case .needsShareOptions:
            return 0.92
        case .finishing:
            return 0.94
        case .running:
            let perFileSteps = max(1, plannedSteps.filter { $0 != .finish }.count)
            let progressSum = rows.reduce(0.0) { acc, row in
                if row.status.isSettled { return acc + 1.0 }
                let doneCount = Double(row.completedSteps.count)
                let runningBonus = row.activeStep != nil ? 0.35 : 0.0
                return acc + min(0.95, (doneCount + runningBonus) / Double(perFileSteps))
            }
            return min(0.92, progressSum / Double(rows.count))
        }
    }

    var summary: Summary? {
        switch phase {
        case .completed(let s), .stopped(let s): s
        case .running, .finishing, .needsShareOptions: nil
        }
    }

    /// Starts executing the pipeline across `rows`.
    func start() {
        guard task == nil else { return }
        phase = .running
        task = Task { [weak self] in
            await self?.execute()
        }
    }

    /// Stops any in-flight work; already finished files keep their saved results.
    /// Ignored once the run has entered `.finishing` or already settled so a late tap never
    /// clobbers a running finish or drops Trash-failure recovery URLs.
    func stop() {
        switch phase {
        case .running, .needsShareOptions:
            break
        case .finishing, .completed, .stopped:
            return
        }
        task?.cancel()
        task = nil
        currentIndex = nil
        for index in rows.indices {
            if !rows[index].status.isSettled {
                rows[index].activeStep = nil
                rows[index].status = .stopped
            }
        }
        let texts = rows.compactMap { row -> String? in
            guard row.status.isSettled, row.status != .stopped, let t = row.extractedText, !t.isEmpty else { return nil }
            return t
        }
        if !texts.isEmpty && pipeline.finish != .copyFiles {
            executor.copyText(texts.joined(separator: "\n\n"))
        }
        phase = .stopped(makeStoppedSummary())
    }

    private func makeStoppedSummary() -> Summary {
        let finishedCount = rows.count { row in
            switch row.status {
            case .done, .keptOriginal: true
            case .waiting, .running, .skipped, .stopped, .failed: false
            }
        }
        let savedURLs = rows.flatMap(\.savedURLs)
        let recoveryURLs = ShelfFileSave.summary(
            of: savedOutcomes,
            replacing: replacesOriginals,
            folder: saveFolder
        ).recoveryURLs
        let detail: String
        if finishedCount == 0 && savedURLs.isEmpty {
            detail = "No files finished."
        } else if !savedURLs.isEmpty {
            let savedLabel = savedURLs.count == 1 ? "1 saved" : "\(savedURLs.count) saved"
            detail = "\(finishedCount) of \(rows.count) finished · \(savedLabel)."
        } else {
            detail = "\(finishedCount) of \(rows.count) finished."
        }
        return Summary(
            title: "Stopped",
            detail: detail,
            isFailure: false,
            savedURLs: savedURLs,
            copiedLinkCount: 0,
            copiedFilesCount: 0,
            extractedTextCount: rows.count { $0.extractedText?.isEmpty == false },
            recoveryURLs: recoveryURLs
        )
    }

    /// Continues a paused Cloud Share Options / Gallery run once the user confirms Share Options.
    func resumeShare(files: [URL], gallery: Bool, uploadAction: @escaping @Sendable ([URL], Bool) async -> (copied: Int, failed: Bool)) {
        guard case .needsShareOptions = phase else { return }
        phase = .finishing
        task = Task { [weak self] in
            guard let self else { return }
            defer { task = nil }
            let approvedFiles = Set(files)
            let files = await handoverFiles().filter { approvedFiles.contains($0) }
            guard !Task.isCancelled,
                  canHandOverToCloud(files, gallery: gallery, extractedTextCount: extractedTextCount) else { return }
            retainedForUpload = true
            let outcome = await uploadAction(files, gallery)
            guard !Task.isCancelled else { return }
            for index in rows.indices where !rows[index].status.isSkipped
                && (rows[index].status == .done || rows[index].largerFormat != nil) {
                if !rows[index].completedSteps.contains(.finish) {
                    rows[index].completedSteps.append(.finish)
                }
            }
            let summary = Summary(
                title: outcome.copied > 0
                    ? (gallery ? "Gallery Link Copied" : (outcome.copied == 1 ? "Link Copied" : "\(outcome.copied) Links Copied"))
                    : "Couldn’t Upload",
                detail: outcome.copied > 0
                    ? (gallery ? "Shared \(files.count) images as one gallery" : (outcome.failed ? "Some files failed to upload" : "Uploaded to Cloud · Links copied"))
                    : "Upload did not complete.",
                isFailure: outcome.copied == 0,
                savedURLs: rows.flatMap(\.savedURLs),
                copiedLinkCount: outcome.copied,
                copiedFilesCount: 0,
                extractedTextCount: extractedTextCount,
                recoveryURLs: []
            )
            phase = .completed(summary)
        }
    }

    func filesForResultCopy() async -> (files: [URL], omittedSourceCount: Int) {
        if let files = summary?.savedURLs, !files.isEmpty { return (files, 0) }
        let handovers = await checkedHandovers(includingSecondary: false)
        guard !Task.isCancelled else { return ([], 0) }
        return (handovers.flatMap { $0.files }, handovers.count { $0.skipReason != nil })
    }

    /// Deletes owned temporary encoder directories, and the files the shelf received for this run, unless handed off
    /// to a background upload. `files`: what another run is about to take, as Run Again does.
    func discard(force: Bool = false, keeping files: [URL] = []) {
        guard force || !retainedForUpload else { return }
        for row in rows {
            row.primaryResult?.discard()
            row.secondaryResult?.discard()
        }
        if Set(files).isDisjoint(with: rows.map(\.source)) { ShelfReceivedFiles.discard(rows.map(\.source)) }
    }

    // MARK: - Execution

    private func execute() async {
        // Record the files before any step can suspend or another row starts processing.
        let urls = rows.map(\.source)
        let inputs = await Task.detached(priority: .utility) {
            urls.map { url in
                let identity = FileIdentity(url)
                let bytes = identity?.byteCount
                    ?? (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.int64Value
                    ?? 0
                return (identity, bytes)
            }
        }.value
        guard !Task.isCancelled else { return }
        for (idx, (identity, bytes)) in inputs.enumerated() where idx < rows.count {
            rows[idx].sourceIdentity = identity
            rows[idx].originalBytes = bytes
        }

        let effort = executor.effort()
        let defaultLossless = executor.defaultWebPLossless()
        let webPQuality = executor.webPQuality()
        let jpegQuality = executor.jpegQuality()
        let chips = pipeline.stepChips(
            defaultWebPLossless: defaultLossless,
            webPQuality: webPQuality,
            jpegQuality: jpegQuality
        )
        subtitle = pipeline.name + " · " + chips.joined(separator: " → ")
        let primaryTarget = pipeline.primaryTarget(
            defaultWebPLossless: defaultLossless,
            webPQuality: webPQuality,
            jpegQuality: jpegQuality
        )
        let secondaryTarget = pipeline.secondaryTarget(jpegQuality: jpegQuality)

        for index in rows.indices {
            guard !Task.isCancelled else { return }
            currentIndex = index
            await processFile(
                at: index,
                primaryTarget: primaryTarget,
                secondaryTarget: secondaryTarget,
                effort: effort,
                defaultWebPLossless: defaultLossless,
                webPQuality: webPQuality,
                jpegQuality: jpegQuality
            )
        }
        guard !Task.isCancelled else { return }
        currentIndex = nil
        await finishBatch()
        task = nil
    }

    private func processFile(
        at index: Int,
        primaryTarget: ImageOptimizationTarget,
        secondaryTarget: ImageOptimizationTarget?,
        effort: ImageOptimizationEffort,
        defaultWebPLossless: Bool,
        webPQuality: Int,
        jpegQuality: Int
    ) async {
        let source = rows[index].source
        var resizedPayload: DropPipelineExecutor.ResizedImage?

        // Safety guard (e.g. built-in Convert to JPEG): leave images with transparency untouched
        // instead of flattening them onto white.
        if pipeline.skipTransparentImages && pipeline.format == .jpeg {
            let transparent = await executor.hasTransparency(source)
            guard !Task.isCancelled else { return }
            if transparent {
                rows[index].skippedForTransparency = true
                rows[index].status = .keptOriginal("Skipped · Has transparency")
                rows[index].activeStep = nil
                if isSaveFinish, ShelfReceivedFiles.contains(source) { await saveRow(at: index, settledStatus: rows[index].status) }
                return
            }
        }

        // Step 1: Optional Resize
        if let maxEdge = pipeline.resize.maxPixelSize {
            rows[index].activeStep = .resize
            rows[index].status = .running(.resize)
            resizedPayload = await executor.resizeImage(source, maxEdge)
            guard !Task.isCancelled else { return }
            if let resizedPayload, resizedPayload.originalBytes > 0 {
                rows[index].originalBytes = resizedPayload.originalBytes
            }
            rows[index].completedSteps.append(.resize)
        }

        // Step 2: Optional secondary same-format Optimize pass (for "Optimize + WebP" keep-both mode)
        if let secondaryTarget {
            rows[index].activeStep = .optimize
            rows[index].status = .running(.optimize)
            let secondary = await runEncode(
                source: source,
                resized: resizedPayload,
                target: secondaryTarget,
                effort: effort,
                format: .same,
                defaultWebPLossless: defaultWebPLossless,
                webPQuality: webPQuality,
                jpegQuality: jpegQuality
            )
            guard !Task.isCancelled else { return }
            if let secondary {
                if secondary.originalByteCount > 0 && rows[index].originalBytes == 0 {
                    rows[index].originalBytes = secondary.originalByteCount
                }
                if !Self.isStrictlyLarger(secondary, originalBytes: rows[index].originalBytes) {
                    rows[index].secondaryResult = secondary
                } else {
                    secondary.discard()
                }
            }
            rows[index].completedSteps.append(.optimize)
        }

        // Step 3: Primary Optimize / Convert pass
        let primaryStep: StepKind = switch pipeline.format {
        case .same: .optimize
        case .webP: .convertWebP
        case .jpeg: .convertJPEG
        }
        rows[index].activeStep = primaryStep
        rows[index].status = .running(primaryStep)

        let primary = await runEncode(
            source: source,
            resized: resizedPayload,
            target: primaryTarget,
            effort: effort,
            format: pipeline.format,
            defaultWebPLossless: defaultWebPLossless,
            webPQuality: webPQuality,
            jpegQuality: jpegQuality
        )
        guard !Task.isCancelled else { return }

        let finalStatus: RowStatus
        if let primary {
            if primary.originalByteCount > 0 && rows[index].originalBytes == 0 {
                rows[index].originalBytes = primary.originalByteCount
            }
            let baseline = rows[index].originalBytes > 0 ? rows[index].originalBytes : primary.originalByteCount
            if Self.isStrictlyLarger(primary, originalBytes: baseline) {
                primary.discard()
                rows[index].largerFormat = pipeline.format
                finalStatus = .keptOriginal(Self.largerNote(for: pipeline.format))
            } else {
                rows[index].primaryResult = primary
                switch primary.outcome {
                case .optimized, .converted:
                    finalStatus = .done
                case .alreadyOptimized:
                    finalStatus = .keptOriginal("Already optimized")
                case .timedOut:
                    finalStatus = .keptOriginal("Timed out · Kept original")
                case .failed(let reason):
                    finalStatus = .failed(reason)
                }
            }
        } else {
            finalStatus = .failed("Couldn’t encode the file.")
        }
        rows[index].completedSteps.append(primaryStep)

        // Step 4: Optional Vision OCR
        if pipeline.extractOCRText && !rows[index].isUnreadable {
            rows[index].activeStep = .ocr
            rows[index].status = .running(.ocr)
            let text = await executor.recognizeText(source)
            guard !Task.isCancelled else { return }
            rows[index].extractedText = text?.trimmingCharacters(in: .whitespacesAndNewlines)
            rows[index].completedSteps.append(.ocr)
        }

        // Step 5 (save finishes): Save each file as soon as it finishes so pressing Stop mid-batch
        // preserves every completed file on disk (and keeps its saved URLs and any recovery alerts).
        if isSaveFinish {
            guard !Task.isCancelled else { return }
            rows[index].activeStep = .finish
            rows[index].status = .running(.finish)
            await saveRow(at: index, settledStatus: finalStatus)
            guard !Task.isCancelled else { return }
            rows[index].activeStep = nil
            return
        }

        rows[index].status = finalStatus
        rows[index].activeStep = nil
    }

    private var isSaveFinish: Bool {
        switch pipeline.finish {
        case .saveBeside, .saveToFolder, .replaceOriginals: true
        case .copyFiles, .uploadNow, .shareOptions, .gallery: false
        }
    }

    private var goesToSaveFolder: Bool { ShelfFileSave.goToSaveFolder(rows.map(\.source)) }

    private var replacesOriginals: Bool { pipeline.finish == .replaceOriginals && !goesToSaveFolder }

    private func saveFolder(for file: URL) -> URL? {
        let folder = executor.defaultExportFolder()
        return ShelfFileSave.folder(for: file, chosen: pipeline.finish.resolvedFolder(defaultFolder: folder), saveFolder: folder)
    }

    /// The folder a summary names; nil when every file is saved beside its original, or in its place.
    private var saveFolder: URL? { rows.lazy.compactMap { self.saveFolder(for: $0.source) }.first }

    private func saveRow(at index: Int, settledStatus: RowStatus) async {
        let replacing = replacesOriginals
        let saveFile = executor.saveFile
        let row = rows[index]
        let destinationFolder = saveFolder(for: row.source)

        let outcomes: [ShelfFileSave.Outcome] = await Task.detached(priority: .utility) {
            if let destinationFolder {
                if let refusal = ShelfFileSave.photosLibraryRefusal(destinationFolder) { return [.failed(refusal)] }
                do {
                    try FileManager.default.createDirectory(at: destinationFolder, withIntermediateDirectories: true)
                } catch {
                    return [ShelfFileSave.Outcome.failed(error.localizedDescription)]
                }
            }
            var collected: [ShelfFileSave.Outcome] = []
            if replacing {
                // Safety rule: Replace ONLY when strictly smaller, with original moved to Trash.
                if row.isPrimaryStrictlySmaller, let result = row.primaryResult {
                    collected.append(saveFile(result.url, row.source, result.source, result.output, true, nil))
                }
            } else {
                if row.hasNewSecondaryFile, let secondary = row.secondaryResult {
                    collected.append(saveFile(secondary.url, row.source, secondary.source, secondary.output, false, destinationFolder))
                }
                if row.hasNewPrimaryFile, let primary = row.primaryResult {
                    collected.append(saveFile(primary.url, row.source, primary.source, primary.output, false, destinationFolder))
                }
                // No new file was made of a received one, whose copy goes with the run: it is saved as it is.
                if collected.isEmpty, !row.isUnreadable, ShelfReceivedFiles.contains(row.source) {
                    let identity = FileIdentity(row.source)
                    collected.append(saveFile(row.source, row.source, identity, identity, false, destinationFolder))
                }
            }
            return collected
        }.value

        let saved = outcomes.compactMap { outcome -> URL? in
            if case .saved(let url, _) = outcome { return url }
            return nil
        }
        rows[index].savedURLs = saved
        if replacing, let new = saved.first { onReplace?(row.source, new) }
        if !rows[index].completedSteps.contains(.finish) {
            rows[index].completedSteps.append(.finish)
        }
        savedOutcomes.append(contentsOf: outcomes)
        rows[index].status = settledStatus
        rows[index].activeStep = nil

        // If Stop landed while this file's detached save was finishing on disk, fold the saved
        // outputs and any Trash-failure recovery URLs into the stopped summary so nothing is lost.
        if case .stopped = phase {
            phase = .stopped(makeStoppedSummary())
        }
    }

    /// Resolves the encoder target when encoding an in-memory resized `CGImage`.
    /// For explicit conversions (`.webP` / `.jpeg`), uses `target` directly.
    /// For `.same`, maps the source file's UTType to the matching encoder target so a resized JPEG
    /// stays JPEG (via MozJPEG) instead of passing through PNG; returns `nil` for formats ImageOptimizer
    /// cannot re-encode in-place.
    nonisolated static func resizedEncodeTarget(
        for format: ShelfOptimization.Format,
        sourceType: UTType?,
        target: ImageOptimizationTarget,
        defaultWebPLossless: Bool,
        webPQuality: Int,
        jpegQuality: Int
    ) -> ImageOptimizationTarget? {
        guard format == .same else { return target }
        if sourceType?.conforms(to: .jpeg) == true {
            return .jpeg(quality: jpegQuality)
        }
        if sourceType?.conforms(to: .png) == true {
            return target
        }
        if sourceType?.conforms(to: .webP) == true {
            return .webP(quality: defaultWebPLossless ? nil : webPQuality, photoQuality: webPQuality)
        }
        return nil
    }

    private func runEncode(
        source: URL,
        resized: DropPipelineExecutor.ResizedImage?,
        target: ImageOptimizationTarget,
        effort: ImageOptimizationEffort,
        format: ShelfOptimization.Format,
        defaultWebPLossless: Bool,
        webPQuality: Int,
        jpegQuality: Int
    ) async -> ImageOptimizationResult? {
        if let resized {
            guard let encodeTarget = Self.resizedEncodeTarget(
                for: format,
                sourceType: resized.sourceType,
                target: target,
                defaultWebPLossless: defaultWebPLossless,
                webPQuality: webPQuality,
                jpegQuality: jpegQuality
            ) else {
                return ImageOptimizationResult.synthetic(
                    url: source,
                    outcome: .failed("Only PNG, JPEG, and WebP images can be resized while keeping their format."),
                    originalByteCount: resized.originalBytes,
                    resultByteCount: resized.originalBytes,
                    source: resized.sourceIdentity,
                    output: nil
                )
            }
            guard var result = try? await executor.optimizeImage(resized.image, source.lastPathComponent, encodeTarget, effort) else {
                return nil
            }
            // Re-anchor source identity and original byte count to the real file on disk so
            // larger-file guards and `ShelfFileSave` checks compare against the actual original.
            result.source = resized.sourceIdentity
            if result.output == nil && result.url != source {
                result.output = await Task.detached(priority: .utility) { FileIdentity(result.url) }.value
            }
            let effectiveOutcome: ImageOptimizationResult.Outcome
            if (result.outcome == .alreadyOptimized || result.outcome == .converted) && format == .same && result.url != source {
                effectiveOutcome = .optimized
            } else if result.outcome == .alreadyOptimized && result.url != source {
                effectiveOutcome = .converted
            } else {
                effectiveOutcome = result.outcome
            }
            if effectiveOutcome != result.outcome || result.originalByteCount != resized.originalBytes {
                return result.reanchored(outcome: effectiveOutcome, originalByteCount: resized.originalBytes)
            }
            return result
        }
        return try? await executor.optimizeFile(source, target, effort)
    }

    /// True when an encoded result came out strictly larger than the original file on disk.
    nonisolated static func isStrictlyLarger(_ result: ImageOptimizationResult, originalBytes: Int64) -> Bool {
        let baseline = originalBytes > 0 ? originalBytes : result.originalByteCount
        return (result.outcome == .optimized || result.outcome == .converted)
            && baseline > 0
            && result.resultByteCount > baseline
    }

    nonisolated static func largerNote(for format: ShelfOptimization.Format) -> String {
        switch format {
        case .same: "Kept original · Result was larger"
        case .webP: "Kept original · WebP was larger"
        case .jpeg: "Kept original · JPEG was larger"
        }
    }

    /// Whether this finish should pause for Share Options given `optionOverridesShare`.
    /// - `.uploadNow`: instant upload normally; `⌥` opens Share Options.
    /// - `.shareOptions` / `.gallery`: opens Share Options normally; `⌥` skips them.
    nonisolated static func shouldAskShareOptions(for finish: DropPipelineFinish, optionHeld: Bool) -> Bool {
        switch finish {
        case .uploadNow: optionHeld
        case .shareOptions, .gallery: !optionHeld
        case .saveBeside, .saveToFolder, .replaceOriginals, .copyFiles: false
        }
    }

    // MARK: - Finish Phase

    private var extractedTextCount: Int {
        rows.count { $0.extractedText?.isEmpty == false }
    }

    private func checkedHandovers(includingSecondary: Bool) async -> [(files: [URL], skipReason: String?)] {
        let snapshot = rows
        return await Task.detached(priority: .utility) {
            snapshot.map { $0.checkedHandover(includingSecondary: includingSecondary) }
        }.value
    }

    private func handoverFiles(includingSecondary: Bool = false) async -> [URL] {
        let handovers = await checkedHandovers(includingSecondary: includingSecondary)
        guard !Task.isCancelled else { return [] }
        for (index, handover) in handovers.enumerated() {
            if let reason = handover.skipReason {
                rows[index].status = .skipped(reason)
                rows[index].extractedText = nil
            }
        }
        return handovers.flatMap { $0.files }
    }

    private func finishBatch() async {
        phase = .finishing
        let files = isSaveFinish ? [] : await handoverFiles(includingSecondary: pipeline.finish == .copyFiles)
        guard !Task.isCancelled else { return }

        // Copy OCR text if extracted and finish isn't copying files to clipboard.
        let texts = rows.compactMap { row -> String? in
            guard let t = row.extractedText, !t.isEmpty else { return nil }
            return t
        }
        if !texts.isEmpty && pipeline.finish != .copyFiles {
            executor.copyText(texts.joined(separator: "\n\n"))
        }

        switch pipeline.finish {
        case .saveBeside, .saveToFolder, .replaceOriginals:
            await finishBySaving()

        case .copyFiles:
            finishByCopying(files, extractedTextCount: texts.count)

        case .uploadNow, .shareOptions, .gallery:
            await finishByCloud(files, extractedTextCount: texts.count)
        }
    }

    private func finishBySaving() async {
        let replacing = replacesOriginals
        let destinationFolder = saveFolder
        let saveSummary = ShelfFileSave.summary(of: savedOutcomes, replacing: replacing, folder: destinationFolder)
        let extractedCount = extractedTextCount
        let skippedTransparent = rows.count { $0.skippedForTransparency }
        let title: String
        var detail: String
        if skippedTransparent > 0 && saveSummary.saved.isEmpty && !saveSummary.isFailure {
            title = skippedTransparent == 1 ? "Skipped Transparent Image" : "Skipped \(skippedTransparent) Transparent Images"
            detail = "Left untouched to preserve transparency."
        } else {
            title = saveSummary.title
            detail = saveSummary.detail
            if skippedTransparent > 0 && !saveSummary.isFailure {
                let skipNote = skippedTransparent == 1 ? "1 transparent skipped" : "\(skippedTransparent) transparent skipped"
                detail = "\(detail) · \(skipNote)"
            }
        }
        if extractedCount > 0 && !saveSummary.isFailure {
            detail = "\(detail) · Text copied"
        }
        phase = .completed(Summary(
            title: title,
            detail: detail,
            isFailure: saveSummary.isFailure,
            savedURLs: saveSummary.saved,
            copiedLinkCount: 0,
            copiedFilesCount: 0,
            extractedTextCount: extractedCount,
            recoveryURLs: saveSummary.recoveryURLs
        ))
    }

    private func finishByCopying(_ files: [URL], extractedTextCount: Int) {
        guard !files.isEmpty else {
            phase = .completed(Summary(
                title: "Nothing to Copy",
                detail: "No readable files were produced.",
                isFailure: true,
                savedURLs: [],
                copiedLinkCount: 0,
                copiedFilesCount: 0,
                extractedTextCount: extractedTextCount,
                recoveryURLs: []
            ))
            return
        }

        do {
            try executor.copyFiles(files)
            for idx in rows.indices where !rows[idx].status.isSkipped { rows[idx].completedSteps.append(.finish) }
            phase = .completed(Summary(
                title: files.count == 1 ? "File Copied" : "\(files.count) Files Copied",
                detail: files.count == 1 ? files[0].lastPathComponent : "Ready to paste",
                isFailure: false,
                savedURLs: [],
                copiedLinkCount: 0,
                copiedFilesCount: files.count,
                extractedTextCount: extractedTextCount,
                recoveryURLs: []
            ))
        } catch {
            phase = .completed(Summary(
                title: "Couldn’t Copy",
                detail: error.localizedDescription,
                isFailure: true,
                savedURLs: [],
                copiedLinkCount: 0,
                copiedFilesCount: 0,
                extractedTextCount: extractedTextCount,
                recoveryURLs: []
            ))
        }
    }

    private func canHandOverToCloud(_ files: [URL], gallery: Bool, extractedTextCount: Int) -> Bool {
        let title: String
        let detail: String
        if files.isEmpty {
            title = "Nothing to Upload"
            detail = "No readable files remained."
        } else if gallery && !executor.canShareGallery(files) {
            title = "Galleries Need 2 or More Images"
            detail = "Too few readable images remained for a gallery."
        } else {
            return true
        }

        phase = .completed(Summary(
            title: title,
            detail: detail,
            isFailure: true,
            savedURLs: [],
            copiedLinkCount: 0,
            copiedFilesCount: 0,
            extractedTextCount: extractedTextCount,
            recoveryURLs: []
        ))
        return false
    }

    private func finishByCloud(_ files: [URL], extractedTextCount: Int) async {
        let isGallery = pipeline.finish == .gallery
        guard canHandOverToCloud(files, gallery: isGallery, extractedTextCount: extractedTextCount) else { return }

        // If Share Options are requested (explicit Share… / Gallery… or ⌥-drop on Upload Now),
        // pause so the shelf or Library can present `CloudUploadOptionsPopover`.
        if Self.shouldAskShareOptions(for: pipeline.finish, optionHeld: optionOverridesShare) {
            phase = .needsShareOptions(files: files, gallery: isGallery)
            return
        }

        retainedForUpload = true
        let outcome = await executor.uploadFiles(files, isGallery, nil)
        guard !Task.isCancelled else { return }
        for idx in rows.indices where !rows[idx].status.isSkipped { rows[idx].completedSteps.append(.finish) }

        phase = .completed(Summary(
            title: outcome.copied > 0
                ? (isGallery ? "Gallery Link Copied" : (outcome.copied == 1 ? "Link Copied" : "\(outcome.copied) Links Copied"))
                : "Couldn’t Upload",
            detail: outcome.copied > 0
                ? (outcome.failed ? "Some files failed · Links copied for the rest" : "Uploaded to Cloud · Ready to paste")
                : "Upload did not complete.",
            isFailure: outcome.copied == 0,
            savedURLs: [],
            copiedLinkCount: outcome.copied,
            copiedFilesCount: 0,
            extractedTextCount: extractedTextCount,
            recoveryURLs: []
        ))
    }
}

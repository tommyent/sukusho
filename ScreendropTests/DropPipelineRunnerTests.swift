import CoreGraphics
import Foundation
import ImageIO
import Testing
import UniformTypeIdentifiers

@Suite
struct DropPipelineRunnerTests {
    /// Thread-safe event log for verifying exact pipeline step ordering across concurrent tasks.
    private nonisolated final class Recorder: @unchecked Sendable {
        private let lock = NSLock()
        private var entries: [String] = []
        private var copiedTexts: [String] = []
        private var saveCalls: [(result: URL, original: URL, replacing: Bool, folder: URL?)] = []

        func log(_ value: String) {
            lock.withLock { entries.append(value) }
        }

        func recordText(_ text: String) {
            lock.withLock { copiedTexts.append(text) }
        }

        func recordSave(result: URL, original: URL, replacing: Bool, folder: URL?) {
            lock.withLock { saveCalls.append((result, original, replacing, folder)) }
        }

        var events: [String] { lock.withLock { entries } }
        var texts: [String] { lock.withLock { copiedTexts } }
        var saves: [(result: URL, original: URL, replacing: Bool, folder: URL?)] { lock.withLock { saveCalls } }
    }

    private func makeTempFile(named name: String, byteCount: Int, in dir: URL) throws -> URL {
        let url = dir.appendingPathComponent(name)
        try Data(repeating: 0x5A, count: byteCount).write(to: url)
        return url
    }

    private func makeDummyCGImage() -> CGImage {
        let space = CGColorSpaceCreateDeviceRGB()
        let ctx = CGContext(data: nil, width: 4, height: 4, bitsPerComponent: 8, bytesPerRow: 16,
                            space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        return ctx.makeImage()!
    }

    @MainActor
    private func waitUntilSettled(_ run: DropPipelineRun, timeoutSeconds: Double = 5) async {
        let deadline = Date.now.addingTimeInterval(timeoutSeconds)
        while run.phase.isActive && Date.now < deadline {
            try? await Task.sleep(for: .milliseconds(10))
        }
    }

    @MainActor
    @Test func runsStepsInOrderAndDualOutputSavesBothFiles() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("DropPipelineRunner-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let source = try makeTempFile(named: "shot.png", byteCount: 10_000, in: dir)
        let optOut = try makeTempFile(named: "shot-opt.png", byteCount: 6_000, in: dir)
        let webPOut = try makeTempFile(named: "shot.webp", byteCount: 3_000, in: dir)
        let srcID = FileIdentity(source)
        let recorder = Recorder()
        let dummyImage = makeDummyCGImage()

        let pipeline = DropPipeline(
            name: "Full Chain",
            resize: .px1920,
            format: .webP,
            webPMode: .useSettings,
            keepOptimizedOriginal: true,
            extractOCRText: true,
            finish: .saveBeside
        )

        let executor = DropPipelineExecutor(
            defaultWebPLossless: { false },
            webPQuality: { 63 },
            jpegQuality: { 75 },
            effort: { .balanced },
            defaultExportFolder: { dir },
            resizeImage: { url, maxEdge in
                recorder.log("resize:\(Int(maxEdge)):\(url.lastPathComponent)")
                return DropPipelineExecutor.ResizedImage(
                    image: dummyImage,
                    originalBytes: 10_000,
                    sourceIdentity: srcID!,
                    sourceType: .png
                )
            },
            optimizeFile: { _, _, _ in
                Issue.record("Expected optimizeImage when resize is active")
                return .original(source)
            },
            optimizeImage: { _, _, target, _ in
                if target.keepsFormat {
                    recorder.log("optimize")
                    return .synthetic(url: optOut, outcome: .optimized, originalByteCount: 8_000, resultByteCount: 6_000,
                                      source: srcID, output: FileIdentity(optOut))
                } else {
                    recorder.log("webP")
                    return .synthetic(url: webPOut, outcome: .converted, originalByteCount: 8_000, resultByteCount: 3_000,
                                      source: srcID, output: FileIdentity(webPOut))
                }
            },
            recognizeText: { url in
                recorder.log("ocr:\(url.lastPathComponent)")
                return "Hello drop zone"
            },
            saveFile: { result, original, _, _, replacing, folder in
                recorder.log("save:\(result.lastPathComponent):replacing=\(replacing)")
                recorder.recordSave(result: result, original: original, replacing: replacing, folder: folder)
                return .saved(result)
            },
            copyFiles: { _ in },
            copyText: { text in
                recorder.log("copyText")
                recorder.recordText(text)
            },
            uploadFiles: { _, _, _ in (0, false) },
            canShareGallery: { _ in false }
        )

        let run = DropPipelineRun(files: [source], pipeline: pipeline, executor: executor)
        run.start()
        await waitUntilSettled(run)

        // Exact step ordering: resize -> optimize -> webP -> ocr -> save both outputs -> copyText.
        #expect(recorder.events == [
            "resize:1920:shot.png",
            "optimize",
            "webP",
            "ocr:shot.png",
            "save:shot-opt.png:replacing=false",
            "save:shot.webp:replacing=false",
            "copyText",
        ])
        #expect(recorder.texts == ["Hello drop zone"])
        #expect(recorder.saves.count == 2)
        #expect(run.rows[0].savedURLs == [optOut, webPOut])
        #expect(run.totalOriginalBytes == 10_000)
        #expect(run.totalResultBytes == 3_000)
        #expect(run.subtitle == "Full Chain · ≤1920 px → Optimize → WebP 63% → OCR → Save Beside")
        if case .completed(let summary) = run.phase {
            #expect(!summary.isFailure)
            #expect(summary.savedURLs.count == 2)
            #expect(summary.extractedTextCount == 1)
        } else {
            Issue.record("Expected completed phase, got \(run.phase)")
        }
    }

    @MainActor
    @Test func largerFileGuardKeepsOriginalAndReplaceRequiresStrictlySmaller() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("DropPipelineGuard-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let biggerSrc = try makeTempFile(named: "tiny.png", byteCount: 1_000, in: dir)
        let equalSrc = try makeTempFile(named: "equal.png", byteCount: 2_000, in: dir)
        let smallerSrc = try makeTempFile(named: "large.png", byteCount: 5_000, in: dir)

        let biggerOut = try makeTempFile(named: "tiny.webp", byteCount: 1_400, in: dir)
        let equalOut = try makeTempFile(named: "equal.webp", byteCount: 2_000, in: dir)
        let smallerOut = try makeTempFile(named: "large.webp", byteCount: 1_800, in: dir)
        let recorder = Recorder()

        let pipeline = DropPipeline(name: "Replace WebP", format: .webP, finish: .replaceOriginals)
        let executor = DropPipelineExecutor(
            defaultWebPLossless: { false },
            webPQuality: { 75 },
            jpegQuality: { 75 },
            effort: { .balanced },
            defaultExportFolder: { dir },
            resizeImage: { _, _ in nil },
            optimizeFile: { url, _, _ in
                switch url.lastPathComponent {
                case "tiny.png":
                    return .synthetic(url: biggerOut, outcome: .converted, originalByteCount: 1_000, resultByteCount: 1_400,
                                      source: FileIdentity(url), output: FileIdentity(biggerOut))
                case "equal.png":
                    return .synthetic(url: equalOut, outcome: .converted, originalByteCount: 2_000, resultByteCount: 2_000,
                                      source: FileIdentity(url), output: FileIdentity(equalOut))
                default:
                    return .synthetic(url: smallerOut, outcome: .converted, originalByteCount: 5_000, resultByteCount: 1_800,
                                      source: FileIdentity(url), output: FileIdentity(smallerOut))
                }
            },
            optimizeImage: { _, _, _, _ in nil },
            recognizeText: { _ in nil },
            saveFile: { result, original, _, _, replacing, folder in
                recorder.recordSave(result: result, original: original, replacing: replacing, folder: folder)
                return .saved(result)
            },
            copyFiles: { _ in },
            copyText: { _ in },
            uploadFiles: { _, _, _ in (0, false) },
            canShareGallery: { _ in false }
        )

        let run = DropPipelineRun(files: [biggerSrc, equalSrc, smallerSrc], pipeline: pipeline, executor: executor)
        run.start()
        await waitUntilSettled(run)

        // Row 0 (larger): discarded and marked keptOriginal.
        #expect(run.rows[0].largerFormat == .webP)
        #expect(run.rows[0].primaryResult == nil)
        #expect(run.rows[0].status == .keptOriginal("Kept original · WebP was larger"))

        // Row 1 (equal size): NOT replaced under replaceOriginals (must be strictly smaller).
        #expect(!run.rows[1].isPrimaryStrictlySmaller)

        // Row 2 (strictly smaller): the ONLY file passed to replace!
        #expect(recorder.saves.count == 1)
        #expect(recorder.saves[0].original == smallerSrc)
        #expect(recorder.saves[0].replacing)
    }

    @MainActor
    @Test func optionKeyOnDropFlipsShareOptionsAndStopKeepsFinishedFiles() async throws {
        // Pure Option-drop rule verification.
        #expect(!DropPipelineRun.shouldAskShareOptions(for: .uploadNow, optionHeld: false))
        #expect(DropPipelineRun.shouldAskShareOptions(for: .uploadNow, optionHeld: true))
        #expect(DropPipelineRun.shouldAskShareOptions(for: .shareOptions, optionHeld: false))
        #expect(!DropPipelineRun.shouldAskShareOptions(for: .shareOptions, optionHeld: true))
        #expect(DropPipelineRun.shouldAskShareOptions(for: .gallery, optionHeld: false))
        #expect(!DropPipelineRun.shouldAskShareOptions(for: .gallery, optionHeld: true))

        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("DropPipelineOpt-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let fileA = try makeTempFile(named: "a.png", byteCount: 4_000, in: dir)
        let fileB = try makeTempFile(named: "b.png", byteCount: 4_000, in: dir)
        let outA = try makeTempFile(named: "a.webp", byteCount: 1_200, in: dir)

        // 1. Option-drop on Upload Now pauses for Share Options with the converted URL.
        let optExecutor = DropPipelineExecutor(
            defaultWebPLossless: { false },
            webPQuality: { 75 },
            jpegQuality: { 75 },
            effort: { .balanced },
            defaultExportFolder: { dir },
            resizeImage: { _, _ in nil },
            optimizeFile: { url, _, _ in
                .synthetic(url: outA, outcome: .converted, originalByteCount: 4_000, resultByteCount: 1_200,
                           source: FileIdentity(url), output: FileIdentity(outA))
            },
            optimizeImage: { _, _, _, _ in nil },
            recognizeText: { _ in nil },
            saveFile: { r, _, _, _, _, _ in .saved(r) },
            copyFiles: { _ in },
            copyText: { _ in },
            uploadFiles: { _, _, _ in (1, false) },
            canShareGallery: { _ in true }
        )

        let optRun = DropPipelineRun(
            files: [fileA],
            pipeline: DropPipeline(name: "WebP & Upload", format: .webP, finish: .uploadNow),
            optionOverridesShare: true,
            executor: optExecutor
        )
        optRun.start()
        await waitUntilSettled(optRun)
        #expect(optRun.phase == .needsShareOptions(files: [outA], gallery: false))

        // 2. Stopping mid-batch saves and keeps the first file's completed output and marks the second stopped.
        let stopRecorder = Recorder()
        let stopExecutor = DropPipelineExecutor(
            defaultWebPLossless: { false },
            webPQuality: { 75 },
            jpegQuality: { 75 },
            effort: { .balanced },
            defaultExportFolder: { dir },
            resizeImage: { _, _ in nil },
            optimizeFile: { url, _, _ in
                if url.lastPathComponent == "b.png" {
                    try await Task.sleep(for: .seconds(5))
                }
                return .synthetic(url: outA, outcome: .converted, originalByteCount: 4_000, resultByteCount: 1_200,
                                  source: FileIdentity(url), output: FileIdentity(outA))
            },
            optimizeImage: { _, _, _, _ in nil },
            recognizeText: { _ in nil },
            saveFile: { result, original, _, _, replacing, folder in
                stopRecorder.recordSave(result: result, original: original, replacing: replacing, folder: folder)
                return .saved(result)
            },
            copyFiles: { _ in },
            copyText: { _ in },
            uploadFiles: { _, _, _ in (0, false) },
            canShareGallery: { _ in false }
        )

        let stopRun = DropPipelineRun(
            files: [fileA, fileB],
            pipeline: DropPipeline(name: "WebP", format: .webP, finish: .saveBeside),
            executor: stopExecutor
        )
        stopRun.start()
        // Wait for fileA to finish and save while fileB is running, then hit Stop.
        let deadline = Date.now.addingTimeInterval(3)
        while stopRun.rows[0].status != .done && Date.now < deadline {
            try? await Task.sleep(for: .milliseconds(10))
        }
        stopRun.stop()
        #expect(stopRun.rows[0].status == .done)
        #expect(stopRun.rows[1].status == .stopped)
        #expect(stopRecorder.saves.count == 1)
        #expect(stopRecorder.saves[0].original == fileA)
        #expect(stopRun.rows[0].savedURLs == [outA])
        if case .stopped(let summary) = stopRun.phase {
            #expect(summary.detail.contains("1 of 2"))
            #expect(summary.detail.contains("1 saved"))
            #expect(summary.savedURLs == [outA])
        } else {
            Issue.record("Expected stopped phase")
        }

        // 3. Calling stop() during `.finishing` is a no-op so an in-flight finish isn't clobbered.
        let finishExecutor = DropPipelineExecutor(
            defaultWebPLossless: { false },
            webPQuality: { 75 },
            jpegQuality: { 75 },
            effort: { .balanced },
            defaultExportFolder: { dir },
            resizeImage: { _, _ in nil },
            optimizeFile: { url, _, _ in
                .synthetic(url: outA, outcome: .converted, originalByteCount: 4_000, resultByteCount: 1_200,
                           source: FileIdentity(url), output: FileIdentity(outA))
            },
            optimizeImage: { _, _, _, _ in nil },
            recognizeText: { _ in nil },
            saveFile: { r, _, _, _, _, _ in .saved(r) },
            copyFiles: { _ in },
            copyText: { _ in },
            uploadFiles: { _, _, _ in
                try? await Task.sleep(for: .milliseconds(120))
                return (1, false)
            },
            canShareGallery: { _ in true }
        )
        let finishRun = DropPipelineRun(
            files: [fileA],
            pipeline: DropPipeline(name: "WebP & Upload", format: .webP, finish: .uploadNow),
            executor: finishExecutor
        )
        finishRun.start()
        let finishDeadline = Date.now.addingTimeInterval(3)
        while finishRun.phase != .finishing && Date.now < finishDeadline {
            try? await Task.sleep(for: .milliseconds(5))
        }
        #expect(finishRun.phase == .finishing)
        finishRun.stop()
        #expect(finishRun.phase == .finishing)
        await waitUntilSettled(finishRun)
        if case .completed(let summary) = finishRun.phase {
            #expect(summary.copiedLinkCount == 1)
        } else {
            Issue.record("Expected completed phase after ignored stop during finishing, got \(finishRun.phase)")
        }
    }

    @MainActor
    @Test func stoppedSummaryCarriesTheStatusInItsTitle() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("DropPipelineStopped-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let first = try makeTempFile(named: "first.png", byteCount: 4_000, in: dir)
        let second = try makeTempFile(named: "second.png", byteCount: 4_000, in: dir)
        let output = try makeTempFile(named: "first.webp", byteCount: 1_200, in: dir)
        let executor = DropPipelineExecutor(
            defaultWebPLossless: { false },
            webPQuality: { 75 },
            jpegQuality: { 75 },
            effort: { .balanced },
            defaultExportFolder: { dir },
            resizeImage: { _, _ in nil },
            optimizeFile: { url, _, _ in
                if url == second { try await Task.sleep(for: .seconds(5)) }
                return .synthetic(url: output, outcome: .converted, originalByteCount: 4_000, resultByteCount: 1_200,
                                  source: FileIdentity(url), output: FileIdentity(output))
            },
            optimizeImage: { _, _, _, _ in nil },
            recognizeText: { _ in nil },
            saveFile: { result, _, _, _, _, _ in .saved(result) },
            copyFiles: { _ in },
            copyText: { _ in },
            uploadFiles: { _, _, _ in (0, false) },
            canShareGallery: { _ in false }
        )

        let early = DropPipelineRun(files: [first], pipeline: DropPipeline(name: "WebP", format: .webP, finish: .saveBeside),
                                    executor: executor)
        early.start()
        early.stop()
        let earlySummary = try #require(early.summary)
        #expect(earlySummary.title == "Stopped")
        #expect(earlySummary.detail == "No files finished.")

        for (finish, detail) in [(DropPipelineFinish.saveBeside, "1 of 2 finished · 1 saved."),
                                 (.copyFiles, "1 of 2 finished.")] {
            let pipeline = DropPipeline(name: "WebP", format: .webP, finish: finish)
            let run = DropPipelineRun(files: [first, second], pipeline: pipeline, executor: executor)
            run.start()
            let deadline = Date.now.addingTimeInterval(3)
            while run.rows[0].status != .done && Date.now < deadline {
                try await Task.sleep(for: .milliseconds(10))
            }
            run.stop()
            try #require(run.rows[0].status == .done)
            let summary = try #require(run.summary)
            #expect(summary.title == "Stopped")
            #expect(summary.detail == detail)
        }
    }

    @MainActor
    @Test(arguments: [DropPipelineFinish.uploadNow, .copyFiles, .shareOptions, .gallery])
    func handoffSkipsSourcesChangedAfterConversion(_ finish: DropPipelineFinish) async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("DropPipelineHandoff-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let edited = try makeTempFile(named: "edited.png", byteCount: 4_000, in: dir)
        let stable = try makeTempFile(named: "stable.png", byteCount: 4_000, in: dir)
        let larger = try makeTempFile(named: "keep-original.png", byteCount: 4_000, in: dir)
        let pending = try makeTempFile(named: "pending.png", byteCount: 4_000, in: dir)
        let editedOutput = try makeTempFile(named: "edited.webp", byteCount: 1_000, in: dir)
        let stableOutput = try makeTempFile(named: "stable.webp", byteCount: 1_000, in: dir)
        let largerOutput = try makeTempFile(named: "larger.webp", byteCount: 6_000, in: dir)
        let pendingOutput = try makeTempFile(named: "pending.webp", byteCount: 1_000, in: dir)
        let outputs = [edited: editedOutput, stable: stableOutput, larger: largerOutput, pending: pendingOutput]
        let recorder = Recorder()
        let recordFiles: @Sendable ([URL]) -> Void = { files in
            for file in files { recorder.log(file.lastPathComponent) }
        }
        let executor = DropPipelineExecutor(
            defaultWebPLossless: { false },
            webPQuality: { 75 },
            jpegQuality: { 75 },
            effort: { .balanced },
            defaultExportFolder: { dir },
            resizeImage: { _, _ in nil },
            optimizeFile: { url, _, _ in
                let output = try #require(outputs[url])
                let result = ImageOptimizationResult.synthetic(
                    url: output, outcome: .converted, originalByteCount: 4_000,
                    resultByteCount: url == larger ? 6_000 : 1_000,
                    source: FileIdentity(url), output: FileIdentity(output)
                )
                if url == edited {
                    try Data(repeating: 0x6B, count: 4_000).write(to: edited)
                }
                return result
            },
            optimizeImage: { _, _, _, _ in nil },
            recognizeText: { _ in nil },
            saveFile: { result, _, _, _, _, _ in .saved(result) },
            copyFiles: recordFiles,
            copyText: { _ in },
            uploadFiles: { files, _, _ in
                recordFiles(files)
                return (files.count, false)
            },
            canShareGallery: { $0.count >= 2 }
        )
        let run = DropPipelineRun(
            files: [edited, stable, larger, pending],
            pipeline: DropPipeline(name: "WebP handoff", format: .webP, finish: finish),
            executor: executor
        )
        run.start()
        await waitUntilSettled(run)

        let needsConfirmation = finish == .shareOptions || finish == .gallery
        if needsConfirmation {
            guard case .needsShareOptions(let files, let gallery) = run.phase else {
                Issue.record("Expected Share Options")
                return
            }
            #expect(files == [stableOutput, larger, pendingOutput])
            try Data(repeating: 0x6B, count: 4_000).write(to: pending)
            run.resumeShare(files: files, gallery: gallery) { approvedFiles, _ in
                recordFiles(approvedFiles)
                return (approvedFiles.count, false)
            }
            await waitUntilSettled(run)
            #expect(String(describing: run.rows[3].status).contains("Changed while processing"))
        }

        let expected = needsConfirmation ? [stableOutput, larger] : [stableOutput, larger, pendingOutput]
        #expect(recorder.events == expected.map(\.lastPathComponent))
        #expect(String(describing: run.rows[0].status).contains("Changed while processing"))
        #expect(run.rows[2].status == .keptOriginal("Kept original · WebP was larger"))
    }

    @MainActor
    @Test func copyingCompletedUploadOmitsEditedSourcesAndPreservesResults() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("DropPipelineResultCopy-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let edited = try makeTempFile(named: "edited.png", byteCount: 4_000, in: dir)
        let stable = try makeTempFile(named: "stable.png", byteCount: 4_000, in: dir)
        let editedOutput = try makeTempFile(named: "edited.webp", byteCount: 1_000, in: dir)
        let stableOutput = try makeTempFile(named: "stable.webp", byteCount: 1_000, in: dir)
        let outputs = [edited: editedOutput, stable: stableOutput]
        let recorder = Recorder()
        let executor = DropPipelineExecutor(
            defaultWebPLossless: { false },
            webPQuality: { 63 },
            jpegQuality: { 75 },
            effort: { .balanced },
            defaultExportFolder: { dir },
            resizeImage: { _, _ in nil },
            optimizeFile: { url, _, _ in
                let output = try #require(outputs[url])
                return .synthetic(url: output, outcome: .converted, originalByteCount: 4_000, resultByteCount: 1_000,
                                  source: FileIdentity(url), output: FileIdentity(output))
            },
            optimizeImage: { _, _, _, _ in nil },
            recognizeText: { _ in "Drop Zone text" },
            saveFile: { result, _, _, _, _, _ in .saved(result) },
            copyFiles: { _ in },
            copyText: { _ in },
            uploadFiles: { files, _, _ in
                for file in files { recorder.log(file.lastPathComponent) }
                return (files.count, false)
            },
            canShareGallery: { _ in false }
        )
        let run = DropPipelineRun(
            files: [edited, stable],
            pipeline: DropPipeline(name: "WebP & Upload", format: .webP, extractOCRText: true, finish: .uploadNow),
            executor: executor
        )
        run.start()
        await waitUntilSettled(run)
        guard case .completed(let summary) = run.phase else {
            Issue.record("Expected a completed upload")
            return
        }
        #expect(summary.copiedLinkCount == 2)
        #expect(recorder.events == [editedOutput.lastPathComponent, stableOutput.lastPathComponent])
        #expect(run.rows.map(\.status) == [.done, .done])

        try Data(repeating: 0x6B, count: 4_000).write(to: edited)
        let partialCopy = await run.filesForResultCopy()
        #expect(partialCopy.files == [stableOutput])
        #expect(partialCopy.omittedSourceCount == 1)

        try Data(repeating: 0x6B, count: 4_000).write(to: stable)
        let emptyCopy = await run.filesForResultCopy()
        #expect(emptyCopy.files.isEmpty)
        #expect(emptyCopy.omittedSourceCount == 2)
        #expect(run.rows.map(\.status) == [.done, .done])
        #expect(run.rows.map(\.displayResultBytes) == [1_000, 1_000])
        #expect(run.rows.map(\.extractedText) == ["Drop Zone text", "Drop Zone text"])
        #expect(run.phase == .completed(summary))
    }

    @MainActor
    @Test func saveToFolderCreatesMissingDestinationDirectory() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("DropPipelineFolder-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let source = try makeTempFile(named: "hero.png", byteCount: 6_000, in: dir)
        let webPOut = try makeTempFile(named: "hero.webp", byteCount: 2_000, in: dir)
        let missingFolder = dir.appendingPathComponent("Nested/SukushoExports", isDirectory: true)
        #expect(!FileManager.default.fileExists(atPath: missingFolder.path))

        let pipeline = DropPipeline(name: "Web Ready", format: .webP, finish: .saveToFolder(path: nil))
        let executor = DropPipelineExecutor(
            defaultWebPLossless: { false },
            webPQuality: { 75 },
            jpegQuality: { 75 },
            effort: { .balanced },
            defaultExportFolder: { missingFolder },
            resizeImage: { _, _ in nil },
            optimizeFile: { url, _, _ in
                .synthetic(url: webPOut, outcome: .converted, originalByteCount: 6_000, resultByteCount: 2_000,
                           source: FileIdentity(url), output: FileIdentity(webPOut))
            },
            optimizeImage: { _, _, _, _ in nil },
            recognizeText: { _ in nil },
            saveFile: { result, original, sourceID, outputID, replacing, folder in
                ShelfFileSave.save(result, of: original, identity: sourceID, outputIdentity: outputID,
                                   replacing: replacing, in: folder)
            },
            copyFiles: { _ in },
            copyText: { _ in },
            uploadFiles: { _, _, _ in (0, false) },
            canShareGallery: { _ in false }
        )

        let run = DropPipelineRun(files: [source], pipeline: pipeline, executor: executor)
        run.start()
        await waitUntilSettled(run)

        #expect(FileManager.default.fileExists(atPath: missingFolder.path))
        if case .completed(let summary) = run.phase {
            #expect(!summary.isFailure)
            #expect(summary.savedURLs.count == 1)
            #expect(summary.savedURLs[0].deletingLastPathComponent().standardizedFileURL == missingFolder.standardizedFileURL)
            #expect(FileManager.default.fileExists(atPath: summary.savedURLs[0].path))
        } else {
            Issue.record("Expected completed phase, got \(run.phase)")
        }
    }

    @MainActor
    private func webPRun(_ sources: URL..., output: URL, outcome: ImageOptimizationResult.Outcome = .converted,
                         finish: DropPipelineFinish, saveFolder: URL) async -> DropPipelineRun {
        let executor = DropPipelineExecutor(
            defaultWebPLossless: { false },
            webPQuality: { 75 },
            jpegQuality: { 75 },
            effort: { .balanced },
            defaultExportFolder: { saveFolder },
            resizeImage: { _, _ in nil },
            optimizeFile: { url, _, _ in
                .synthetic(url: output, outcome: outcome, originalByteCount: 6_000, resultByteCount: 2_000,
                           source: FileIdentity(url), output: FileIdentity(output))
            },
            optimizeImage: { _, _, _, _ in nil },
            recognizeText: { _ in nil },
            saveFile: { result, original, sourceID, outputID, replacing, folder in
                ShelfFileSave.save(result, of: original, identity: sourceID, outputIdentity: outputID, replacing: replacing, in: folder,
                                   retire: { _ in throw CocoaError(.fileWriteNoPermission) })
            },
            copyFiles: { _ in },
            copyText: { _ in },
            uploadFiles: { _, _, _ in (0, false) },
            canShareGallery: { _ in false }
        )
        let run = DropPipelineRun(files: sources, pipeline: DropPipeline(name: "Test", format: .webP, finish: finish), executor: executor)
        run.start()
        await waitUntilSettled(run)
        return run
    }

    /// A made-up library: a chain changes nothing in it, and doesn't make its folder there either.
    @MainActor
    @Test func aChainLeavesAPhotosLibraryAlone() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("DropPipelinePhotos-\(UUID().uuidString)")
        let originals = dir.appendingPathComponent("Made Up.photoslibrary/originals", isDirectory: true)
        try FileManager.default.createDirectory(at: originals, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let photo = try makeTempFile(named: "F1.png", byteCount: 6_000, in: originals)
        let output = try makeTempFile(named: "F1.webp", byteCount: 2_000, in: dir)
        let saveFolder = dir.appendingPathComponent("Save Folder", isDirectory: true)

        for (finish, name) in [(DropPipelineFinish.replaceOriginals, "F1.webp"), (.saveBeside, "F1 2.webp")] {
            let run = await webPRun(photo, output: output, finish: finish, saveFolder: saveFolder)
            #expect(run.summary?.savedURLs.map(\.path) == [saveFolder.appendingPathComponent(name).path])
            #expect(run.summary?.detail == "In Save Folder")
        }
        let inside = originals.appendingPathComponent("Exports", isDirectory: true)
        let run = await webPRun(photo, output: output, finish: .saveToFolder(path: inside.path), saveFolder: saveFolder)
        #expect(run.summary?.isFailure == true)
        #expect(try FileManager.default.contentsOfDirectory(atPath: originals.path) == ["F1.png"])
    }

    /// One received file or photo doesn't take the others' place from them: each is saved where it can be.
    @MainActor
    @Test func eachFileOfAMixedRunIsSavedInItsOwnPlace() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("DropPipelineMixed-\(UUID().uuidString)/desk")
        let library = dir.appendingPathComponent("Made Up.photoslibrary/originals", isDirectory: true)
        try FileManager.default.createDirectory(at: library, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir.deletingLastPathComponent()) }
        let drop = try ShelfReceivedFiles.makeFolder()
        defer { try? FileManager.default.removeItem(at: drop) }
        let own = try makeTempFile(named: "own.png", byteCount: 6_000, in: dir)
        let received = try makeTempFile(named: "attachment.png", byteCount: 6_000, in: drop)
        let photo = try makeTempFile(named: "photo.png", byteCount: 6_000, in: library)
        let output = try makeTempFile(named: "output.webp", byteCount: 2_000, in: dir)
        let saveFolder = dir.appendingPathComponent("Save Folder", isDirectory: true)
        let beside = dir.appendingPathComponent("own.webp").path
        let inFolder = ["attachment.webp", "photo.webp"].map { saveFolder.appendingPathComponent($0).path }

        let mixed = await webPRun(own, received, photo, output: output, finish: .saveBeside, saveFolder: saveFolder)
        #expect(mixed.summary?.savedURLs.map(\.path) == [beside] + inFolder)
        #expect(mixed.summary?.detail == "Beside the originals and in Save Folder")
        let alone = await webPRun(own, output: output, finish: .saveBeside, saveFolder: saveFolder)
        #expect(alone.summary?.detail == "Beside the originals")
        // A folder that was asked for takes them all.
        let folder = await webPRun(own, received, output: output, finish: .saveToFolder(path: nil), saveFolder: saveFolder)
        #expect(folder.summary?.detail == "In Save Folder")
    }

    /// The files an app sent for a drop go when their run does, unless Run Again is about to take them.
    @MainActor
    @Test func aRunDeletesItsReceivedFilesWhenItGoes() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("DropPipelineReceived-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let drop = try ShelfReceivedFiles.makeFolder()
        defer { try? FileManager.default.removeItem(at: drop) }
        let source = try makeTempFile(named: "attachment.png", byteCount: 6_000, in: drop)
        let output = try makeTempFile(named: "attachment.webp", byteCount: 2_000, in: dir)
        let saveFolder = dir.appendingPathComponent("Save Folder", isDirectory: true)

        let run = await webPRun(source, output: output, finish: .replaceOriginals, saveFolder: saveFolder)
        #expect(run.summary?.savedURLs.map(\.path) == [saveFolder.appendingPathComponent("attachment.webp").path])
        run.discard(keeping: [source])
        #expect(FileManager.default.fileExists(atPath: source.path))

        // Nothing smaller came of it: it is saved as it is, and a file with a place of its own isn't.
        let own = try makeTempFile(named: "own.png", byteCount: 6_000, in: dir)
        for (file, names) in [(source, ["attachment.png"]), (own, [])] {
            let same = await webPRun(file, output: file, outcome: .alreadyOptimized, finish: .saveToFolder(path: saveFolder.path), saveFolder: saveFolder)
            #expect(same.summary?.savedURLs.map(\.lastPathComponent) == names)
        }
        run.discard()
        #expect(!FileManager.default.fileExists(atPath: source.path))
    }

    /// A received picture that Convert to JPEG skips has no other copy, so it is saved as it came.
    @MainActor
    @Test func aReceivedTransparentPictureThatIsSkippedIsSavedUnchanged() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("DropPipelineSkipped-\(UUID().uuidString)/desk")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir.deletingLastPathComponent()) }
        let drop = try ShelfReceivedFiles.makeFolder()
        defer { try? FileManager.default.removeItem(at: drop) }
        let received = try makeTempFile(named: "logo.png", byteCount: 6_000, in: drop)
        let own = try makeTempFile(named: "own.png", byteCount: 5_000, in: dir)
        let saveFolder = dir.appendingPathComponent("Save Folder", isDirectory: true)
        let recorder = Recorder()
        let executor = DropPipelineExecutor(
            defaultWebPLossless: { false },
            webPQuality: { 75 },
            jpegQuality: { 75 },
            effort: { .balanced },
            defaultExportFolder: { saveFolder },
            resizeImage: { _, _ in nil },
            hasTransparency: { _ in true },
            optimizeFile: { url, _, _ in
                recorder.log("encode")
                throw CancellationError()
            },
            optimizeImage: { _, _, _, _ in nil },
            recognizeText: { _ in nil },
            saveFile: { result, original, sourceID, outputID, replacing, folder in
                ShelfFileSave.save(result, of: original, identity: sourceID, outputIdentity: outputID, replacing: replacing, in: folder,
                                   retire: { _ in throw CocoaError(.fileWriteNoPermission) })
            },
            copyFiles: { _ in },
            copyText: { _ in },
            uploadFiles: { _, _, _ in (0, false) },
            canShareGallery: { _ in false }
        )
        let convertJPEG = try #require(DropPipeline.builtInPresets.first { $0.id == DropPipeline.convertJPEGID })
        let run = DropPipelineRun(files: [received, own], pipeline: convertJPEG, executor: executor)
        run.start()
        await waitUntilSettled(run)

        #expect(recorder.events.isEmpty)
        #expect(run.rows.allSatisfy { $0.status == .keptOriginal("Skipped · Has transparency") })
        // Only the received one: a file with a place of its own stays where it is.
        let saved = saveFolder.appendingPathComponent("logo.png")
        #expect(run.summary?.savedURLs.map(\.path) == [saved.path])
        #expect(try Data(contentsOf: saved) == Data(contentsOf: received))
        #expect(try FileManager.default.contentsOfDirectory(atPath: saveFolder.path) == ["logo.png"])
    }

    @MainActor
    @Test func resizeSameFormatPreservesJPEGAndSkipsAlreadySmallImages() async throws {
        // 1. Target mapping preserves source format for Same Format instead of funneling everything through PNG.
        #expect(DropPipelineRun.resizedEncodeTarget(
            for: .same, sourceType: .jpeg, target: .smaller(jpegQuality: 80),
            defaultWebPLossless: true, webPQuality: 75, jpegQuality: 80
        ) == .jpeg(quality: 80))
        #expect(DropPipelineRun.resizedEncodeTarget(
            for: .same, sourceType: .png, target: .smaller(jpegQuality: 80),
            defaultWebPLossless: true, webPQuality: 75, jpegQuality: 80
        ) == .smaller(jpegQuality: 80))
        #expect(DropPipelineRun.resizedEncodeTarget(
            for: .same, sourceType: .webP, target: .smaller(jpegQuality: 80),
            defaultWebPLossless: false, webPQuality: 72, jpegQuality: 80
        ) == .webP(quality: 72, photoQuality: 72))
        #expect(DropPipelineRun.resizedEncodeTarget(
            for: .same, sourceType: .tiff, target: .smaller(jpegQuality: 80),
            defaultWebPLossless: true, webPQuality: 75, jpegQuality: 80
        ) == nil)

        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("DropPipelineResize-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        func writeJPEG(named name: String, width: Int, height: Int) throws -> URL {
            let space = CGColorSpaceCreateDeviceRGB()
            let ctx = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                                space: space, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
            ctx.setFillColor(red: 0.25, green: 0.5, blue: 0.75, alpha: 1)
            ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
            let image = ctx.makeImage()!
            let url = dir.appendingPathComponent(name)
            let dest = try #require(CGImageDestinationCreateWithURL(url as CFURL, UTType.jpeg.identifier as CFString, 1, nil))
            CGImageDestinationAddImage(dest, image, nil)
            #expect(CGImageDestinationFinalize(dest))
            return url
        }

        // 2. Real `defaultResize` shrinks a 2400x1200 JPEG and reports `.jpeg`, while skipping an 800x600 JPEG.
        let largeJPEG = try writeJPEG(named: "photo-large.jpg", width: 2400, height: 1200)
        let smallJPEG = try writeJPEG(named: "photo-small.jpg", width: 800, height: 600)

        let resizedLarge = try #require(await DropPipelineExecutor.defaultResize(url: largeJPEG, maxPixelSize: 1920))
        #expect(resizedLarge.image.width == 1920)
        #expect(resizedLarge.image.height == 960)
        #expect(resizedLarge.sourceType?.conforms(to: .jpeg) == true)

        let skippedSmall = await DropPipelineExecutor.defaultResize(url: smallJPEG, maxPixelSize: 1920)
        #expect(skippedSmall == nil)

        // 3. Running Resize + Same Format on a JPEG passes `.jpeg(quality:)` to `optimizeImage`, never `.smaller` (PNG).
        let outDir = dir.appendingPathComponent("encoded", isDirectory: true)
        try FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)
        let resizedOut = try makeTempFile(named: "photo-large.jpg", byteCount: Int(max(1, resizedLarge.originalBytes / 2)), in: outDir)
        let recorder = Recorder()
        let pipeline = DropPipeline(name: "Shrink Same Format", resize: .px1920, format: .same, finish: .saveBeside)
        let executor = DropPipelineExecutor(
            defaultWebPLossless: { true },
            webPQuality: { 75 },
            jpegQuality: { 82 },
            effort: { .balanced },
            defaultExportFolder: { dir },
            resizeImage: { url, maxEdge in
                await DropPipelineExecutor.defaultResize(url: url, maxPixelSize: maxEdge)
            },
            optimizeFile: { _, _, _ in
                Issue.record("Expected optimizeImage for oversized JPEG")
                return .original(largeJPEG)
            },
            optimizeImage: { _, _, target, _ in
                if case .jpeg(let q) = target {
                    recorder.log("encode:jpeg:\(q)")
                } else {
                    recorder.log("encode:other")
                }
                return .synthetic(
                    url: resizedOut,
                    outcome: .converted,
                    originalByteCount: resizedLarge.originalBytes,
                    resultByteCount: Int64(max(1, resizedLarge.originalBytes / 2)),
                    source: resizedLarge.sourceIdentity,
                    output: FileIdentity(resizedOut)
                )
            },
            recognizeText: { _ in nil },
            saveFile: { result, original, _, _, replacing, folder in
                recorder.recordSave(result: result, original: original, replacing: replacing, folder: folder)
                return .saved(result)
            },
            copyFiles: { _ in },
            copyText: { _ in },
            uploadFiles: { _, _, _ in (0, false) },
            canShareGallery: { _ in false }
        )

        let run = DropPipelineRun(files: [largeJPEG], pipeline: pipeline, executor: executor)
        run.start()
        await waitUntilSettled(run)

        #expect(recorder.events == ["encode:jpeg:82"])
        #expect(run.rows[0].status == .done)
        #expect(run.rows[0].primaryResult?.outcome == .optimized)
        #expect(recorder.saves.count == 1)
    }

    @MainActor
    @Test func convertToJPEGSkipsTransparentPNGAndReplacesOpaquePNG() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("DropPipelineCleanJPEG-\(UUID().uuidString)")
        let retiredDir = dir.appendingPathComponent("retired", isDirectory: true)
        let encodedDir = dir.appendingPathComponent("encoded", isDirectory: true)
        try FileManager.default.createDirectory(at: retiredDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: encodedDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        func writePNG(named name: String, alpha: CGFloat, includeAlphaChannel: Bool) throws -> URL {
            let width = 64, height = 64
            let space = CGColorSpaceCreateDeviceRGB()
            let bitmapInfo: UInt32 = includeAlphaChannel
                ? CGImageAlphaInfo.premultipliedLast.rawValue
                : CGImageAlphaInfo.noneSkipLast.rawValue
            let ctx = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                                space: space, bitmapInfo: bitmapInfo)!
            ctx.clear(CGRect(x: 0, y: 0, width: width, height: height))
            ctx.setFillColor(red: 0.2, green: 0.4, blue: 0.8, alpha: alpha)
            if alpha < 1 {
                // Leave a transparent margin around a centered shape (like a window-shadow screenshot).
                ctx.fill(CGRect(x: 12, y: 12, width: 40, height: 40))
            } else {
                ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
            }
            let image = ctx.makeImage()!
            let url = dir.appendingPathComponent(name)
            let dest = try #require(CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil))
            CGImageDestinationAddImage(dest, image, nil)
            #expect(CGImageDestinationFinalize(dest))
            return url
        }

        let transparentPNG = try writePNG(named: "window-shadow.png", alpha: 0.6, includeAlphaChannel: true)
        let opaquePNG = try writePNG(named: "opaque-shot.png", alpha: 1.0, includeAlphaChannel: false)
        let opaqueRGBAPNG = try writePNG(named: "opaque-rgba.png", alpha: 1.0, includeAlphaChannel: true)

        // Real transparency detector: detects transparent pixels, does not falsely skip opaque RGBA PNGs.
        #expect(await DropPipelineExecutor.defaultHasTransparency(url: transparentPNG))
        #expect(!(await DropPipelineExecutor.defaultHasTransparency(url: opaquePNG)))
        #expect(!(await DropPipelineExecutor.defaultHasTransparency(url: opaqueRGBAPNG)))

        let transparentBefore = try Data(contentsOf: transparentPNG)
        let opaqueBytes = try Data(contentsOf: opaquePNG).count
        let smallerJPEG = try makeTempFile(named: "opaque-shot.jpg", byteCount: max(1, opaqueBytes / 2), in: encodedDir)
        let convertJPEG = try #require(DropPipeline.builtInPresets.first { $0.id == DropPipeline.convertJPEGID })
        #expect(convertJPEG.skipTransparentImages)

        let recorder = Recorder()
        let executor = DropPipelineExecutor(
            defaultWebPLossless: { true },
            webPQuality: { 75 },
            jpegQuality: { 75 },
            effort: { .balanced },
            defaultExportFolder: { dir },
            resizeImage: { _, _ in nil },
            hasTransparency: { url in
                await DropPipelineExecutor.defaultHasTransparency(url: url)
            },
            optimizeFile: { url, _, _ in
                recorder.log("encode:\(url.lastPathComponent)")
                return .synthetic(
                    url: smallerJPEG,
                    outcome: .converted,
                    originalByteCount: Int64(opaqueBytes),
                    resultByteCount: Int64(max(1, opaqueBytes / 2)),
                    source: FileIdentity(url),
                    output: FileIdentity(smallerJPEG)
                )
            },
            optimizeImage: { _, _, _, _ in nil },
            recognizeText: { _ in nil },
            saveFile: { result, original, sourceID, outputID, replacing, folder in
                recorder.recordSave(result: result, original: original, replacing: replacing, folder: folder)
                return ShelfFileSave.save(
                    result,
                    of: original,
                    identity: sourceID,
                    outputIdentity: outputID,
                    replacing: replacing,
                    in: folder,
                    retire: { victim in
                        let retired = retiredDir.appendingPathComponent(victim.lastPathComponent)
                        try FileManager.default.moveItem(at: victim, to: retired)
                        return retired
                    }
                )
            },
            copyFiles: { _ in },
            copyText: { _ in },
            uploadFiles: { _, _, _ in (0, false) },
            canShareGallery: { _ in false }
        )

        // 1. Mixed batch: transparent PNG is left untouched; opaque PNG is replaced with JPEG.
        let mixedRun = DropPipelineRun(files: [transparentPNG, opaquePNG], pipeline: convertJPEG, executor: executor)
        mixedRun.start()
        await waitUntilSettled(mixedRun)

        #expect(recorder.events == ["encode:opaque-shot.png"])
        #expect(recorder.saves.count == 1)
        #expect(recorder.saves[0].original == opaquePNG)
        #expect(recorder.saves[0].replacing)

        #expect(mixedRun.rows[0].skippedForTransparency)
        #expect(mixedRun.rows[0].status == .keptOriginal("Skipped · Has transparency"))
        #expect(FileManager.default.fileExists(atPath: transparentPNG.path))
        #expect(try Data(contentsOf: transparentPNG) == transparentBefore)

        let replacedJPEG = dir.appendingPathComponent("opaque-shot.jpg")
        #expect(mixedRun.rows[1].status == .done)
        #expect(FileManager.default.fileExists(atPath: replacedJPEG.path))
        #expect(!FileManager.default.fileExists(atPath: opaquePNG.path))
        #expect(FileManager.default.fileExists(atPath: retiredDir.appendingPathComponent("opaque-shot.png").path))
        if case .completed(let summary) = mixedRun.phase {
            #expect(!summary.isFailure)
            #expect(summary.savedURLs == [replacedJPEG])
            #expect(summary.detail.contains("1 transparent skipped"))
        } else {
            Issue.record("Expected completed phase, got \(mixedRun.phase)")
        }

        // 2. Transparent-only batch: explicitly states the transparent image was skipped and left untouched.
        let transparentOnlyRun = DropPipelineRun(files: [transparentPNG], pipeline: convertJPEG, executor: executor)
        transparentOnlyRun.start()
        await waitUntilSettled(transparentOnlyRun)

        if case .completed(let summary) = transparentOnlyRun.phase {
            #expect(!summary.isFailure)
            #expect(summary.title == "Skipped Transparent Image")
            #expect(summary.detail.contains("transparency"))
            #expect(summary.savedURLs.isEmpty)
        } else {
            Issue.record("Expected completed phase, got \(transparentOnlyRun.phase)")
        }
    }
}

import Foundation
import AppKit
import ImageIO

@main enum OptimizerBenchmark {
    static let clock = ContinuousClock()
    static func ms(_ start: ContinuousClock.Instant) -> String {
        let d = (clock.now - start).components
        return String(format: "%.3f", Double(d.seconds) * 1000 + Double(d.attoseconds) / 1e15)
    }

    /// `yardstick <folder>`: each image in the folder through the shelf's Optimize and To WebP, as a drop runs them with
    /// Settings › Optimize's defaults, beside Clop's results for it when they sit next to it as `<name>.clop.jpg` (or
    /// `.png`) and `<name>.clop.webp`. Prints a Markdown table. For local folders only: real photos stay out of git.
    static func yardstick(folder: URL) async throws {
        let names = try FileManager.default.contentsOfDirectory(atPath: folder.path).sorted()
        let files = names.filter { !$0.hasPrefix(".") && !$0.contains(".clop.")
            && ["jpg", "jpeg", "png", "heic", "webp"].contains(($0 as NSString).pathExtension.lowercased()) }
        func size(_ bytes: Int64) -> String { ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file) }
        func cell(_ bytes: Int64?, of original: Int64) -> String {
            guard let bytes else { return "—" }
            return "\(size(bytes)) (\(ImageOptimizationResult.saving(from: original, to: bytes)))"
        }
        print("| File | Original | Sukusho Optimize | Clop, same format | Sukusho To WebP | Clop WebP |")
        print("|---|---|---|---|---|---|")
        for name in files {
            let file = folder.appending(path: name)
            let original = FileIdentity(file)?.byteCount ?? 0
            var made: [String] = []
            for format in [ShelfOptimization.Format.same, .webP] {
                let start = clock.now
                let shelf = ShelfOptimization(files: [file], format: format, optimizer: .shared, effort: OptimizePreferences.effort) { $0.target }
                while shelf.isWorking { try await Task.sleep(for: .milliseconds(2)) }
                let time = String(format: "%.2f s", Double(ms(start))! / 1000)
                let result = shelf.rows[0].result
                if let result, [.optimized, .converted].contains(result.outcome) {
                    made.append("\(cell(result.resultByteCount, of: original)), \(result.isReencoded ? "re-encoded" : result.url.pathExtension), \(time)")
                } else {
                    made.append("kept original (\(shelf.rows[0].largerFormat != nil ? "larger" : "\(result?.outcome ?? .timedOut)")), \(time)")
                }
                shelf.discard()
            }
            let stem = folder.appending(path: (name as NSString).deletingPathExtension).path
            let clopSame = ["jpg", "jpeg", "png"].lazy.compactMap { FileIdentity(URL(fileURLWithPath: "\(stem).clop.\($0)"))?.byteCount }.first
            let clopWebP = FileIdentity(URL(fileURLWithPath: "\(stem).clop.webp"))?.byteCount
            print("| \(name) | \(size(original)) | \(made[0]) | \(cell(clopSame, of: original)) | \(made[1]) | \(cell(clopWebP, of: original)) |")
        }
    }

    static func waitForMark(_ url: URL, seconds: Int) async throws -> Bool {
        let until = clock.now + .seconds(seconds)
        while OptimizedMark.originalBytes(of: url) == nil && clock.now < until {
            try await Task.sleep(for: .milliseconds(10))
        }
        return OptimizedMark.isCurrent(url)
    }

    static func main() async throws {
        let home = URL(filePath: ProcessInfo.processInfo.environment["CFFIXED_USER_HOME"]!).standardizedFileURL.path + "/"
        precondition(ScreenshotHistoryStore.historyDirectory.standardizedFileURL.path.hasPrefix(home))
        precondition(ImageOptimizer.shared.outputDirectory.standardizedFileURL.path.hasPrefix(home))
        precondition(Bundle.main.bundleIdentifier == nil && FileManager.default.isExecutableFile(atPath: ImageOptimizer.shared.toolsDirectory.appending(path: "oxipng").path))
        let args = Array(CommandLine.arguments.dropFirst())
        let input = URL(fileURLWithPath: args[1])
        let optimizer = ImageOptimizer.shared
        if args[0] == "copy-races" { try await checkCopyRaces(input); return }
        if args[0] == "trash-race" { try await checkTrashRace(input); return }
        if args[0] == "convert-races" { try await checkConvertRaces(input); return }
        if args[0] == "library-photo" { try await checkLibraryPhoto(input); return }
        if args[0] == "yardstick" { try await yardstick(folder: input); return }
        if args[0] == "sheet" {
            var timing = ImageConversion.PreviewTiming()
            let start = clock.now
            let delay = timing.nextDelay()
            if delay > .zero { try await Task.sleep(for: delay) }
            let eligible = ms(start)
            let result = try await optimizer.optimize(input, to: .webP(quality: nil))
            defer { result.discard() }
            print("sheet", eligible, ms(start), result.outcome, FileIdentity(result.url)!.digest)
            precondition(delay == .zero && timing.nextDelay() == .milliseconds(250) && timing.nextDelay() == .milliseconds(250))
            return
        }
        if ["marked", "marked-tiff", "check-marked"].contains(args[0]) {
            let file = FileManager.default.homeDirectoryForCurrentUser.appending(path: "copied.png")
            try FileManager.default.copyItem(at: input, to: file)
            OptimizedMark.set(FileIdentity(file)!.byteCount * 2, on: file, effort: .balanced)
            let board = NSPasteboard.withUniqueName()
            defer { board.releaseGlobally() }
            let copier = OptimizedImageCopy()
            let tiff = args[0] == "marked-tiff"
            func item(_ file: URL) async throws -> NSPasteboardItem {
                try await ScreenshotClipboardImage.item(from: file, dataType: .png, includeTIFF: tiff)
            }
            for _ in 0..<3 {
                board.clearContents()
                let start = clock.now
                var madeCandidate = false
                let candidate = CaptureOptimizer.firstCopy(file)
                let (action, swap) = try await copier.copyNow(to: board, first: {
                    let x = try await item(file)
                    return .init(item: x, key: await OptimizedImageCopy.key(of: x))
                }, smaller: {
                    guard let smaller = await candidate(nil) else { return nil }
                    madeCandidate = true
                    precondition(smaller.result == nil)
                    return .init(item: try! await item(smaller.file), source: smaller.source, output: smaller.output)
                })
                let first = ms(start)
                let swapped = await swap?.value
                print("marked", tiff, first, ms(start), madeCandidate)
                precondition(action == .written && swapped == false)
                let original = try Data(contentsOf: file)
                precondition(board.data(forType: .png) == original)
                if args[0] == "check-marked" { precondition(!madeCandidate) }
            }
            return
        }
        if args[0] == "paths" {
            for (label, target): (String, ImageOptimizationTarget) in [
                ("same", .lossless), ("webp", .webP(quality: nil)), ("qwebp", .webP(quality: 80)), ("jpeg", .jpeg(quality: 80)),
            ] {
                let start = clock.now
                let result = try await optimizer.optimize(input, to: target)
                defer { result.discard() }
                print(label, input.lastPathComponent, ms(start), result.outcome, result.resultByteCount, FileIdentity(result.url)!.digest)
                if case .failed = result.outcome { throw CocoaError(.fileReadCorruptFile) }
                if args.count == 3 {
                    let dest = URL(fileURLWithPath: args[2]).appending(path: input.lastPathComponent + "-" + label + "." + result.url.pathExtension)
                    try FileManager.default.copyItem(at: result.url, to: dest)
                }
            }
            return
        }
        if args[0] == "shelf" {
            // The shelf as a drop runs it: Settings › Optimize's targets (`Format.target`), from this run's fresh defaults.
            let format: ShelfOptimization.Format = args.count > 2 && args[2] == "webp" ? .webP : args.count > 2 && args[2] == "jpeg" ? .jpeg : .same
            let start = clock.now
            let shelf = ShelfOptimization(files: [input], format: format, optimizer: optimizer, effort: OptimizePreferences.effort) { $0.target }
            while shelf.isWorking { try await Task.sleep(for: .milliseconds(2)) }
            let result = shelf.rows[0].result
            let larger = shelf.rows[0].largerFormat != nil
            print("shelf", format, ms(start), larger ? "larger, kept original" : "\(result!.outcome)", result?.resultByteCount ?? 0,
                  result?.url.pathExtension ?? "", result.flatMap { FileIdentity($0.url)?.digest } ?? "")
            if args.count > 3, let result, result.url != input {
                try FileManager.default.copyItem(at: result.url, to: URL(fileURLWithPath: args[3]))
            }
            shelf.discard()
            return
        }
        precondition(OptimizePreferences.newCaptures && OptimizePreferences.quietEffort == .balanced)
        let store = ScreenshotHistoryStore.shared
        let start = clock.now
        if ["scroll", "scroll-oracle"].contains(args[0]) {
            let url = try store.prepareUniqueHistoryURL()
            try FileManager.default.copyItem(at: input, to: url)
            store.registerImportedScreenshot(at: url, pixelSize: ScreenshotImageLoader.imageSize(at: input)!)
            let marked = try await waitForMark(url, seconds: args[0] == "scroll" ? 30 : 5)
            print("scroll", ms(start), marked, FileIdentity(url)!.digest)
            if args[0] == "scroll" { precondition(marked) }
            return
        }
        let url = store.importScreenshot(from: input)
        precondition(store.isHistoryURL(url))
        switch args[0] {
        case "background":
            let ready = try await waitForMark(url, seconds: 30)
            precondition(ready)
            print("background", ms(start), FileIdentity(url)!.byteCount, FileIdentity(url)!.digest)
            let copied = clock.now
            let candidate = await CaptureOptimizer.firstCopy(url)(nil)
            precondition(candidate?.source == nil && candidate?.result == nil)
            print("marked-copy-candidate", ms(copied), candidate?.saving ?? "none")
        case "early", "during":
            if args[0] == "during" { try await Task.sleep(for: .milliseconds(2100)) }
            let copied = clock.now
            let candidate = await CaptureOptimizer.firstCopy(url)(nil)
            precondition(candidate?.output == FileIdentity(url)?.digest && candidate?.result == nil && OptimizedMark.isCurrent(url))
            print("joined-copy", ms(copied), ms(start), candidate!.saving)
        case "idle", "close":
            CaptureLibraryOpenEditors.add(url)
            let edited = try store.commitAnnotations(displayURL: url, baseURL: url, renderedURL: input,
                                                     document: .init(shapes: [], background: .init()))
            try await Task.sleep(for: .seconds(3))
            precondition(!OptimizedMark.isCurrent(edited))
            if args[0] == "close" { CaptureLibraryOpenEditors.remove(edited) }
            let ready = try await waitForMark(edited, seconds: args[0] == "idle" ? 80 : 30)
            precondition(ready)
            print(args[0], ms(start), FileIdentity(edited)!.digest)
        default: fatalError("Unknown workload")
        }
    }
}

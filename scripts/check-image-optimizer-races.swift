import AppKit
import Foundation

extension OptimizerBenchmark {
    /// Library Optimize on a packed photo (`library-photo <photo.jpg>`), in the app's code: the background pass for a
    /// new capture stays lossless; Optimize re-encodes once the capture as captured is kept; the same quality again
    /// changes nothing, and another quality starts from the kept original; Revert to Original… brings the photo back
    /// byte for byte, for an edited capture too. Settings are the defaults, as the owner has them, apart from the JPEG
    /// quality changes, which are put back.
    static func checkLibraryPhoto(_ input: URL) async throws {
        precondition(OptimizePreferences.optimize == .smaller(jpegQuality: 75) && OptimizePreferences.jpeg == .jpeg(quality: 75)
                     && OptimizePreferences.webP == .webP(quality: nil, photoQuality: 75))
        let store = ScreenshotHistoryStore.shared
        let photo = try Data(contentsOf: input)
        func pixels(_ url: URL) -> Data {
            let image = CGImageSourceCreateImageAtIndex(CGImageSourceCreateWithURL(url as CFURL, nil)!, 0, nil)!
            return image.dataProvider!.data! as Data
        }
        func optimize(_ url: URL) async -> CaptureOptimizer.Outcome {
            await CaptureOptimizer.optimizeInPlace(url, effort: OptimizePreferences.effort, target: OptimizePreferences.optimize)
        }

        func bytes(_ url: URL) -> Data? { try? Data(contentsOf: url) }

        let defaults = UserDefaults.standard, qualityKey = OptimizePreferences.jpegQualityKey
        func describe(_ outcome: CaptureOptimizer.Outcome) -> String {
            switch outcome {
            case .optimized(let result): "optimized \(result.sizeSummary), re-encoded: \(result.isReencoded)"
            case .alreadyOptimized: "already optimized"
            case .failed(let reason): "failed: \(reason)"
            }
        }

        // A new capture: its background pass keeps every pixel, and its note doesn't stop Optimize.
        let url = store.importScreenshot(from: input)
        precondition(store.isHistoryURL(url) && ["jpg", "jpeg"].contains(url.pathExtension.lowercased()))
        let marked = try await waitForMark(url, seconds: 30)
        precondition(marked && pixels(url) == pixels(input) && OptimizedMark.reencode(of: url) == nil)

        // Sol's round-1 case: at quality 100 no re-encode is worth keeping, and that doesn't stop one at 75.
        defaults.set(100.0, forKey: qualityKey)
        let at100 = await optimize(url)
        if case .optimized(let result) = at100 { precondition(!result.isReencoded) }
        precondition(OptimizedMark.reencode(of: url) == .init(quality: 100, source: nil) && pixels(url) == pixels(input))
        print("library-photo at 100:", describe(at100))
        defaults.removeObject(forKey: qualityKey)
        let start = clock.now
        guard case .optimized(let result) = await optimize(url) else { fatalError("Library Optimize didn't re-encode the photo") }
        let kept = ScreenshotHistoryStore.originalImageURL(for: url)
        print("library-photo optimize", ms(start), "ms", result.sizeSummary, "re-encoded:", result.isReencoded)
        precondition(result.isReencoded && Double(FileIdentity(url)!.byteCount) <= 0.6 * Double(photo.count))
        precondition(bytes(kept) == photo && ScreenshotHistoryStore.keepsDifferentOriginal(for: url))
        precondition(OptimizedMark.reencode(of: url) == .init(quality: 75, source: FileIdentity(kept)?.digest))
        let at75 = FileIdentity(url)

        // The same quality again does nothing.
        guard case .alreadyOptimized = await optimize(url) else { fatalError("A second Optimize changed the photo") }
        precondition(FileIdentity(url) == at75)

        // Another quality starts from the kept original, never from the re-encode: at 90 the file is the original's own
        // re-encode at 90, and back at 75 it is the first result again, byte for byte.
        defaults.set(90.0, forKey: qualityKey)
        let direct = try await ImageOptimizer.shared.optimize(kept, to: .smaller(jpegQuality: 90))
        precondition(direct.isReencoded)
        let at90 = await optimize(url)
        guard case .optimized(let result90) = at90, result90.isReencoded, FileIdentity(url) == direct.output else {
            fatalError("Optimize at 90 didn't re-encode from the original: \(describe(at90))")
        }
        direct.discard()
        defaults.removeObject(forKey: qualityKey)
        guard case .optimized = await optimize(url), FileIdentity(url) == at75, bytes(kept) == photo else {
            fatalError("Optimize back at 75 didn't re-encode from the original")
        }
        print("library-photo quality change: 90 then 75, each from the kept original;", describe(at90))

        // Without the note, the floor still keeps a re-encode from being re-encoded. The kept original stays as it was.
        let reencoded = pixels(url)
        OptimizedMark.clear(url)
        if case .optimized(let again) = await optimize(url) { precondition(!again.isReencoded) }
        precondition(pixels(url) == reencoded && bytes(kept) == photo)
        print("library-photo second optimize: not re-encoded, original kept as it was")

        // Revert to Original… is offered and brings the photo back, byte for byte.
        try store.revertToOriginal(displayURL: url)
        precondition(bytes(url) == photo && !ScreenshotHistoryStore.keepsDifferentOriginal(for: url))
        print("library-photo revert: byte for byte")

        // An edited capture: its render is re-encoded, the original kept at its first edit stays, and Revert brings that
        // back and removes the edits, as it does today.
        let capture = store.importScreenshot(from: input)
        let captureMarked = try await waitForMark(capture, seconds: 30)
        precondition(captureMarked)
        let rendered = FileManager.default.homeDirectoryForCurrentUser.appending(path: "rendered.jpg")
        let image = CGImageSourceCreateImageAtIndex(CGImageSourceCreateWithURL(input as CFURL, nil)!, 0, nil)!
        let context = CGContext(data: nil, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: 0,
                                space: image.colorSpace!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        context.setFillColor(CGColor(red: 1, green: 0, blue: 0, alpha: 1))
        context.fill(CGRect(x: 40, y: 40, width: 400, height: 200))
        let destination = CGImageDestinationCreateWithURL(rendered as CFURL, "public.jpeg" as CFString, 1, nil)!
        CGImageDestinationAddImage(destination, context.makeImage()!, [kCGImageDestinationLossyCompressionQuality: 0.95] as CFDictionary)
        precondition(CGImageDestinationFinalize(destination))
        let edited = try store.commitAnnotations(displayURL: capture, baseURL: capture, renderedURL: rendered,
                                                 document: .init(shapes: [], background: .init()))
        let editedOriginal = ScreenshotHistoryStore.originalImageURL(for: edited)
        precondition(store.hasEditDocument(for: edited) && bytes(editedOriginal) == photo)
        // The pass after editing keeps every pixel of the render.
        let editedMarked = try await waitForMark(edited, seconds: 30)
        precondition(editedMarked && pixels(edited) == pixels(rendered) && OptimizedMark.reencode(of: edited) == nil)
        guard case .optimized(let editedResult) = await optimize(edited), editedResult.isReencoded else {
            fatalError("Library Optimize didn't re-encode the edited photo")
        }
        precondition(bytes(editedOriginal) == photo)
        print("library-photo edited optimize", editedResult.sizeSummary)
        try store.revertToOriginal(displayURL: edited)
        precondition(bytes(edited) == photo && !store.hasEditDocument(for: edited)
                     && !FileManager.default.fileExists(atPath: ScreenshotHistoryStore.baseImageURL(for: edited).path))
        print("library-photo edited revert: byte for byte, edits removed")

        // Sol, confirmation 1: photo A is optimized at 75, then photo B of the same size is put in its place with no
        // edits. Optimize at 75 re-encodes B. At 35, the original slot still holds A, but the file shown came from B:
        // it is re-encoded from itself, never swapped back to A.
        let swapped = store.importScreenshot(from: input)
        let swappedMarked = try await waitForMark(swapped, seconds: 30)
        precondition(swappedMarked)
        guard case .optimized = await optimize(swapped) else { fatalError("Optimize didn't re-encode photo A") }
        try Data(contentsOf: rendered).write(to: swapped)
        guard case .optimized(let fromB) = await optimize(swapped), fromB.isReencoded else { fatalError("Optimize didn't re-encode photo B") }
        let shownB = FileManager.default.homeDirectoryForCurrentUser.appending(path: "shown-b.jpg")
        try FileManager.default.copyItem(at: swapped, to: shownB)
        let fromShown = try await ImageOptimizer.shared.optimize(shownB, to: .smaller(jpegQuality: 35))
        let fromA = try await ImageOptimizer.shared.optimize(ScreenshotHistoryStore.originalImageURL(for: swapped), to: .smaller(jpegQuality: 35))
        precondition(fromShown.isReencoded && fromA.isReencoded && fromShown.output != fromA.output)
        defaults.set(35.0, forKey: qualityKey)
        let at35 = await optimize(swapped)
        defaults.removeObject(forKey: qualityKey)
        guard case .optimized = at35, FileIdentity(swapped) == fromShown.output else {
            fatalError("Optimize at 35 didn't re-encode the file shown: \(describe(at35))")
        }
        fromShown.discard()
        fromA.discard()
        print("library-photo swapped photo: re-encoded from the file shown, not the original slot;", describe(at35))

        // Sol, confirmation 2: a `.jpe` import is a JPEG by its contents, so Optimize re-encodes it.
        let jpe = FileManager.default.homeDirectoryForCurrentUser.appending(path: "Photo.jpe")
        try FileManager.default.copyItem(at: input, to: jpe)
        let imported = store.importScreenshot(from: jpe)
        precondition(store.isHistoryURL(imported) && imported.pathExtension == "jpe")
        let importedMarked = try await waitForMark(imported, seconds: 30)
        precondition(importedMarked)
        let jpeOutcome = await optimize(imported)
        guard case .optimized(let jpeResult) = jpeOutcome, jpeResult.isReencoded,
              bytes(ScreenshotHistoryStore.originalImageURL(for: imported)) == photo else {
            fatalError("Optimize didn't re-encode the .jpe photo: \(describe(jpeOutcome))")
        }
        print("library-photo .jpe:", describe(jpeOutcome))
    }

    static func checkConvertRaces(_ input: URL) async throws {
        let first = ImageOptimizationTarget.webP(quality: nil), other = ImageOptimizationTarget.webP(quality: 80)
        let missing = FileManager.default.homeDirectoryForCurrentUser.appending(path: "missing.png")
        for mode in ["cancel", "choice-before-task", "late-success", "late-failure", "dismiss", "same-choice-again"] {
            let preview = ImageConversion.Preview()
            var selected = first
            let part = try await ImageOptimizer.shared.optimize(input, to: first)
            let late = try await ImageOptimizer.shared.optimize(mode == "late-failure" ? missing : input, to: first)
            precondition(part.outcome == .converted)
            if mode == "late-failure" {
                guard case .failed = late.outcome else { fatalError("Expected an encoder failure") }
            } else { precondition(late.outcome == .converted) }
            let (started, signalStart) = AsyncStream<Void>.makeStream()
            let (release, signalRelease) = AsyncStream<Void>.makeStream()
            var calls = 0
            let old = Task {
                await preview.convert([input, input, input], to: first, effort: .fast, isSelected: { selected == first }) { _, target, effort in
                    precondition(target == first && effort == .fast)
                    calls += 1
                    if calls == 1 { return part }
                    precondition(calls == 2)
                    signalStart.yield(); signalStart.finish()
                    // An encoder that has already passed its cancellation check can still return a file.
                    let gate = Task { for await _ in release { break } }
                    await gate.value
                    return late
                }
            }
            for await _ in started { break }
            var newer: ImageOptimizationResult?
            switch mode {
            case "cancel": old.cancel()
            case "choice-before-task": selected = other
            case "dismiss": preview.discard()
            default:
                selected = mode == "same-choice-again" ? first : other
                let requested = selected
                await preview.convert([input], to: requested, effort: .balanced, isSelected: { requested == selected })
                newer = preview.results.first
                precondition(newer?.outcome == .converted && preview.finishedTarget == requested)
            }
            signalRelease.yield(); signalRelease.finish()
            await old.value
            precondition(calls == 2 && preview.failure == nil)
            precondition(FileIdentity(part.url) == nil && FileIdentity(late.url) == nil)
            if let newer {
                precondition(preview.results.count == 1 && preview.results[0].url == newer.url
                             && FileIdentity(newer.url) == newer.output && preview.finishedTarget == selected)
            } else {
                precondition(preview.results.isEmpty && preview.finishedTarget == nil)
            }
            preview.discard()
            if let newer { precondition(FileIdentity(newer.url) == nil) }
            print("convert-race", mode, "passed")
        }
    }

    static func checkTrashRace(_ input: URL) async throws {
        let store = ScreenshotHistoryStore.shared
        let file = try store.prepareUniqueHistoryURL()
        try FileManager.default.copyItem(at: input, to: file)
        UserDefaults.standard.setVolatileDomain([OptimizePreferences.newCapturesKey: false], forName: UserDefaults.argumentDomain)
        store.registerImportedScreenshot(at: file, pixelSize: ScreenshotImageLoader.imageSize(at: input)!)
        let item = CaptureLibraryScanner.scan(history: store.items.map(CaptureLibraryHistorySnapshot.init),
                                              historyDirectory: ScreenshotHistoryStore.historyDirectory, excludingSessionPath: nil)
            .items.first { $0.fileURL.standardizedFileURL == file.standardizedFileURL }!
        let key = file.standardizedFileURL
        let original = FileIdentity(file)!
        let trash = FileManager.default.homeDirectoryForCurrentUser.appending(path: "deleted.png")
        for shouldFail in [true, false] {
            let result = try await ImageOptimizer.shared.optimize(file)
            precondition(result.outcome == .optimized && result.source == original)
            let (events, gate) = AsyncStream<Void>.makeStream()
            let resume = DispatchSemaphore(value: 0)
            let moving = Task {
                try await CaptureLibraryFiles.trash(item) { source in
                    gate.yield(); gate.finish()
                    guard resume.wait(timeout: .now() + 15) == .success else { throw POSIXError(.ETIMEDOUT) }
                    if shouldFail { throw POSIXError(.EACCES) }
                    try FileManager.default.moveItem(at: source, to: trash)
                    return trash
                }
            }
            for await _ in events { break } // the detached move owns the path but the original is still there
            let installation = CaptureOptimizer.finishInPlace(result, at: file, effort: .balanced, whileEditing: false)
            resume.signal()
            if case .failed = installation {} else { fatalError("Installed a result during Trash") }
            do {
                try await moving.value
                precondition(!shouldFail && FileIdentity(file) == nil && FileIdentity(trash) == original)
                store.removeTrashedItems(ids: item.historyIDs)
                precondition(store.item(for: file) == nil)
            } catch {
                precondition(shouldFail && FileIdentity(file) == original && !OptimizedMark.isCurrent(file))
            }
            precondition(!CaptureLibraryFiles.movingToTrash.contains(key) && FileIdentity(result.url) == nil)
        }
        print("trash-race: failed and successful moves protected")
    }

    /// Use a fixture that actually shrinks (the Retina workload). The oracle is main's copy-only
    /// behavior for scrolling: the production encoder at the requested effort on the original file.
    static func checkCopyRaces(_ input: URL) async throws {
        let store = ScreenshotHistoryStore.shared
        let raw = try Data(contentsOf: input)
        let oracle = try await ImageOptimizer.shared.optimize(input, effort: .balanced)
        defer { oracle.discard() }
        let expected = try Data(contentsOf: oracle.url)
        precondition(expected.count < raw.count)
        func effort(_ value: ImageOptimizationEffort) {
            UserDefaults.standard.setVolatileDomain([OptimizePreferences.effortKey: value.rawValue], forName: UserDefaults.argumentDomain)
        }
        for route in ["pending", "open", "during-read", "upgrade", "upgrade-during-read", "edited", "overtaken"] {
            effort(route == "upgrade" ? .fast : .balanced)
            let file = try store.prepareUniqueHistoryURL()
            try raw.write(to: file)
            store.registerImportedScreenshot(at: file, pixelSize: ScreenshotImageLoader.imageSize(at: input)!)
            if route == "open" { CaptureLibraryOpenEditors.add(file) }
            defer { if route == "open" { CaptureLibraryOpenEditors.remove(file) } }
            if route == "upgrade" {
                let ready = try await waitForMark(file, seconds: 30)
                precondition(ready && OptimizedMark.isCurrent(file, effort: .fast))
                effort(.balanced)
            }
            let ticket = CaptureOptimizer.firstCopy(file)
            let board = NSPasteboard.withUniqueName()
            defer { board.releaseGlobally() }
            let copier = OptimizedImageCopy()
            var read: Data?, candidateFile: URL?, temporary: ImageOptimizationResult?
            defer { temporary?.discard() }
            let (action, swap) = try await copier.copyNow(to: board, first: {
                let item = try await ScreenshotFileActions.clipboardItem(for: file)
                read = item.data(forType: .png)
                if ["during-read", "upgrade-during-read"].contains(route) {
                    if route == "upgrade-during-read" { effort(.fast) }
                    let ready = try await waitForMark(file, seconds: 30)
                    precondition(ready && read == raw)
                    effort(.balanced)
                }
                return .init(item: item, key: await OptimizedImageCopy.key(of: item))
            }, smaller: {
                guard let candidate = await ticket(read) else { return nil }
                temporary = candidate.result
                candidateFile = candidate.file
                if route == "edited" { try! raw.write(to: file) }  // between verified install and swap read
                let item = try! await ScreenshotFileActions.clipboardItem(for: candidate.file)
                if route == "overtaken" {
                    board.clearContents()
                    board.setString("newer copy", forType: .string)
                }
                return .init(item: item, source: candidate.source, output: candidate.output)
            })
            let swapped = await swap?.value
            precondition(action == .written)
            if route == "overtaken" {
                precondition(swapped == false && board.string(forType: .string) == "newer copy")
            } else {
                let edited = route == "edited"
                let data = board.data(forType: .png)
                let named = URL(string: board.string(forType: .fileURL)!)!
                let namedData = try Data(contentsOf: named)
                precondition(swapped == !edited && data == (edited ? raw : expected) && data == namedData)
                precondition(named.standardizedFileURL == (edited ? file : candidateFile!).standardizedFileURL)
                if route == "open" {
                    let unchanged = try Data(contentsOf: file)
                    precondition(temporary != nil && unchanged == raw)
                }
                if edited { precondition(!OptimizedMark.isCurrent(file)) }
            }
            print("copy-race", route, "passed")
        }
    }
}

// One star, kept by the capture (round 2026-12-09), against the app's own models and views, without the app: the star
// changes a clip makes reach its screenshot with one Undo step; the ⌃⌘V popup's ★ Saved, the Clipboard page, the clip
// inspector and Library › Saved's chips drawn to PNGs in Glass dark, Glass light and Classic dark; and the Library's
// scan timed on about 550 captures. Compiled with the app's sources by scripts/check-one-star.sh and run in a fresh
// home with harness-guard.c loaded (exit 7: a keychain or permission call was stopped). Windows are borderless and
// 30,000 pt off every display (exit 5: one touched a display). Nothing writes the pasteboard: the popup's pick is the
// screen check's. The Library window itself isn't hosted, since it makes its app a regular one and activates it: its
// Clipboard page and inspector are, at the widths the window gives them.

import AppKit
import AVFoundation
import SwiftUI
import UniformTypeIdentifiers

@main
struct CheckOneStar {
    struct Failure: Error, CustomStringConvertible { let description: String }

    /// Kept off every display, and turns the popup's search field down: with the caret in it, macOS puts a 500 × 500
    /// window of its own at a display's corner (render-command-palette.swift, 2026-11-24; seen here too).
    final class OffscreenWindow: NSWindow {
        override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect { frameRect }
        override func makeFirstResponder(_ responder: NSResponder?) -> Bool {
            if responder is NSText || responder is NSTextField { return false }
            return super.makeFirstResponder(responder)
        }
    }

    final class Box<T> { var value: Result<T, Error>? }

    nonisolated(unsafe) static var failures = 0

    static func check(_ ok: Bool, _ what: String) {
        print(ok ? "ok    \(what)" : "FAIL  \(what)")
        if !ok { failures += 1 }
    }

    static func require<T>(_ value: T?, _ what: String) throws -> T {
        guard let value else { throw Failure(description: what) }
        return value
    }

    static func wait(_ seconds: Double) { RunLoop.main.run(until: Date().addingTimeInterval(seconds)) }

    static func waitUntil(_ what: String, timeout: Double = 15, _ condition: () -> Bool) throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            if Date() > deadline { throw Failure(description: "Timed out: \(what)") }
            wait(0.05)
        }
    }

    /// Runs async work on the main actor while the run loop turns, as the app's would.
    static func run<T>(_ what: String, timeout: Double = 60, _ body: @escaping @MainActor () async throws -> T) throws -> T {
        let box = Box<T>()
        Task { @MainActor in
            do { box.value = .success(try await body()) } catch { box.value = .failure(error) }
        }
        try waitUntil(what, timeout: timeout) { box.value != nil }
        return try box.value!.get()
    }

    static func abortIfOnDisplay(_ step: String) {
        var count: UInt32 = 0
        CGGetActiveDisplayList(0, nil, &count)
        var displays = [CGDirectDisplayID](repeating: 0, count: Int(count))
        CGGetActiveDisplayList(count, &displays, &count)
        let screens = displays.map(CGDisplayBounds)
        let list = CGWindowListCopyWindowInfo([.optionAll], kCGNullWindowID) as? [[String: Any]] ?? []
        for info in list where (info[kCGWindowOwnerPID as String] as? Int32) == getpid() {
            guard let b = info[kCGWindowBounds as String] as? [String: CGFloat] else { continue }
            let frame = CGRect(x: b["X"] ?? 0, y: b["Y"] ?? 0, width: b["Width"] ?? 0, height: b["Height"] ?? 0)
            if frame.width > 0, screens.contains(where: { $0.intersects(frame) }) {
                print("ABORT: a window touched a display at \(step): \(frame)")
                exit(5)
            }
        }
    }

    // MARK: Fixtures

    /// A screenshot-like picture: a coloured bar and a title.
    static func picture(_ title: String, _ color: NSColor, to url: URL, width: Int = 1440, height: Int = 900) throws {
        let context = try require(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                            space: CGColorSpaceCreateDeviceRGB(),
                                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue), "No context")
        context.setFillColor(NSColor(white: 0.96, alpha: 1).cgColor)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        context.setFillColor(color.cgColor)
        context.fill(CGRect(x: 0, y: height - 120, width: width, height: 120))
        context.setFillColor(color.withAlphaComponent(0.35).cgColor)
        for row in 0..<5 { context.fill(CGRect(x: 90, y: height - 300 - row * 110, width: width - 180 - row * 140, height: 56)) }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
        (title as NSString).draw(at: NSPoint(x: 90, y: height - 230),
                                 withAttributes: [.font: NSFont.systemFont(ofSize: 64, weight: .bold), .foregroundColor: NSColor.black])
        NSGraphicsContext.restoreGraphicsState()
        let image = try require(context.makeImage(), "No image")
        let destination = try require(CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil), "No PNG")
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination) else { throw Failure(description: "PNG not written") }
    }

    /// One second of a picture, as a recording's movie.
    static func movie(from picture: URL, at url: URL) async throws {
        let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: 1440, AVVideoHeightKey: 900,
        ])
        writer.add(input)
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: nil)
        guard writer.startWriting() else { throw CocoaError(.fileWriteUnknown) }
        writer.startSession(atSourceTime: .zero)
        var buffer: CVPixelBuffer?
        CVPixelBufferCreate(kCFAllocatorDefault, 1440, 900, kCVPixelFormatType_32BGRA, nil, &buffer)
        guard let buffer,
              let source = CGImageSourceCreateWithURL(picture as CFURL, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else { throw CocoaError(.fileWriteUnknown) }
        CVPixelBufferLockBaseAddress(buffer, [])
        let context = CGContext(data: CVPixelBufferGetBaseAddress(buffer), width: 1440, height: 900, bitsPerComponent: 8,
                                bytesPerRow: CVPixelBufferGetBytesPerRow(buffer), space: CGColorSpaceCreateDeviceRGB(),
                                bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
        context?.draw(image, in: CGRect(x: 0, y: 0, width: 1440, height: 900))
        CVPixelBufferUnlockBaseAddress(buffer, [])
        for time in [0.0, 0.9] {
            while !input.isReadyForMoreMediaData { try await Task.sleep(for: .milliseconds(2)) }
            adaptor.append(buffer, withPresentationTime: CMTime(seconds: time, preferredTimescale: 600))
        }
        writer.endSession(atSourceTime: CMTime(seconds: 1, preferredTimescale: 600))
        input.markAsFinished()
        await writer.finishWriting()
        guard writer.status == .completed else { throw CocoaError(.fileWriteUnknown) }
    }

    static func imageClip(of url: URL, store: ClipboardHistoryStore, at date: Date) async throws -> String {
        let data = try Data(contentsOf: url)
        var capture = ClipboardCapture(kind: .image, hash: ClipboardPasteboardReader.digest(data))
        capture.image = data
        capture.imageExtension = "png"
        capture.libraryPath = url.standardizedFileURL.path
        capture.pixelWidth = 1440
        capture.pixelHeight = 900
        capture.byteSize = data.count
        capture.sourceBundleID = "com.apple.Safari"
        return try id(of: try await store.record(capture, at: date))
    }

    static func textClip(_ text: String, store: ClipboardHistoryStore, at date: Date, from app: String = "com.apple.Notes") async throws -> String {
        var capture = ClipboardCapture(kind: .text, hash: ClipboardPasteboardReader.digest(Data(text.utf8)))
        capture.text = text
        capture.byteSize = text.utf8.count
        capture.sourceBundleID = app
        return try id(of: try await store.record(capture, at: date))
    }

    static func id(of outcome: ClipboardHistoryStore.RecordOutcome) throws -> String {
        switch outcome {
        case .inserted(let id), .bumped(let id), .stacked(let id): return id
        }
    }

    // MARK: Drawing

    static func png<Content: View>(_ content: Content, size: CGSize, dark: Bool, to url: URL, settle: Double = 2) throws {
        let host = NSHostingView(rootView: content.frame(width: size.width, height: size.height))
        let window = OffscreenWindow(contentRect: NSRect(x: -30000, y: -30000, width: size.width, height: size.height),
                                     styleMask: [.borderless], backing: .buffered, defer: true)
        window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        window.ignoresMouseEvents = true
        window.hasShadow = false
        window.backgroundColor = dark ? NSColor(white: 0.12, alpha: 1) : NSColor(white: 0.93, alpha: 1)
        window.contentView = host
        window.orderBack(nil)
        abortIfOnDisplay("order in")
        let deadline = Date().addingTimeInterval(settle)
        while Date() < deadline {
            wait(0.05)
            abortIfOnDisplay("layout")
        }
        host.layoutSubtreeIfNeeded()
        let rep = try require(host.bitmapImageRepForCachingDisplay(in: host.bounds), "No bitmap")
        host.cacheDisplay(in: host.bounds, to: rep)
        window.orderOut(nil)
        window.contentView = nil
        try require(rep.representation(using: .png, properties: [:]), "No PNG").write(to: url)
    }

    static let themes: [(name: String, id: String, dark: Bool)] = [
        ("glass-dark", "glass-dark", true), ("glass-light", "glass-light", false), ("classic-dark", "classic-dark", true),
    ]

    static func apply(_ theme: (name: String, id: String, dark: Bool)) {
        let store = WindowAppearanceStore.shared
        store.preferences.app.theme.mode = theme.dark ? .dark : .light
        if theme.dark { store.preferences.app.theme.darkID = theme.id } else { store.preferences.app.theme.lightID = theme.id }
    }

    /// A Library page or inspector on the Library's own ground, as the window draws it with floating glass chrome.
    static func onLibraryGround<V: View>(_ view: V, glass: Bool) -> some View {
        view.environment(\.overGlassPicture, glass)
            .background { AnnotationEditorWorkspaceBackground().ignoresSafeArea() }
            .windowAppearance(.app)
    }

    static func popup(filter: ClipboardFilter, selecting pick: (ClipboardEntry) -> Bool = { _ in true }) -> some View {
        let presenter = ClipboardPopupPresenter.shared
        presenter.state.filter = filter
        presenter.state.query = ""
        presenter.state.selection = presenter.state.sections.flatMap(\.entries).first(where: pick)?.id
        return ClipboardPopupView(state: presenter.state, presenter: presenter).windowAppearance(.app)
    }

    // MARK: Undo

    /// Undoes everything there is to undo, turning the run loop after each step as the app would; the step count.
    static func undoAll(_ undo: UndoManager) -> Int {
        wait(0.3)
        var steps = 0
        while undo.canUndo, steps < 10 {
            undo.undo()
            steps += 1
            wait(0.6)
        }
        return steps
    }

    static func row(_ id: UUID) -> ScreenshotHistoryItem? { ScreenshotHistoryStore.shared.items.first { $0.id == id } }

    static func clip(_ id: String) -> ClipboardEntry? { ClipboardHistoryModel.shared.entries.first { $0.id == id } }

    static func main() throws {
        setvbuf(stdout, nil, _IONBF, 0)
        let home = ProcessInfo.processInfo.environment["ONE_STAR_HOME"] ?? ""
        let support = ScreendropStorage.applicationSupportDirectory.resolvingSymlinksInPath().path
        let isolated = URL(fileURLWithPath: home).resolvingSymlinksInPath().path
        let temporary = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().path
        guard home.hasPrefix("/private/tmp/"), support.hasPrefix(isolated + "/"), temporary.hasPrefix(isolated + "/") else {
            print("ABORT: Sukusho's storage or temporary folder isn't in the check's own home: \(support), \(temporary)")
            exit(5)
        }
        let output = URL(fileURLWithPath: CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "\(home)/renders")
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        NSApplication.shared.setActivationPolicy(.prohibited)
        NSApplication.shared.finishLaunching()
        FailureAlert.presenter = { message, _, _ in print("ALERT  \(message)") }
        let defaults = UserDefaults.standard
        defaults.set(true, forKey: ScreendropPreferences.clipboardHistoryEnabledKey)
        defaults.set(false, forKey: ScreendropPreferences.libraryReadsTextKey)
        defaults.set(false, forKey: ScreendropPreferences.libraryUsesIntelligenceKey)

        try ClipboardMonitor.shared.openStoreForChecks()
        let store = try require(ClipboardMonitor.shared.store, "No clipboard store")
        let history = ScreenshotHistoryStore.shared
        let library = CaptureLibraryModel.shared
        let clipboard = ClipboardHistoryModel.shared
        let now = Date()

        // Fixtures: three screenshots, a recording, a copy of the second screenshot and three text clips.
        let pictures = URL(fileURLWithPath: home).appendingPathComponent("pictures", isDirectory: true)
        try FileManager.default.createDirectory(at: pictures, withIntermediateDirectories: true)
        func shot(_ title: String, _ color: NSColor, app: String, window: String) throws -> ScreenshotHistoryItem {
            let file = pictures.appendingPathComponent("\(title).png")
            try picture(title, color, to: file)
            let url = history.importScreenshot(from: file, source: CaptureSource(bundleIdentifier: "com.apple.Safari", appName: app, windowTitle: window))
            return try require(history.item(for: url), "\(title) wasn't imported")
        }
        let pricing = try shot("Pricing page", .systemTeal, app: "Safari", window: "Pricing - Sukusho")
        let checkout = try shot("Checkout bug", .systemOrange, app: "Safari", window: "Checkout")
        let settings = try shot("Settings sheet", .systemPurple, app: "System Settings", window: "Displays")
        history.rename(id: checkout.id, to: "Checkout bug")
        history.rename(id: pricing.id, to: "Pricing page")
        let session = try RecordingSessionStore.createSession()
        let frame = pictures.appendingPathComponent("frame.png")
        try picture("Walkthrough", .systemIndigo, to: frame)
        try run("movie") { try await movie(from: frame, at: session.screenURL) }
        var manifest = CaptureManifest()
        manifest.duration = 1; manifest.pixelWidth = 1440; manifest.pixelHeight = 900
        try session.writeCaptureManifest(manifest)
        try session.updateProjectMetadata { $0.displayName = "Onboarding walkthrough" }
        _ = try run("import recording") { await history.importRecordingSession(session) }
        let recordingID = "recording:\(session.directoryURL.standardizedFileURL.path)"

        let ids = try run("clips") {
            // The copy of the screenshot that gets a star is the newest, so even the smallest window shows it first.
            (checkoutCopy: try await imageClip(of: checkout.url, store: store, at: now - 5),
             settingsCopy: try await imageClip(of: settings.url, store: store, at: now - 240),
             note: try await textClip("Standup notes: ship the one-star round, then Part B", store: store, at: now - 200),
             link: try await textClip("https://example.com/pricing", store: store, at: now - 100, from: "com.apple.Safari"),
             hex: try await textClip("#FF9F0A", store: store, at: now - 60, from: "com.figma.Desktop"))
        }
        library.refresh()
        clipboard.refresh()
        try waitUntil("the Library lists the fixtures") { library.hasLoaded && !library.isLoading && library.items.count == 4 }
        try waitUntil("history is linked") { clipboard.hasLoaded && clip(ids.checkoutCopy)?.capture != nil }
        check(clip(ids.checkoutCopy)?.capture?.id == checkout.id.uuidString, "a copy of a screenshot is linked to it")
        check(ClipboardList.title(of: try require(clip(ids.checkoutCopy), "copy")) == "Checkout bug",
              "a copy of a named screenshot is called by its name (bug 13)")

        // The empty ★ Saved, before anything is starred.
        for theme in themes {
            apply(theme)
            try png(popup(filter: .saved), size: ClipboardPopupPresenter.size, dark: theme.dark,
                    to: output.appendingPathComponent("popup-saved-empty-\(theme.name).png"))
        }

        // Star: two screenshots (one with no clip), the recording, and a text clip.
        let undo = UndoManager()
        library.savedUndoManager = undo
        _ = library.saveCaptures([], screenshots: [pricing.id, checkout.id])
        try waitUntil("the recording is listed") { library.items.contains { $0.id == recordingID } }
        _ = library.saveCaptures(library.items.filter { $0.id == recordingID })
        _ = try run("save the note") { try await store.moveToSaved(ids: [ids.note], at: now - 20) }
        clipboard.refresh()
        try waitUntil("the stars reach the popup") {
            clipboard.savedCaptures.count == 3 && clip(ids.note)?.isArchived == true && !library.isLoading
                && library.items.filter(\.isSaved).count == 3
        }
        ClipboardPopupPresenter.shared.state.filter = .saved
        let savedRows = ClipboardPopupPresenter.shared.state.visibleEntries
        print("ROWS  ★ Saved: \(savedRows.map { ClipboardList.title(of: $0) })")
        check(savedRows.count == 4, "★ Saved lists two screenshots, a recording and a clip, each once")
        check(!savedRows.contains { $0.id == ids.checkoutCopy }, "the copy of a starred screenshot isn't a row of its own")
        check(clip(ids.checkoutCopy)?.isSaved == true && clip(ids.checkoutCopy)?.pinnedAt == nil,
              "the copy shows its screenshot's star and has none of its own")

        for theme in themes {
            apply(theme)
            try png(popup(filter: .saved), size: ClipboardPopupPresenter.size, dark: theme.dark,
                    to: output.appendingPathComponent("popup-saved-\(theme.name).png"))
            try png(popup(filter: .saved) { $0.capture?.isVideo == true }, size: ClipboardPopupPresenter.size,
                    dark: theme.dark, to: output.appendingPathComponent("popup-saved-recording-\(theme.name).png"))
            // The Clipboard page with the copy of the starred screenshot selected: in the smallest Library window
            // (620 × 480, the inspector folded, a 210 pt sidebar) and a large one (1710 × 1040, its inspector open).
            clipboard.librarySelectionIDs = [ids.checkoutCopy]
            let glass = theme.id.hasPrefix("glass")
            try png(onLibraryGround(ClipboardLibraryPage(model: clipboard, cardWidth: 220, layout: .grid), glass: glass),
                    size: CGSize(width: 410, height: 428), dark: theme.dark,
                    to: output.appendingPathComponent("clipboard-page-smallest-\(theme.name).png"))
            try png(onLibraryGround(HStack(spacing: 0) {
                ClipboardLibraryPage(model: clipboard, cardWidth: 220, layout: .grid)
                Divider()
                ClipboardLibraryInspector(model: clipboard).frame(width: 280)
            }, glass: glass), size: CGSize(width: 1500, height: 988), dark: theme.dark,
                    to: output.appendingPathComponent("clipboard-page-largest-\(theme.name).png"))
            try png(onLibraryGround(ClipboardLibraryInspector(model: clipboard), glass: glass), size: CGSize(width: 280, height: 900),
                    dark: theme.dark, to: output.appendingPathComponent("clip-inspector-\(theme.name).png"))
            // On its Clips chip: a capture card asks whether Cloud is set up, which reads the keychain (the guard
            // stopped it). The chips are the same on every page. Their glass capsules are the window server's, which
            // draw nothing offscreen, so they're drawn as under Increase Contrast, with their opaque capsules.
            LibrarySavedModel.shared.filter = .clips
            try png(onLibraryGround(LibrarySavedPage(cardWidth: 200, layout: .grid).environment(\._colorSchemeContrast, .increased),
                                    glass: glass), size: CGSize(width: 900, height: 420),
                    dark: theme.dark, to: output.appendingPathComponent("saved-chips-\(theme.name).png"))
            LibrarySavedModel.shared.filter = .all
        }

        // One Undo step: starring a copy of an unstarred screenshot stars the screenshot alone.
        clipboard.refresh()
        try waitUntil("the second copy is linked") { clip(ids.settingsCopy)?.capture != nil }
        undo.removeAllActions()
        clipboard.moveToSaved([try require(clip(ids.settingsCopy), "settings copy")])
        try waitUntil("the screenshot is starred") { row(settings.id)?.librarySavedAt != nil }
        clipboard.refresh()
        wait(0.5)
        check(clip(ids.settingsCopy)?.pinnedAt == nil, "starring a copy never sets the clip's own mark")
        check(clip(ids.settingsCopy)?.isSaved == true, "the copy shows the star")
        let starSteps = undoAll(undo)
        check(starSteps == 1 && row(settings.id)?.librarySavedAt == nil, "one Undo takes the screenshot's star off (\(starSteps) step(s))")

        // A copy saved by an earlier build, of a starred screenshot: un-starring clears both, one Undo puts both back.
        let legacy = try run("an earlier build's saved copy") { () async throws -> String in
            let id = try await imageClip(of: pricing.url, store: store, at: now - 30)
            _ = try await store.moveToSaved(ids: [id], at: now - 25)
            return id
        }
        clipboard.refresh()
        try waitUntil("the old copy is linked") { clip(legacy)?.capture != nil && clip(legacy)?.isArchived == true }
        undo.removeAllActions()
        clipboard.removeFromSaved([try require(clip(legacy), "legacy copy")])
        try waitUntil("both stars are off") { row(pricing.id)?.librarySavedAt == nil && clip(legacy)?.isArchived == false }
        check(clip(legacy)?.isSaved == false, "the old copy shows no star")
        let legacySteps = undoAll(undo)
        clipboard.refresh()
        try? waitUntil("Undo is read back") { clip(legacy)?.isArchived == true }
        check(legacySteps == 1 && row(pricing.id)?.librarySavedAt != nil && clip(legacy)?.isArchived == true,
              "one Undo puts both stars back (\(legacySteps) step(s))")

        // Bug 14: Remove from Saved on a screenshot and a clip together takes both stars off, one Undo puts both back.
        let pricingCapture = LinkedCapture(id: pricing.id.uuidString, path: pricing.url.standardizedFileURL.path,
                                           savedAt: row(pricing.id)?.librarySavedAt)
        undo.removeAllActions()
        clipboard.removeFromSaved([try require(clip(ids.note), "note")], captures: [pricingCapture])
        try waitUntil("both stars are off") { row(pricing.id)?.librarySavedAt == nil && clip(ids.note)?.isArchived == false }
        let mixedSteps = undoAll(undo)
        clipboard.refresh()
        try? waitUntil("Undo is read back") { clip(ids.note)?.isArchived == true }
        check(mixedSteps == 1 && row(pricing.id)?.librarySavedAt != nil && clip(ids.note)?.isArchived == true,
              "a mixed Remove from Saved is one Undo step (\(mixedSteps) step(s))")

        // A busy Library (an export, an upload) refuses star changes, as its own menu greys them: a change that reaches
        // a screenshot changes nothing and says why; a clip of its own still stars.
        library.operationTitle = "Exporting…"
        undo.removeAllActions()
        clipboard.moveToSaved([try require(clip(ids.settingsCopy), "settings copy")])
        wait(0.5)
        check(row(settings.id)?.librarySavedAt == nil && clip(ids.settingsCopy)?.isArchived == false
                && clipboard.feedback.message == "Wait for the Library to finish, then try again.",
              "a busy Library: the copy's star stays off, and the popup says why")
        clipboard.moveToSaved([try require(clip(ids.link), "link")])
        try? waitUntil("the link is starred") { clip(ids.link)?.isArchived == true }
        check(clip(ids.link)?.isArchived == true, "a busy Library: a clip of its own still stars")
        library.operationTitle = nil
        _ = undoAll(undo)

        // The Library's scan on about 550 captures: what opening the popup starts, and what it never waits for.
        let filler = pictures.appendingPathComponent("filler.png")
        try picture("Filler", .systemGray, to: filler, width: 640, height: 400)
        for index in 0..<546 { _ = history.importScreenshot(from: filler, createdAt: now - Double(index) * 60) }
        let snapshots = history.items.map(CaptureLibraryHistorySnapshot.init)
        func ms(_ duration: Duration) -> Double {
            Double(duration.components.seconds) * 1000 + Double(duration.components.attoseconds) / 1e15
        }
        var scans: [Double] = []
        for _ in 0..<5 {
            let started = ContinuousClock.now
            let result = CaptureLibraryScanner.scan(history: snapshots, historyDirectory: ScreenshotHistoryStore.historyDirectory,
                                                    excludingSessionPath: nil)
            scans.append(ms(ContinuousClock.now - started))
            check(result.items.count == snapshots.count, "the scan lists \(result.items.count) captures")
        }
        scans.sort()
        let opened = ContinuousClock.now
        clipboard.popupWillOpen()
        let returned = ContinuousClock.now - opened
        try waitUntil("the refresh returns", timeout: 60) { !library.isLoading && library.items.count == snapshots.count }
        let filled = ContinuousClock.now - opened
        print("TIME  scan of \(snapshots.count) captures (\(snapshots.count - 1) screenshots, 1 recording): "
              + "median \(String(format: "%.1f", scans[2])) ms, range \(String(format: "%.1f", scans[0]))–\(String(format: "%.1f", scans[4])) ms")
        print("TIME  popupWillOpen returned in \(String(format: "%.1f", ms(returned))) ms; the Library's refresh, its 100 ms "
              + "coalescing included, filled in after \(String(format: "%.0f", ms(filled))) ms")

        // UserDefaults ignores the fresh home: empty this binary's own domain, which check-one-star.sh then removes.
        defaults.removePersistentDomain(forName: ProcessInfo.processInfo.processName)
        CFPreferencesAppSynchronize(ProcessInfo.processInfo.processName as CFString)
        print(failures == 0 ? "PASS: one star checks" : "FAIL: \(failures) check(s)")
        print("Renders in \(output.path)")
        exit(failures == 0 ? 0 : 1)
    }
}

// Small fixes (round 2026-12-09, part C), against the app's own models and views, without the app: Undo for the
// Library's Move to Trash (bug 16), Edit on a clip whose picture isn't its screenshot's any more (bug 15), and Trash
// from a preview card (bug 19); the Edit menu after a Library Trash and a like on a shared file drawn to PNGs in Glass
// dark and Glass light. Compiled with the app's sources by scripts/check-small-fixes.sh and run in a fresh home with
// harness-guard.c loaded (exit 7: a keychain or permission call was stopped). Every Trash goes to a folder in that
// home through CaptureLibraryFiles.moveToTrash, never to the Trash. Windows are borderless and 30,000 pt off every
// display (exit 5: one touched a display). Nothing writes the pasteboard. An NSMenu can't be drawn without putting it
// on a display, so the Edit menu is a stand-in, titled by the Library's own UndoManager.

import AppKit
import AVFoundation
import SwiftUI
import UniformTypeIdentifiers

@main
struct CheckSmallFixes {
    struct Failure: Error, CustomStringConvertible { let description: String }

    final class OffscreenWindow: NSWindow {
        override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect { frameRect }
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

    /// Whether the condition comes true within the time, turning the run loop meanwhile.
    static func eventually(timeout: Double = 10, _ condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            if Date() > deadline { return false }
            wait(0.05)
        }
        return true
    }

    static func waitUntil(_ what: String, timeout: Double = 15, _ condition: () -> Bool) throws {
        guard eventually(timeout: timeout, condition) else { throw Failure(description: "Timed out: \(what)") }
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

    static func exists(_ url: URL) -> Bool { FileManager.default.fileExists(atPath: url.path) }

    // MARK: Fixtures

    /// A screenshot-like picture: a coloured bar and a title.
    static func picture(_ title: String, _ color: NSColor, to url: URL, width: Int = 1440, height: Int = 900,
                        type: UTType = .png) throws {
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
        let destination = try require(CGImageDestinationCreateWithURL(url as CFURL, type.identifier as CFString, 1, nil), "No file")
        CGImageDestinationAddImage(destination, image, [kCGImageDestinationLossyCompressionQuality: 0.8] as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { throw Failure(description: "Picture not written") }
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

    /// A clip holding `picture`'s bytes, linked to the capture at `capture`, as a copy of a screenshot is.
    static func imageClip(_ picture: URL, of capture: URL, store: ClipboardHistoryStore, at date: Date) async throws -> String {
        let data = try Data(contentsOf: picture)
        var clip = ClipboardCapture(kind: .image, hash: ClipboardPasteboardReader.digest(data))
        clip.image = data
        clip.imageExtension = picture.pathExtension
        clip.libraryPath = capture.standardizedFileURL.path
        clip.pixelWidth = 1440
        clip.pixelHeight = 900
        clip.byteSize = data.count
        clip.sourceBundleID = "com.apple.Safari"
        switch try await store.record(clip, at: date) {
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

    static let themes: [(name: String, id: String, dark: Bool)] = [("glass-dark", "glass-dark", true), ("glass-light", "glass-light", false)]

    static func apply(_ theme: (name: String, id: String, dark: Bool)) {
        let store = WindowAppearanceStore.shared
        store.preferences.app.theme.mode = theme.dark ? .dark : .light
        if theme.dark { store.preferences.app.theme.darkID = theme.id } else { store.preferences.app.theme.lightID = theme.id }
    }

    static func onLibraryGround<V: View>(_ view: V) -> some View {
        view.environment(\.overGlassPicture, true)
            .background { AnnotationEditorWorkspaceBackground().ignoresSafeArea() }
            .windowAppearance(.app)
    }

    /// The app's Edit menu as AppKit fills it for the Library window, with Undo and Redo titled by its UndoManager.
    struct EditMenuStandIn: View {
        let undo: String
        let redo: String
        let canRedo: Bool

        var body: some View {
            let items: [(String, String, Bool, Bool)] = [
                (undo, "⌘Z", true, false), (redo, "⇧⌘Z", canRedo, false),
                ("Cut", "⌘X", false, true), ("Copy", "⌘C", false, false), ("Paste", "⌘V", false, false),
                ("Delete", "", false, false), ("Select All", "⌘A", true, false),
            ]
            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: 18) {
                    Text("Sukusho Dev").fontWeight(.semibold)
                    Text("File")
                    Text("Edit").padding(.horizontal, 7).padding(.vertical, 1)
                        .background(Color.primary.opacity(0.15), in: .rect(cornerRadius: 4))
                    Text("View")
                    Text("Window")
                    Text("Help")
                }
                .font(.system(size: 13))
                .padding(.horizontal, 14).frame(height: 26)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(.bar)
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(Array(items.enumerated()), id: \.offset) { index, item in
                        if item.3 { Divider().padding(.horizontal, 10).padding(.vertical, 5) }
                        let lit = index == 0
                        HStack {
                            Text(item.0)
                            Spacer()
                            Text(item.1).foregroundStyle(lit ? AnyShapeStyle(.white.opacity(0.85)) : AnyShapeStyle(.secondary))
                        }
                        .font(.system(size: 13))
                        .foregroundStyle(lit ? AnyShapeStyle(.white) : item.2 ? AnyShapeStyle(.primary) : AnyShapeStyle(.tertiary))
                        .padding(.horizontal, 10).padding(.vertical, 3)
                        .background(lit ? Color.accentColor : .clear, in: .rect(cornerRadius: 5))
                        .padding(.horizontal, 5)
                    }
                }
                .padding(.vertical, 5)
                .frame(width: 240)
                .background(Color(nsColor: .windowBackgroundColor), in: .rect(cornerRadius: 10))
                .overlay { RoundedRectangle(cornerRadius: 10).strokeBorder(Color(nsColor: .separatorColor), lineWidth: 0.5) }
                .shadow(color: .black.opacity(0.3), radius: 14, y: 6)
                .padding(.leading, 112)
                Text("After Move to Trash in the Library. The menu is a stand-in titled by the Library window's own UndoManager.")
                    .font(.system(size: 11)).foregroundStyle(.secondary)
                    .padding(.horizontal, 14).padding(.top, 18)
                Spacer()
            }
        }
    }

    static func main() throws {
        setvbuf(stdout, nil, _IONBF, 0)
        let home = ProcessInfo.processInfo.environment["SMALL_FIXES_HOME"] ?? ""
        let isolated = URL(fileURLWithPath: home).resolvingSymlinksInPath().path
        let support = ScreendropStorage.applicationSupportDirectory.resolvingSymlinksInPath().path
        let prompts = RecordingAgentPromptWriter.directoryURL().resolvingSymlinksInPath().path
        let temporary = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().path
        guard home.hasPrefix("/private/tmp/"), support.hasPrefix(isolated + "/"), prompts.hasPrefix(isolated + "/"),
              temporary.hasPrefix(isolated + "/") else {
            print("ABORT: Sukusho's storage, Agent Prompts or temporary folder isn't in the check's own home: "
                  + "\(support), \(prompts), \(temporary)")
            exit(5)
        }
        let output = URL(fileURLWithPath: CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "\(home)/renders")
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        NSApplication.shared.setActivationPolicy(.prohibited)
        NSApplication.shared.finishLaunching()
        FailureAlert.presenter = { message, _, _ in print("ALERT  \(message)") }

        // Every Trash goes to a folder of this home's, each file in a folder of its own as the Trash keeps names apart.
        let trash = URL(fileURLWithPath: home).appendingPathComponent("FixtureTrash", isDirectory: true)
        try FileManager.default.createDirectory(at: trash, withIntermediateDirectories: true)
        let toFixtureTrash: @Sendable (URL) throws -> URL? = { url in
            let destination = trash.appendingPathComponent(UUID().uuidString, isDirectory: true).appendingPathComponent(url.lastPathComponent)
            try FileManager.default.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
            try FileManager.default.moveItem(at: url, to: destination)
            return destination
        }
        CaptureLibraryFiles.moveToTrash = toFixtureTrash
        func inFixtureTrash(_ name: String) -> URL? {
            let folders = (try? FileManager.default.contentsOfDirectory(at: trash, includingPropertiesForKeys: nil)) ?? []
            return folders.map { $0.appendingPathComponent(name) }.first(where: exists)
        }

        let defaults = UserDefaults.standard
        defaults.set(true, forKey: ScreendropPreferences.clipboardHistoryEnabledKey)
        defaults.set(false, forKey: ScreendropPreferences.libraryReadsTextKey)
        defaults.set(false, forKey: ScreendropPreferences.libraryUsesIntelligenceKey)
        defaults.set(false, forKey: OptimizePreferences.newCapturesKey)    // a saved edit would rewrite the file meanwhile
        try ClipboardMonitor.shared.openStoreForChecks()
        let store = try require(ClipboardMonitor.shared.store, "No clipboard store")
        let history = ScreenshotHistoryStore.shared
        let library = CaptureLibraryModel.shared
        let clipboard = ClipboardHistoryModel.shared
        let now = Date()
        let pictures = URL(fileURLWithPath: home).appendingPathComponent("pictures", isDirectory: true)
        try FileManager.default.createDirectory(at: pictures, withIntermediateDirectories: true)
        func shot(_ title: String, _ color: NSColor) throws -> ScreenshotHistoryItem {
            let file = pictures.appendingPathComponent("\(title).png")
            try picture(title, color, to: file)
            let url = history.importScreenshot(from: file, source: CaptureSource(bundleIdentifier: "com.apple.Safari", appName: "Safari", windowTitle: title))
            let row = try require(history.item(for: url), "\(title) wasn't imported")
            history.rename(id: row.id, to: title)
            return row
        }
        func row(_ id: UUID) -> ScreenshotHistoryItem? { history.items.first { $0.id == id } }
        func card(_ id: String) -> CaptureLibraryItem? { library.items.first { $0.id == id } }
        func marks() -> String {
            (try? String(contentsOf: ScreendropStorage.applicationSupportDirectory.appendingPathComponent("library-saved.json"), encoding: .utf8)) ?? ""
        }

        // MARK: Bug 16: Undo for the Library's Move to Trash

        // An edited, named, tagged, starred and shared screenshot; a plain one whose file the Trash loses; a named,
        // tagged, starred and shared recording with a bug report that latest.json names.
        let edited = try shot("Checkout bug", .systemOrange)
        let marked = pictures.appendingPathComponent("Checkout bug, marked.png")
        try picture("Checkout bug, marked", .systemOrange, to: marked)
        _ = try history.commitAnnotations(displayURL: edited.url, baseURL: edited.url, renderedURL: marked, document: AnnotationDocument(
            shapes: [AnnoShape(x: 10, y: 20, kind: .magnifier(.init()))], background: AnnotationBackgroundSettings()))
        let companions = ScreenshotHistoryStore.companionURLs(for: edited.url).filter(exists)   // its edit, base and original
        history.setTag("bug", applied: true, ids: [edited.id])
        history.setTag("web", applied: true, ids: [edited.id])
        history.setLibraryCloudURL(id: edited.id, cloudURL: "https://worker.check.invalid/edited1")
        let plain = try shot("Plain note", .systemGray)

        let session = try RecordingSessionStore.createSession()
        let frame = pictures.appendingPathComponent("frame.png")
        try picture("Walkthrough", .systemIndigo, to: frame)
        try run("movie") { try await movie(from: frame, at: session.screenURL) }
        var manifest = CaptureManifest()
        manifest.duration = 1; manifest.pixelWidth = 1440; manifest.pixelHeight = 900
        try session.writeCaptureManifest(manifest)
        try session.updateProjectMetadata { $0.displayName = "Onboarding walkthrough"; $0.tags = ["demo"] }
        _ = try run("import recording") { await history.importRecordingSession(session) }
        let recordingRow = try require(history.items.first { $0.recordingSessionPath != nil }, "the recording's History row")
        history.setLibraryCloudURL(id: recordingRow.id, cloudURL: "https://worker.check.invalid/walk1")
        let recordingID = "recording:\(session.directoryURL.standardizedFileURL.path)"
        let promptsDirectory = try RecordingAgentPromptWriter.centralDirectory()
        let fileIdentity = try require(RecordingAgentPromptWriter.FileIdentity(session.directoryURL), "the recording's identity")
        let promptFolder = try run("bug report") {
            try await RecordingAgentPromptWriter.write(
                movie: session.screenURL, plan: RecordingAgentPromptPlan(title: "Onboarding walkthrough", timeline: .full(sourceDuration: 1), cues: [], words: [], capture: nil),
                to: promptsDirectory, name: "Onboarding walkthrough", recordingID: fileIdentity)
        }
        let latestURL = promptsDirectory.appendingPathComponent("latest.json")
        let latestBefore = try Data(contentsOf: latestURL)

        library.refresh()
        try waitUntil("the Library lists the fixtures") { library.hasLoaded && !library.isLoading && library.items.count == 3 }
        _ = library.saveCaptures(library.items.filter { $0.id != plain.id.uuidString })
        try waitUntil("the stars") { !library.isLoading && library.items.filter(\.isSaved).count == 2 }
        let editedBefore = try require(row(edited.id), "edited row")
        let recordingBefore = try require(card(recordingID), "the recording's card")
        let editedHadEdits = card(edited.id.uuidString)?.hasEdits ?? false
        let promptState = AgentPromptIndex.shared.state(for: recordingBefore)
        check(editedHadEdits && companions.count == 3 && editedBefore.librarySavedAt != nil && editedBefore.tags == ["bug", "web"] && recordingBefore.isSaved
                && recordingBefore.tags == ["demo"] && promptState == .current,
              "the fixtures are named, tagged, starred and shared, and the recording's bug report is current: "
                + "\(editedHadEdits) \(companions.count) \(editedBefore.librarySavedAt != nil) \(editedBefore.tags) \(recordingBefore.isSaved) \(recordingBefore.tags) \(String(describing: promptState))")

        let undo = UndoManager()
        library.savedUndoManager = undo
        let targets = [edited.id.uuidString, plain.id.uuidString, recordingID].compactMap(card)
        library.deleteConfirmed(targets.map(LibrarySavedCard.capture))
        try waitUntil("Move to Trash") { !library.isBusy }
        check(!exists(edited.url) && companions.allSatisfy { !exists($0) } && !exists(plain.url) && !exists(session.directoryURL)
                && !exists(promptFolder) && !exists(latestURL),
              "Move to Trash moves the screenshots, their edits, the recording and its bug report to the Trash")
        check(row(edited.id) == nil && row(recordingRow.id) == nil && !marks().contains(edited.id.uuidString),
              "and takes their History rows and stars with them")
        check(undo.canUndo && undo.undoMenuItemTitle == "Undo Move to Trash",
              "Edit › Undo Move to Trash is offered: \(undo.canUndo ? undo.undoMenuItemTitle : "nothing to undo")")

        // The Edit menu, then.
        let menuTitles = (undo: undo.undoMenuItemTitle, redo: undo.redoMenuItemTitle, canRedo: undo.canRedo)
        for theme in themes {
            apply(theme)
            try png(onLibraryGround(EditMenuStandIn(undo: menuTitles.undo, redo: menuTitles.redo, canRedo: menuTitles.canRedo)),
                    size: CGSize(width: 560, height: 330), dark: theme.dark,
                    to: output.appendingPathComponent("edit-menu-undo-move-to-trash-\(theme.name).png"))
        }

        // The Trash was emptied of one of them.
        if let lost = inFixtureTrash(plain.url.lastPathComponent) { try FileManager.default.removeItem(at: lost) }
        library.errorMessage = nil
        if undo.canUndo { undo.undo() }
        library.refresh()
        _ = eventually { !library.isLoading && card(edited.id.uuidString) != nil && card(recordingID) != nil }
        check(exists(edited.url) && companions.allSatisfy(exists), "Undo brings the screenshot and its edits back from the Trash")
        let editedAfter = row(edited.id)
        check(editedAfter == editedBefore && editedAfter?.displayName == "Checkout bug" && editedAfter?.tags == ["bug", "web"]
                && editedAfter?.librarySavedAt == editedBefore.librarySavedAt
                && editedAfter?.cloudURL == "https://worker.check.invalid/edited1" && marks().contains(edited.id.uuidString),
              "with its History row as it was: name, tags, star and cloud link")
        let editedCard = card(edited.id.uuidString)
        check(editedCard?.isSaved == true && editedCard?.hasEdits == true && editedCard?.customName == "Checkout bug",
              "and its Library card, starred and edited: \(String(describing: editedCard?.isSaved)) "
                + "\(String(describing: editedCard?.hasEdits)) \(editedCard?.customName ?? "no name")")
        let recordingAfter = card(recordingID)
        check(exists(session.directoryURL) && recordingAfter?.isSaved == true && recordingAfter?.tags == ["demo"]
                && recordingAfter?.customName == "Onboarding walkthrough" && row(recordingRow.id)?.cloudURL == "https://worker.check.invalid/walk1",
              "the recording comes back named, tagged, starred and shared")
        check(exists(promptFolder) && (try? Data(contentsOf: latestURL)) == latestBefore
                && recordingAfter.map { AgentPromptIndex.shared.state(for: $0) } == .current,
              "its bug report comes back, and latest.json names it again as it did")
        check(card(plain.id.uuidString) == nil && library.errorMessage?.contains("Plain note") == true,
              "a capture the Trash no longer has stays gone, and Undo says so: \(library.errorMessage ?? "no message")")
        check(undo.canRedo && undo.redoMenuItemTitle == "Redo Move to Trash",
              "Edit › Redo Move to Trash is offered: \(undo.canRedo ? undo.redoMenuItemTitle : "nothing to redo")")
        library.errorMessage = nil
        if undo.canRedo { undo.redo() }
        _ = eventually { !library.isBusy && !exists(edited.url) }
        check(!exists(edited.url) && !exists(session.directoryURL) && !exists(promptFolder) && row(edited.id) == nil && undo.canUndo,
              "Redo moves them, the bug report too, to the Trash again, and can be undone")
        // This time the Trash lost one of the screenshot's edit files and the recording's bug report.
        let lostCompanion = try require(companions.last, "an edit file")
        for name in [lostCompanion.lastPathComponent, promptFolder.lastPathComponent] {
            if let lost = inFixtureTrash(name) { try FileManager.default.removeItem(at: lost) }
        }
        if undo.canUndo { undo.undo() }
        library.refresh()
        check(eventually { !library.isLoading && card(edited.id.uuidString)?.isSaved == true && card(recordingID)?.isSaved == true },
              "a second Undo brings them back again")
        let partly = library.errorMessage ?? "no message"
        check(exists(edited.url) && !exists(lostCompanion) && companions.dropLast().allSatisfy(exists)
                && partly.contains("Checkout bug: came back without \(lostCompanion.lastPathComponent)"),
              "a screenshot comes back without the edit file the Trash no longer has, and Undo names it: \(partly)")
        check(exists(session.directoryURL) && !exists(promptFolder) && !exists(latestURL)
                && partly.contains("Onboarding walkthrough: its bug report is no longer in the Trash"),
              "a recording comes back without the bug report the Trash no longer has, and Undo says so")

        // Two Trashes, two Undos, two Redos: the first Redo leaves the second one there (review finding 2).
        library.errorMessage = nil
        let firstTrashed = try shot("First trash", .systemPink)
        let secondTrashed = try shot("Second trash", .systemPurple)
        library.refresh()
        try waitUntil("the two new screenshots") {
            !library.isLoading && card(firstTrashed.id.uuidString) != nil && card(secondTrashed.id.uuidString) != nil
        }
        for trashed in [firstTrashed, secondTrashed] {
            library.deleteConfirmed([try require(card(trashed.id.uuidString), "\(trashed.fileName)'s card")].map(LibrarySavedCard.capture))
            try waitUntil("its Move to Trash") { !library.isBusy && !exists(trashed.url) }
        }
        undo.undo()
        undo.undo()
        check(exists(firstTrashed.url) && exists(secondTrashed.url) && undo.canRedo, "two Undos bring back two separate Trashes")
        undo.redo()
        _ = eventually { !library.isBusy && !exists(firstTrashed.url) }
        check(!exists(firstTrashed.url) && exists(secondTrashed.url) && undo.canRedo,
              "Redo trashes the first again, and the second Redo is still there: \(undo.canRedo)")
        if undo.canRedo { undo.redo() }
        _ = eventually { !library.isBusy && !exists(secondTrashed.url) }
        check(!exists(secondTrashed.url) && undo.canUndo && undo.undoMenuItemTitle == "Undo Move to Trash",
              "the second Redo trashes the second, and can be undone")
        if undo.canUndo { undo.undo() }
        check(exists(secondTrashed.url) && !exists(firstTrashed.url), "and that Undo brings back the second only")

        // Second batch, 1: Undo and Redo while the Library is busy, as with an upload or an export, aren't lost.
        final class Gate { var open = false }
        func busy(_ title: String) throws -> Gate {
            let gate = Gate()
            library.run(title) { while !gate.open { try await Task.sleep(for: .milliseconds(20)) } }
            try waitUntil(title) { library.isBusy }
            return gate
        }
        let busyShot = try shot("Busy trash", .systemYellow)
        library.refresh()
        try waitUntil("the busy screenshot's card") { !library.isLoading && card(busyShot.id.uuidString) != nil }
        library.deleteConfirmed([try require(card(busyShot.id.uuidString), "its card")].map(LibrarySavedCard.capture))
        try waitUntil("its Move to Trash") { !library.isBusy && !exists(busyShot.url) }
        library.errorMessage = nil
        let uploading = try busy("Uploading…")
        undo.undo()
        check(exists(busyShot.url), "⌘Z during an upload brings the capture back from the Trash")
        undo.redo()
        check(library.errorMessage == nil, "⌘⇧Z during the upload isn't refused: \(library.errorMessage ?? "no message")")
        uploading.open = true
        check(eventually { !library.isBusy && !exists(busyShot.url) }, "once the upload ends, that Redo moves it to the Trash")
        let exporting = try busy("Exporting…")
        undo.undo()
        check(exists(busyShot.url) && library.errorMessage == nil,
              "⌘Z during an export brings it back from that Redo's Trash: \(library.errorMessage ?? "no message")")
        exporting.open = true
        try waitUntil("the export ends") { !library.isBusy }
        undo.redo()
        undo.undo()   // at once, while that Redo's own move is still running
        check(eventually { !library.isBusy && exists(busyShot.url) } && library.errorMessage == nil && undo.canRedo,
              "⌘Z while a Redo is still moving waits for it, then brings the capture back: \(library.errorMessage ?? "no message")")
        // A Library operation can also end outside run(): a Bug report's export holds the Library by its title and frees it
        // the same way (exportBugReport(_:)). A Redo waiting on it runs when it ends (second review, finding 1).
        library.operationTitle = "Exporting bug report…"
        undo.redo()
        library.operationTitle = nil
        check(eventually { !library.isBusy && !exists(busyShot.url) },
              "a Redo pressed during a Bug report's export runs when the export ends")

        // MARK: Bug 15: Edit on a clip whose picture isn't its screenshot's any more

        let changing = try shot("Pricing page", .systemTeal)
        let beforeEdit = pictures.appendingPathComponent("Pricing page.png")   // the picture as copied, before the edit
        let afterEdit = pictures.appendingPathComponent("Pricing page edited.png")
        try picture("Pricing page, redacted", .systemRed, to: afterEdit)
        let reencoded = pictures.appendingPathComponent("Pricing page edited.jpg")
        try picture("Pricing page, redacted", .systemRed, to: reencoded, type: .jpeg)
        let oldClip = try run("the copy before the edit") { try await imageClip(beforeEdit, of: changing.url, store: store, at: now - 30) }
        try FileManager.default.removeItem(at: changing.url)
        try FileManager.default.copyItem(at: afterEdit, to: changing.url)                // saved in the editor
        let newClip = try run("the copy after it") { try await imageClip(afterEdit, of: changing.url, store: store, at: now - 20) }
        let optimizedClip = try run("an optimised copy") { try await imageClip(reencoded, of: changing.url, store: store, at: now - 10) }
        clipboard.refresh()
        try waitUntil("the copies are listed") { clipboard.hasLoaded && [oldClip, newClip, optimizedClip].allSatisfy { id in clipboard.entries.contains { $0.id == id } } }
        var opened: [URL] = []
        PreviewPanelPresenter.shared.onAnnotate = { opened.append($0) }
        func edit(_ id: String) throws -> URL? {
            let entry = try require(clipboard.entries.first { $0.id == id }, "clip \(id)")
            let count = opened.count
            clipboard.openInEditor(entry)
            return eventually(timeout: 5) { opened.count > count } ? opened.last : nil
        }
        let oldOpened = try edit(oldClip)
        check(oldOpened != nil && oldOpened?.standardizedFileURL != changing.url.standardizedFileURL
                && oldOpened.map { ClipboardImageMatch.isSamePicture(try! Data(contentsOf: beforeEdit), $0) } == true,
              "Edit on a copy made before the screenshot was edited opens the copy's own picture (bug 15): \(oldOpened?.path ?? "nothing")")
        check(try edit(newClip)?.standardizedFileURL == changing.url.standardizedFileURL,
              "Edit on a copy that matches its screenshot opens the screenshot")
        check(try edit(optimizedClip)?.standardizedFileURL == changing.url.standardizedFileURL,
              "and so does a re-encoded copy of the same picture, as Optimize when copying makes")

        // Second batch, 4: a copy that opens as its own picture, but its folder refuses it.
        let draft = pictures.appendingPathComponent("Pricing page draft.png")
        try picture("Pricing page, draft", .systemBrown, to: draft)
        let draftClip = try run("a copy of a draft") { try await imageClip(draft, of: changing.url, store: store, at: now - 25) }
        clipboard.refresh()
        try waitUntil("the draft's copy is listed") { clipboard.entries.contains { $0.id == draftClip } }
        let temporaryFolder = FileManager.default.temporaryDirectory
        let editFolders = [temporaryFolder.appendingPathComponent("Clipboard Edits", isDirectory: true),
                           temporaryFolder.appendingPathComponent(ScreendropStorage.directoryName, isDirectory: true)
                               .appendingPathComponent("Clipboard Edits", isDirectory: true)]
        for folder in editFolders {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: folder.path)
        }
        let openedBeforeRefusal = opened.count
        clipboard.openInEditor(try require(clipboard.entries.first { $0.id == draftClip }, "the draft's copy"))
        let said = eventually(timeout: 5) { clipboard.feedback.message != nil } ? clipboard.feedback.message ?? "" : "nothing"
        check(opened.count == openedBeforeRefusal && said == "The copy couldn't be opened.",
              "a copy that can't be written opens nothing, and its message is true (second batch): \(said)")
        for folder in editFolders { try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: folder.path) }
        PreviewPanelPresenter.shared.onAnnotate = nil

        // MARK: Bug 19: Trash from a preview card

        let exports = URL(fileURLWithPath: home).appendingPathComponent("Exports", isDirectory: true)
        try FileManager.default.createDirectory(at: exports, withIntermediateDirectories: true)
        defaults.set(exports.path, forKey: ScreendropPreferences.exportDirectoryPathKey)
        defaults.set("png", forKey: ScreendropPreferences.exportFormatKey)
        defaults.set(false, forKey: ScreendropPreferences.autoCopyKey)
        let carded = try shot("Preview card", .systemPurple)
        let original = ScreenshotHistoryStore.originalImageURL(for: carded.url)
        try Data("the capture as taken".utf8).write(to: original)
        var alerts: [String] = []
        let stack = ScreenshotPreviewStack(copyImage: { _, _ in true }, presentFailure: { message, _ in alerts.append(message) })
        try run("the preview card") { await stack.previewExistingImage(url: carded.url) }
        defaults.set(true, forKey: ScreendropPreferences.autoSaveKey)
        _ = try run("its export") { await stack.applyAnnotation(originalURL: carded.url, historyURL: carded.url, updatesClipboard: false) }
        defaults.set(false, forKey: ScreendropPreferences.autoSaveKey)
        let cardID = try require(stack.items.first?.id, "the preview card")
        let export = try require(stack.items.first?.autoSavedURL, "the preview card's export")
        check(exists(export) && export.path.hasPrefix(exports.path), "the preview card has an export of its own")

        // The capture's original can't be moved: nothing moves, and it's said.
        CaptureLibraryFiles.moveToTrash = { url in
            if url.lastPathComponent.contains(".original.") { throw CocoaError(.fileWriteNoPermission) }
            return try toFixtureTrash(url)
        }
        stack.deleteScreenshot(id: cardID)
        wait(0.6)
        CaptureLibraryFiles.moveToTrash = toFixtureTrash
        check(alerts.count == 1, "a failed move to the Trash is reported (bug 19): \(alerts)")
        check(row(carded.id) != nil && exists(carded.url) && exists(original),
              "and keeps the History row and every file of the capture where they were")
        check(stack.items.contains { $0.id == cardID } && exists(export), "and the card, and its export")

        stack.deleteScreenshot(id: cardID)
        _ = eventually { !stack.items.contains { $0.id == cardID } }
        check(!exists(carded.url) && !exists(original) && inFixtureTrash(carded.url.lastPathComponent) != nil && row(carded.id) == nil,
              "Trash moves the capture and its files to the Trash, and its History row goes")
        check(exists(export) && !stack.items.contains { $0.id == cardID }, "the export stays where it was, and the card goes")

        // MARK: Bug 20: a like on a shared file, drawn

        let upload = { (mediaType: String, name: String) in
            CloudComment.Upload(title: name, filename: name, mediaType: mediaType, shareUrl: "https://worker.check.invalid/s/\(name)", expiresAt: nil)
        }
        let likes = [CloudLike(id: "l1", uploadId: "u1", createdAt: now - 120, upload: upload("file", "Quarterly report.pdf")),
                     CloudLike(id: "l2", uploadId: "u2", createdAt: now - 3600, upload: upload("video", "Onboarding walkthrough")),
                     CloudLike(id: "l3", uploadId: "u3", createdAt: now - 7200, upload: upload("image", "Pricing page"))]
        let positions: [LibraryListRowPosition] = [.first, .middle, .last]
        for theme in themes {
            apply(theme)
            let rows = VStack(spacing: 0) {
                ForEach(Array(likes.enumerated()), id: \.offset) { index, like in
                    LikeRow(like: like, upload: nil, local: nil, selected: false, fresh: index == 0)
                        .environment(\.libraryListRowContext, LibraryListRowContext(position: positions[index], entryID: like.id))
                }
            }
            .padding(20)
            try png(onLibraryGround(rows), size: CGSize(width: 680, height: 230), dark: theme.dark,
                    to: output.appendingPathComponent("likes-file-row-\(theme.name).png"))
        }

        ClipboardHistoryModel.clearEditCopies()
        print(failures == 0 ? "PASS: small fixes checks" : "FAIL: \(failures) check(s)")
        exit(failures == 0 ? 0 : 1)
    }
}

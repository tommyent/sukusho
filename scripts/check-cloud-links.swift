// Cloud links that stay true (round 2026-12-09, part B), against the app's own models and views, without the app and
// without a Worker: a stand-in Worker answers every Cloud request (CloudCheckSeam.worker), and the Keychain is a
// dictionary in memory (CloudCheckSeam.keychain). Checks Delete from Cloud on an upload the Worker no longer has
// (bug 9), a complete, a partial and an old Worker's refresh (bug 10), the Uploads inspector's Link row (bug 17), a
// single upload refreshing the Uploads list (bug 18) and a clip's "Copy Screenshot's Link"; draws the menus and the
// inspector in Glass dark and Glass light. Compiled with the app's sources by scripts/check-cloud-links.sh and run in
// a fresh home with harness-guard.c loaded (exit 7: a keychain or permission call got past the seam). Windows are
// borderless and 30,000 pt off every display (exit 5: one touched a display). Nothing writes the pasteboard. An
// NSMenu can't be drawn without putting it on a display, so the menus are drawn as a stand-in from the real items.

import AppKit
import AVFoundation
import SwiftUI
import UniformTypeIdentifiers

/// The check's stand-in Worker: answers as the real one does for the routes the Library uses, and records each call.
nonisolated final class StandInWorker: URLProtocol, @unchecked Sendable {
    enum ListMode { case complete, failSecondPage, oldWorker }
    static let origin = "https://worker.check.invalid"
    private static let lock = NSLock()
    nonisolated(unsafe) private static var ids: [String] = []
    nonisolated(unsafe) private static var sealed: Set<String> = []
    nonisolated(unsafe) private static var mode = ListMode.complete
    nonisolated(unsafe) private static var delay = 0.0
    nonisolated(unsafe) private static var recorded: [String] = []
    nonisolated(unsafe) private static var made = 0

    static func start(_ ids: [String], sealed: Set<String>) { lock.withLock { self.ids = ids; self.sealed = sealed } }
    /// An upload made elsewhere, such as on the other Mac.
    static func add(_ id: String) { lock.withLock { ids.insert(id, at: 0) } }
    static func configure(_ mode: ListMode, delay: Double = 0) { lock.withLock { self.mode = mode; self.delay = delay } }
    static var calls: [String] { lock.withLock { recorded } }
    static var lists: Int { calls.count { $0 == "GET /api/uploads" } }

    private static func item(_ id: String) -> String {
        #"{"id":"\#(id)","url":"\#(origin)/\#(id)","filename":"\#(id).png","mediaType":"image","size":1000,"#
            + #""createdAt":"2026-12-09T15:00:00Z","encrypted":\#(sealed.contains(id))}"#
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let method = request.httpMethod ?? "GET", url = request.url!, path = url.path
        let (status, body, wait) = Self.lock.withLock { () -> (Int, String, Double) in
            Self.recorded.append(method + " " + path)
            switch (method, path) {
            case ("GET", "/api/uploads"):
                // The page is what the Worker has when it's asked, however long the answer takes.
                let page = { (next: Int?) in
                    #"{"uploads":["# + Self.ids.map(Self.item).joined(separator: ",") + #"],"next":"# + (next.map(String.init) ?? "null") + "}"
                }
                switch Self.mode {
                case .oldWorker: return (404, "Not Found", 0)
                case .failSecondPage:
                    return url.query?.contains("offset=0") == true ? (200, page(1), Self.delay) : (500, #"{"error":"busy"}"#, 0)
                case .complete: return (200, page(nil), Self.delay)
                }
            case ("PUT", "/api/upload"):
                Self.made += 1
                let id = "new\(Self.made)"
                Self.ids.insert(id, at: 0)
                return (201, Self.item(id), 0)
            case ("DELETE", _) where path.hasPrefix("/api/upload/"):
                let id = String(path.dropFirst("/api/upload/".count))
                guard let index = Self.ids.firstIndex(of: id) else { return (404, #"{"error":"Upload not found"}"#, 0) }
                Self.ids.remove(at: index)
                return (200, #"{"deleted":true}"#, 0)
            default:
                return (404, #"{"error":"Not found"}"#, 0)
            }
        }
        let respond = { [self] in
            let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil,
                                           headerFields: ["Content-Type": "application/json"])!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data(body.utf8))
            client?.urlProtocolDidFinishLoading(self)
        }
        if wait > 0 {
            RunLoop.current.add(Timer(timeInterval: wait, repeats: false) { _ in respond() }, forMode: .common)
        } else {
            respond()
        }
    }
    override func stopLoading() {}
}

/// A context menu's items as the Library's NSMenu lists them (CaptureLibraryCollection.menu(for:)): titles, groups,
/// greyed items and subtitles, with `highlight` drawn as the item under the pointer.
struct MenuStandIn: View {
    let items: [LibraryMenuItem]
    let highlight: String

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(Array(items.enumerated()), id: \.offset) { index, item in
                if item.startsGroup, index > 0 {
                    Divider().padding(.horizontal, 10).padding(.vertical, 5)
                }
                let lit = item.title == highlight
                VStack(alignment: .leading, spacing: 1) {
                    Text(item.title).font(.system(size: 13))
                        .foregroundStyle(lit ? AnyShapeStyle(.white) : item.isEnabled ? AnyShapeStyle(.primary) : AnyShapeStyle(.tertiary))
                    if let subtitle = item.subtitle {
                        Text(subtitle).font(.system(size: 11)).foregroundStyle(lit ? AnyShapeStyle(.white.opacity(0.8)) : AnyShapeStyle(.secondary))
                    }
                }
                .padding(.horizontal, 10).padding(.vertical, 3)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(lit ? Color.accentColor : .clear, in: .rect(cornerRadius: 5))
                .padding(.horizontal, 5)
            }
        }
        .padding(.vertical, 5)
        .frame(width: 250)
        .background(Color(nsColor: .windowBackgroundColor), in: .rect(cornerRadius: 10))
        .overlay { RoundedRectangle(cornerRadius: 10).strokeBorder(Color(nsColor: .separatorColor), lineWidth: 0.5) }
        .shadow(color: .black.opacity(0.3), radius: 14, y: 6)
    }
}

@main
struct CheckCloudLinks {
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

    /// Turns the run loop until `condition` holds or `timeout` passes; whether it held.
    static func eventually(timeout: Double = 15, _ condition: () -> Bool) -> Bool {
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

    /// A bare movie for a recording: one second, no sound, no project (as check-command-palette.swift makes one).
    static func movie(at url: URL) async throws {
        let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: 320, AVVideoHeightKey: 200,
        ])
        writer.add(input)
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: nil)
        guard writer.startWriting() else { throw CocoaError(.fileWriteUnknown) }
        writer.startSession(atSourceTime: .zero)
        var buffer: CVPixelBuffer?
        CVPixelBufferCreate(kCFAllocatorDefault, 320, 200, kCVPixelFormatType_32BGRA, nil, &buffer)
        guard let buffer else { throw CocoaError(.fileWriteUnknown) }
        for time in [0.0, 0.9] {
            while !input.isReadyForMoreMediaData { try await Task.sleep(for: .milliseconds(2)) }
            adaptor.append(buffer, withPresentationTime: CMTime(seconds: time, preferredTimescale: 600))
        }
        writer.endSession(atSourceTime: CMTime(seconds: 1, preferredTimescale: 600))
        input.markAsFinished()
        await writer.finishWriting()
        guard writer.status == .completed else { throw CocoaError(.fileWriteUnknown) }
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

    static func imageClip(of url: URL, store: ClipboardHistoryStore, at date: Date) async throws -> String {
        let data = try Data(contentsOf: url)
        var capture = ClipboardCapture(kind: .image, hash: ClipboardPasteboardReader.digest(data))
        capture.image = data
        capture.imageExtension = "png"
        capture.libraryPath = url.standardizedFileURL.path
        capture.byteSize = data.count
        capture.pixelWidth = 1440
        capture.pixelHeight = 900
        capture.sourceBundleID = "com.apple.Safari"
        return try id(of: try await store.record(capture, at: date))
    }

    static func textClip(_ text: String, store: ClipboardHistoryStore, at date: Date) async throws -> String {
        var capture = ClipboardCapture(kind: .text, hash: ClipboardPasteboardReader.digest(Data(text.utf8)))
        capture.text = text
        capture.byteSize = text.utf8.count
        capture.sourceBundleID = "com.apple.Notes"
        return try id(of: try await store.record(capture, at: date))
    }

    static func id(of outcome: ClipboardHistoryStore.RecordOutcome) throws -> String {
        switch outcome {
        case .inserted(let id), .bumped(let id), .stacked(let id): id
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

    /// A Library page or inspector on the Library's own ground, as the window draws it with floating glass chrome.
    static func onLibraryGround<V: View>(_ view: V) -> some View {
        view.environment(\.overGlassPicture, true)
            .background { AnnotationEditorWorkspaceBackground().ignoresSafeArea() }
            .windowAppearance(.app)
    }

    /// A card with its context menu open beside it, as a right click shows them.
    static func cardAndMenu<Card: View>(_ card: Card, _ items: [LibraryMenuItem], highlight: String, note: String) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .top, spacing: 18) {
                card.frame(width: 240, height: 230)
                MenuStandIn(items: items, highlight: highlight)
            }
            Text(note).font(.system(size: 11)).foregroundStyle(.secondary)
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    static func main() throws {
        setvbuf(stdout, nil, _IONBF, 0)
        let home = ProcessInfo.processInfo.environment["SUKUSHO_CLOUD_CHECK_HOME"] ?? ""
        let support = ScreendropStorage.applicationSupportDirectory.resolvingSymlinksInPath().path
        let isolated = URL(fileURLWithPath: home).resolvingSymlinksInPath().path
        let temporary = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().path
        guard home.hasPrefix("/private/tmp/"), support.hasPrefix(isolated + "/"), temporary.hasPrefix(isolated + "/"),
              CloudCheckSeam.isOn else {
            print("ABORT: Sukusho's storage or temporary folder isn't in the check's own home, or the Cloud seam is off: "
                  + "\(support), \(temporary)")
            exit(5)
        }
        // Before anything reads the Keychain or opens a Cloud session.
        CloudCheckSeam.worker = StandInWorker.self
        CloudCheckSeam.keychain[CloudCredentialStore.Keys.uploadToken] = ("check-token", "", .now)
        let defaults = UserDefaults.standard
        defaults.set(StandInWorker.origin, forKey: CloudCredentialStore.Keys.workerURL)
        defaults.set(false, forKey: OptimizePreferences.beforeCloudKey)
        defaults.set(true, forKey: ScreendropPreferences.clipboardHistoryEnabledKey)
        defaults.set(false, forKey: ScreendropPreferences.libraryReadsTextKey)
        defaults.set(false, forKey: ScreendropPreferences.libraryUsesIntelligenceKey)

        let output = URL(fileURLWithPath: CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "\(home)/renders")
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        NSApplication.shared.setActivationPolicy(.prohibited)
        NSApplication.shared.finishLaunching()
        FailureAlert.presenter = { message, _, _ in print("ALERT  \(message)") }
        guard CloudUploader.shared.isConfigured, CloudUploader.shared.workerBase == StandInWorker.origin else {
            print("ABORT: the Cloud isn't set to the stand-in Worker")
            exit(5)
        }

        try ClipboardMonitor.shared.openStoreForChecks()
        let store = try require(ClipboardMonitor.shared.store, "No clipboard store")
        let history = ScreenshotHistoryStore.shared
        let library = CaptureLibraryModel.shared
        let clipboard = ClipboardHistoryModel.shared
        let cloud = CloudLibraryModel.shared
        let origin = StandInWorker.origin
        let now = Date()

        // Fixtures: seven screenshots, five of them shared, a copy of a shared one, and three text clips with links.
        let pictures = URL(fileURLWithPath: home).appendingPathComponent("pictures", isDirectory: true)
        try FileManager.default.createDirectory(at: pictures, withIntermediateDirectories: true)
        func shot(_ title: String, _ color: NSColor, link: String? = nil) throws -> ScreenshotHistoryItem {
            let file = pictures.appendingPathComponent("\(title).png")
            try picture(title, color, to: file)
            let url = history.importScreenshot(from: file, source: CaptureSource(bundleIdentifier: "com.apple.Safari", appName: "Safari", windowTitle: title))
            let row = try require(history.item(for: url), "\(title) wasn't imported")
            history.rename(id: row.id, to: title)
            if let link { history.setLibraryCloudURL(id: row.id, cloudURL: link) }
            return row
        }
        let gone = try shot("Login bug", .systemOrange, link: origin + "/gone1")            // its upload expired
        let elsewhere = try shot("Old Worker share", .systemGray, link: "https://old.check.invalid/old1")
        let live = try shot("Pricing page", .systemTeal, link: origin + "/live1")
        let dead = try shot("Checkout bug", .systemPink, link: origin + "/dead1")           // deleted from the other Mac
        let late = try shot("Settings sheet", .systemPurple)                                 // shared while a list is out
        let fresh = try shot("Onboarding", .systemIndigo)
        let fresh2 = try shot("Dashboard", .systemGreen)
        let alias = try shot("Alias share", .systemBrown, link: "https://alias.check.invalid/alias1") // same Worker, other name
        StandInWorker.start(["live1", "cliplive1", "sealed1", "sealed2", "alias1"], sealed: ["sealed1", "sealed2"])
        let clips = try run("clips") {
            let clips = (dead: try await textClip("A clip whose upload is gone", store: store, at: now - 300),
                         live: try await textClip("A clip whose upload is live", store: store, at: now - 200),
                         late: try await textClip("A clip shared while a list is out", store: store, at: now - 100),
                         copy: try await imageClip(of: live.url, store: store, at: now - 10))
            try await store.setCloudLink(origin + "/clipdead1", entry: clips.dead, position: 0)
            try await store.setCloudLink(origin + "/cliplive1", entry: clips.live, position: 0)
            return clips
        }
        library.refresh()
        clipboard.refresh()
        try waitUntil("the Library lists the fixtures") { library.hasLoaded && !library.isLoading && library.items.count == 8 }
        try waitUntil("history is loaded") { clipboard.hasLoaded && clipboard.entries.count == 4 }

        func row(_ shot: ScreenshotHistoryItem) -> ScreenshotHistoryItem? { history.items.first { $0.id == shot.id } }
        func card(_ shot: ScreenshotHistoryItem) throws -> CaptureLibraryItem {
            try require(library.items.first { $0.id == shot.id.uuidString }, "\(shot.displayName ?? "?") isn't in the Library")
        }
        func captureMenu(_ shot: ScreenshotHistoryItem) -> [LibraryMenuItem] {
            library.selection = [shot.id.uuidString]
            return library.menuItems(selected: 1)
        }
        func clipLinks() throws -> [String: [String]] {
            try run("clip links") {
                try await store.entries(limit: 100, includeArchive: true).reduce(into: [:]) { $0[$1.id] = $1.cloudLinks }
            }
        }
        func refreshCloud(_ what: String) throws {
            cloud.refresh()
            try waitUntil(what) { cloud.hasLoaded && !cloud.isLoading }
        }

        // MARK: Bug 9: Delete from Cloud on an upload the Worker no longer has

        var titles = captureMenu(gone).map(\.title)
        check(titles.contains("Copy Link") && !titles.contains("Share to Cloud…"),
              "a card whose upload is gone offers Copy Link, not Share to Cloud, until it's deleted")
        library.deleteCloudCopy(try card(gone))
        try waitUntil("Delete from Cloud") { !library.isBusy }
        check(StandInWorker.calls.contains("DELETE /api/upload/gone1"), "Delete from Cloud asks the Worker, which answers 404")
        check(library.errorMessage == nil, "a 404 counts as deleted, with no error (bug 9): \(library.errorMessage ?? "none")")
        check(row(gone)?.cloudURL == nil, "the card's link is cleared")
        library.refresh()
        _ = eventually(timeout: 5) { !library.isLoading && (try? card(gone))?.cloudURL == nil }
        let afterDelete = captureMenu(gone)
        titles = afterDelete.map(\.title)
        check(titles.contains("Share to Cloud…") && !titles.contains("Copy Link") && !titles.contains("Delete from Cloud…"),
              "Share to Cloud is back in the card's menu, and its dead link items are gone")
        library.errorMessage = nil

        let callsBefore = StandInWorker.calls.count
        library.deleteCloudCopy(try card(elsewhere))
        try waitUntil("Delete from Cloud on another Worker's link") { !library.isBusy }
        print("ERROR \(library.errorMessage ?? "none")")
        check(library.errorMessage == CloudUploadError.otherWorker.errorDescription,
              "a link from another Worker says so instead of being deleted")
        check(row(elsewhere)?.cloudURL == "https://old.check.invalid/old1"
                && StandInWorker.calls.dropFirst(callsBefore).contains("DELETE /api/upload/old1"),
              "it keeps its link, since the Worker in Settings, asked, doesn't have that upload")
        let elsewhereMenu = captureMenu(elsewhere).filter(\.isEnabled).map(\.title)
        check(elsewhereMenu.contains("Copy Link") && elsewhereMenu.contains("Open Shared Capture"),
              "its card still offers Copy Link and Open Shared Capture")
        library.errorMessage = nil

        library.deleteCloudCopy(try card(alias))
        try waitUntil("Delete from Cloud on a link at another address of this Worker") { !library.isBusy }
        check(library.errorMessage == nil && row(alias)?.cloudURL == nil,
              "a link at another address of the same Worker is deleted, as the Worker had it: \(library.errorMessage ?? "no error")")
        library.errorMessage = nil

        let goneCard = try card(gone)
        for theme in themes {
            apply(theme)
            try png(onLibraryGround(cardAndMenu(LibraryCellContent(item: goneCard, selected: true, layout: .grid), afterDelete,
                                                highlight: "Share to Cloud…",
                                                note: "After Delete from Cloud answered 404. The menu is a stand-in drawn from the card's real menu items.")),
                    size: CGSize(width: 580, height: 600), dark: theme.dark,
                    to: output.appendingPathComponent("capture-menu-after-404-\(theme.name).png"))
        }

        // MARK: Bug 10: a complete list drops the links the Worker no longer has; a partial one drops nothing

        // Delete from Cloud above lists the uploads again (part C, item 17), and that complete list already dropped the
        // dead links this part starts from: they're put back, as they were before any list.
        try waitUntil("the lists after Delete from Cloud") { !cloud.isLoading }
        history.setLibraryCloudURL(id: dead.id, cloudURL: origin + "/dead1")
        try run("the clip's dead link") { try await store.setCloudLink(origin + "/clipdead1", entry: clips.dead, position: 0) }

        func linksUnchanged() throws -> Bool {
            let links = try clipLinks()
            return row(live)?.cloudURL == origin + "/live1" && row(dead)?.cloudURL == origin + "/dead1"
                && row(elsewhere)?.cloudURL != nil && links[clips.dead] == [origin + "/clipdead1"]
                && links[clips.live] == [origin + "/cliplive1"]
        }
        StandInWorker.configure(.failSecondPage)
        try refreshCloud("a list whose second page fails")
        check(cloud.loadError != nil && StandInWorker.calls.last == "GET /api/uploads",
              "a list whose second page fails is an error: \(cloud.loadError ?? "none")")
        check(try linksUnchanged(), "a partial list drops no link, a screenshot's or a clip's")

        StandInWorker.configure(.oldWorker)
        try refreshCloud("an old Worker's list")
        check(cloud.isHistoryFallback, "a Worker that can't list falls back to History's links")
        check(try linksUnchanged(), "an old Worker's refresh drops no link")

        // Its rows are History's links: deleting one on another Worker keeps its link (review finding 1).
        let otherRow = try require(cloud.uploads.first { $0.url == "https://old.check.invalid/old1" }, "the other Worker's row")
        cloud.pendingDelete = [otherRow]
        cloud.deletePending()
        try waitUntil("the Uploads page's delete") { cloud.deletingIDs.isEmpty }
        check(row(elsewhere)?.cloudURL == "https://old.check.invalid/old1"
                && library.errorMessage?.contains(CloudUploadError.otherWorker.errorDescription ?? "?") == true,
              "deleting a row on another Worker from the Uploads page keeps its link, and says why")
        library.errorMessage = nil

        // The list is asked for, then a screenshot and a clip are shared before it answers.
        StandInWorker.configure(.complete, delay: 1.5)
        let lists = StandInWorker.lists
        cloud.refresh()
        try waitUntil("the list is asked for") { StandInWorker.lists > lists }
        StandInWorker.add("late1")
        StandInWorker.add("cliplate1")
        history.setLibraryCloudURL(id: late.id, cloudURL: origin + "/late1")
        try run("a clip shared meanwhile") { try await store.setCloudLink(origin + "/cliplate1", entry: clips.late, position: 0) }
        try waitUntil("the complete list") { !cloud.isLoading }
        var links = try clipLinks()
        check(cloud.loadError == nil && !cloud.isHistoryFallback, "the complete list is in")
        check(row(dead)?.cloudURL == nil, "a screenshot's link whose upload is gone is dropped (bug 10)")
        check(links[clips.dead] == [], "a clip's link whose upload is gone is dropped (bug 10)")
        check(row(live)?.cloudURL == origin + "/live1" && links[clips.live] == [origin + "/cliplive1"], "live links stay")
        check(row(elsewhere)?.cloudURL == "https://old.check.invalid/old1", "a link on another Worker stays")
        check(row(late)?.cloudURL == origin + "/late1" && links[clips.late] == [origin + "/cliplate1"],
              "links made while the list was out stay, though the list doesn't have them")
        check(eventually { clipboard.entries.first { $0.id == clips.dead }?.cloudLinks == [] },
              "the Clipboard page's card loses the dead link")
        library.refresh()
        check(eventually { !library.isLoading && (try? card(dead))?.cloudURL == nil }, "the Library's card loses the dead link")

        StandInWorker.configure(.complete)
        try refreshCloud("the next list")
        links = try clipLinks()
        check(row(late)?.cloudURL == origin + "/late1" && links[clips.late] == [origin + "/cliplate1"],
              "the next list has them, and they stay")

        // MARK: Bug 17: the Uploads inspector's Link row

        let key = try CloudShareSeal.seal(Data(), filename: "a", contentType: "").key
        check(CloudShareKeys.live.save(key, for: try require(CloudShareID(worker: origin, uploadID: "sealed1"), "id")),
              "the sealed upload's key is kept (in the check's own Keychain)")
        let sealed = try require(cloud.uploads.first { $0.id == "sealed1" }, "sealed1 isn't listed")
        let keyless = try require(cloud.uploads.first { $0.id == "sealed2" }, "sealed2 isn't listed")
        check(CloudShareLinks.shown(sealed).link == origin + "/sealed1#" + key
                && CloudShareLinks.links([CloudShareLinks.item(sealed)]) == [origin + "/sealed1#" + key],
              "the Link row shows a sealed link with its key, as Copy Link copies it (bug 17)")
        check(CloudShareLinks.shown(keyless) == (origin + "/sealed2", true), "a sealed link whose key isn't here shows without one, and says so")
        cloud.isShown = true
        for theme in themes {
            apply(theme)
            for (upload, name) in [(sealed, "uploads-inspector-sealed"), (keyless, "uploads-inspector-key-unavailable")] {
                cloud.selection = [upload.id]
                try png(onLibraryGround(CloudUploadInspector(cloud: cloud)), size: CGSize(width: 300, height: 760), dark: theme.dark,
                        to: output.appendingPathComponent("\(name)-\(theme.name).png"))
            }
        }
        cloud.selection = []
        cloud.isShown = false

        // MARK: Bug 18: uploading one screenshot refreshes the Uploads list

        let listsBeforeUpload = StandInWorker.lists
        let first = try run("an upload") { try await CloudUploader.shared.upload(itemID: fresh.id, fileURL: fresh.url) }
        check(eventually(timeout: 5) { !cloud.isLoading && cloud.uploads.contains { $0.id == first.id } }
                && StandInWorker.lists > listsBeforeUpload,
              "uploading one screenshot asks for the Uploads list, which then has it (bug 18)")

        StandInWorker.configure(.complete, delay: 1.5)
        let listsBeforeRace = StandInWorker.lists
        cloud.refresh()
        try waitUntil("a list is out") { StandInWorker.lists > listsBeforeRace }
        let second = try run("an upload while a list is out") { try await CloudUploader.shared.upload(itemID: fresh2.id, fileURL: fresh2.url) }
        check(cloud.isLoading, "the second upload finished while a list was out")
        StandInWorker.configure(.complete)
        check(eventually(timeout: 6) { !cloud.isLoading && cloud.uploads.contains { $0.id == second.id } },
              "an upload that finishes while a list is out is listed when it's done")

        // MARK: Copy Screenshot’s Link on a clip of a shared screenshot

        func clipMenu(_ id: String) -> [LibraryMenuItem] {
            clipboard.librarySelectionIDs = [id]
            return LibraryClipCollection(cards: clipboard.entries.map(LibrarySavedCard.clip), cardWidth: 220, layout: .grid,
                                         sections: [], isSavedPage: false).menu()
        }
        check(eventually { clipboard.entries.first { $0.id == clips.copy }?.capture?.cloudURL == origin + "/live1" },
              "the copy of a shared screenshot reads the screenshot's link from History")
        let copyMenu = clipMenu(clips.copy)
        titles = copyMenu.map(\.title)
        check(titles.contains("Copy Screenshot’s Link") && !titles.contains("Copy Link"),
              "its menu offers Copy Screenshot’s Link, and no Copy Link of its own")
        let copyEntry = try require(clipboard.entries.first { $0.id == clips.copy }, "the copy")
        for theme in themes {
            apply(theme)
            try png(onLibraryGround(cardAndMenu(ClipboardCard(entry: copyEntry, model: clipboard, isSelected: true), copyMenu,
                                                highlight: "Copy Screenshot’s Link",
                                                note: "A clip copied from a shared screenshot. The menu is a stand-in drawn from the card's real menu items.")),
                    size: CGSize(width: 580, height: 600), dark: theme.dark,
                    to: output.appendingPathComponent("clip-menu-screenshot-link-\(theme.name).png"))
        }
        check(!clipMenu(clips.live).map(\.title).contains("Copy Screenshot’s Link"), "a clip that isn't a screenshot's copy doesn't")
        history.setLibraryCloudURL(id: live.id, cloudURL: origin + "/live2")
        check(eventually { ClipboardList.screenshotLinks(clipboard.entries.filter { $0.id == clips.copy }) == [origin + "/live2"] },
              "shared again, the screenshot's new link is the one its copy offers")
        history.setLibraryCloudURL(id: live.id, cloudURL: nil)
        check(eventually { !clipMenu(clips.copy).map(\.title).contains("Copy Screenshot’s Link") },
              "no longer shared, its copy stops offering it")
        clipboard.librarySelectionIDs = []

        // MARK: Bug 11 (part C): a Received notification, or Show Upload, leaves the Clipboard page

        try refreshCloud("the list before the page checks")
        CaptureLibrarySidebarSelection.show(.clipboard)
        check(CaptureLibrarySidebarSelection.current == .clipboard, "the Library is on the Clipboard page")
        cloud.showReceived(selecting: ["received1"])
        check(CaptureLibrarySidebarSelection.current == .received && cloud.selection == ["received1"],
              "a Received notification opens Received from the Clipboard page (bug 11): \(String(describing: CaptureLibrarySidebarSelection.current))")
        try waitUntil("the Received list") { !cloud.isLoading }
        CaptureLibrarySidebarSelection.show(.snippets)
        cloud.showUpload(id: "live1", mediaType: "image")
        check(CaptureLibrarySidebarSelection.current == .cloud && cloud.selection == ["live1"],
              "a comment's or a like's Show Upload opens Uploads from Snippets: \(String(describing: CaptureLibrarySidebarSelection.current))")
        CaptureLibrarySidebarSelection.show(.clipboard)
        cloud.showUpload(id: "file1", mediaType: "file")
        check(CaptureLibrarySidebarSelection.current == .files && !ClipboardHistoryModel.shared.isShown,
              "and Files for a shared file: \(String(describing: CaptureLibrarySidebarSelection.current))")
        CaptureLibrarySidebarSelection.show(.kind(.all))

        // MARK: Part C item 17: Delete from Cloud on a card lists the uploads again

        try refreshCloud("the list before the delete")
        check(cloud.uploads.contains { $0.id == "late1" }, "the Uploads list has the upload about to be deleted")
        try run("a clip's link to that upload") { try await store.setCloudLink(origin + "/late1", entry: clips.dead, position: 0) }
        library.refresh()
        try waitUntil("the card's link") { !library.isLoading && (try? card(late))?.cloudURL == origin + "/late1" }
        let listsBeforeDelete = StandInWorker.lists
        library.deleteCloudCopy(try card(late))
        try waitUntil("Delete from Cloud on a listed upload") { !library.isBusy }
        check(library.errorMessage == nil && row(late)?.cloudURL == nil, "Delete from Cloud on the card deletes it: \(library.errorMessage ?? "no error")")
        check(eventually(timeout: 6) { !cloud.isLoading && StandInWorker.lists > listsBeforeDelete && !cloud.uploads.contains { $0.id == "late1" } },
              "it lists the uploads again, and the Uploads page drops the deleted upload (item 17)")
        check(eventually(timeout: 6) { (try? clipLinks())?[clips.dead] == [] }, "a clip's link to that upload goes at that list")

        // MARK: Part C, second batch: Studio's Delete from Cloud lists the uploads again, as a card's does

        let session = try RecordingSessionStore.createSession()
        try run("the recording's movie") { try await movie(at: session.screenURL) }
        var manifest = CaptureManifest()
        manifest.duration = 1; manifest.pixelWidth = 320; manifest.pixelHeight = 200
        try session.writeCaptureManifest(manifest)
        _ = try run("import the recording") { await history.importRecordingSession(session) }
        let recordingRow = try require(history.items.first { $0.recordingSessionPath != nil }, "the recording's History row")
        StandInWorker.add("studio1")
        history.setLibraryCloudURL(id: recordingRow.id, cloudURL: origin + "/studio1")
        cloud.refresh()
        try waitUntil("the Uploads list with the recording") { !cloud.isLoading && cloud.uploads.contains { $0.id == "studio1" } }
        let studio = RecordingStudioModel(url: session.directoryURL)
        _ = try run("Studio opens the recording") { await studio.load() }
        check(eventually { studio.isLoaded && studio.canManageSharedVideo }, "Studio opens the shared recording and offers Delete from Cloud")
        let listsBeforeStudio = StandInWorker.lists
        studio.deleteSharedLink()
        try waitUntil("Studio's Delete from Cloud") { !studio.isDeletingSharedLink && StandInWorker.calls.contains("DELETE /api/upload/studio1") }
        check(row(recordingRow)?.cloudURL == nil && studio.sharedVideoError == nil,
              "Studio's Delete from Cloud deletes it: \(studio.sharedVideoError ?? "no error")")
        check(eventually(timeout: 6) { !cloud.isLoading && StandInWorker.lists > listsBeforeStudio && !cloud.uploads.contains { $0.id == "studio1" } },
              "it lists the uploads again, and the Uploads page drops it, as a card's Delete from Cloud does")
        studio.teardown()

        print(failures == 0 ? "PASS: cloud links checks" : "FAIL: \(failures) check(s)")
        exit(failures == 0 ? 0 : 1)
    }
}

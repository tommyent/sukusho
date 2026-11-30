import AppKit
import AVFoundation
import CoreText
import Foundation

// Run with check-editor-idle-save.py against the actual app sources and an isolated home.
// It reads real text with Vision, so run it on a Mac where Vision works (not the VMPal VM).
@main
struct LibraryTextIndexChecks {
    struct Failure: Error, CustomStringConvertible { let description: String }

    static func check(_ value: @autoclosure () throws -> Bool, _ message: String) throws {
        if try !value() { throw Failure(description: message) }
    }

    static func require<T>(_ value: T?, _ message: String = "Missing value") throws -> T {
        guard let value else { throw Failure(description: message) }
        return value
    }

    static func waitUntil(_ what: String, timeout: Duration = .seconds(120), _ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + timeout
        while !condition() {
            guard ContinuousClock.now < deadline else { throw Failure(description: "Timed out: \(what)") }
            try await Task.sleep(for: .milliseconds(100))
        }
    }

    static func draw(_ lines: [String], in context: CGContext, width: Int, height: Int) {
        context.setFillColor(gray: 1, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        for (row, text) in lines.enumerated() {
            let string = NSAttributedString(string: text, attributes: [
                NSAttributedString.Key(kCTFontAttributeName as String): CTFontCreateWithName("Helvetica" as CFString, 40, nil),
                NSAttributedString.Key(kCTForegroundColorAttributeName as String): CGColor(gray: 0, alpha: 1),
            ])
            context.textPosition = CGPoint(x: 80, y: CGFloat(height) - 120 - CGFloat(row) * 52)
            CTLineDraw(CTLineCreateWithAttributedString(string), context)
        }
    }

    static func writePNG(_ lines: [String], to url: URL) throws {
        let context = CGContext(data: nil, width: 1600, height: 900, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        draw(lines, in: context, width: 1600, height: 900)
        let destination = CGImageDestinationCreateWithURL(url as CFURL, "public.png" as CFString, 1, nil)!
        CGImageDestinationAddImage(destination, context.makeImage()!, nil)
        try check(CGImageDestinationFinalize(destination), "PNG fixture failed")
    }

    /// A 2000 × 30000 scrolling capture of Retina body text (13 pt at 2x) with
    /// one line near the top, the middle and the bottom.
    static func writeTallPNG(to url: URL) throws {
        let width = 2000, height = 30000
        let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        context.setFillColor(gray: 1, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        for (text, fromTop) in [("Harbour ferry timetable", 200), ("Glacier hike permit", 15000), ("Aurora forecast tonight", 29700)] {
            let string = NSAttributedString(string: text, attributes: [
                NSAttributedString.Key(kCTFontAttributeName as String): CTFontCreateWithName("Helvetica" as CFString, 26, nil),
                NSAttributedString.Key(kCTForegroundColorAttributeName as String): CGColor(gray: 0, alpha: 1),
            ])
            context.textPosition = CGPoint(x: 120, y: CGFloat(height - fromTop))
            CTLineDraw(CTLineCreateWithAttributedString(string), context)
        }
        let destination = CGImageDestinationCreateWithURL(url as CFURL, "public.png" as CFString, 1, nil)!
        CGImageDestinationAddImage(destination, context.makeImage()!, nil)
        try check(CGImageDestinationFinalize(destination), "Tall PNG fixture failed")
    }

    /// Eight seconds of 1280×720: one line of text, then another from 3 s.
    static func movie(at url: URL, firstLine: String = "Okavango delta itinerary",
                      secondLine: String = "Masai Mara checklist") async throws {
        let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: 1280, AVVideoHeightKey: 720,
        ])
        let attributes = CVPixelBufferCreationAttributes(pixelFormatType: .init(rawValue: kCVPixelFormatType_32ARGB),
                                                         size: .init(width: 1280, height: 720))
        let receiver = writer.inputPixelBufferReceiver(for: input, pixelBufferAttributes: attributes)
        try writer.start()
        writer.startSession(atSourceTime: .zero)
        for frame in 0..<80 {
            var pixels = try CVMutablePixelBuffer(attributes)
            try pixels.accessUnsafeMutableRawPlaneBytes { planes in
                guard let plane = planes.first,
                      let context = CGContext(data: plane.bytes.baseAddress, width: 1280, height: 720,
                        bitsPerComponent: 8, bytesPerRow: plane.properties.bytesPerRow,
                        space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipFirst.rawValue)
                else { throw Failure(description: "Cannot create fixture pixels") }
                draw([frame < 30 ? firstLine : secondLine], in: context, width: 1280, height: 720)
            }
            try await receiver.append(CVReadOnlyPixelBuffer(pixels), with: CMTime(value: Int64(frame), timescale: 10))
        }
        receiver.finish()
        writer.endSession(atSourceTime: CMTime(value: 8, timescale: 1))
        await writer.finishWriting()
        try check(writer.status == .completed, "Movie fixture failed: \(String(describing: writer.error))")
    }

    static func search(_ text: String, expect ids: [String]) async throws {
        let model = CaptureLibraryModel.shared
        model.searchText = text
        try await waitUntil("search \(text) shows \(ids)", timeout: .seconds(5)) {
            Set(model.visibleItems.map(\.id)) == Set(ids) && Set(model.searchHits.keys) == Set(ids)
        }
        print("CHECK: search \"\(text)\" finds \(ids.count)")
        model.searchText = ""
    }

    static func main() async {
        do {
            if CommandLine.arguments.contains("--startup") {
                try await startupChecks()
                print("PASS: Library index startup")
                return
            }
            try startupChecksInFreshProcess()
            try await run()
            print("PASS: Library text index")
        } catch {
            print("FAIL: \(error)")
            exit(1)
        }
    }

    static func run() async throws {
        let support = ScreendropStorage.applicationSupportDirectory
        try check(support.path.contains("/tmp/screendrop-idle-save-"), "Storage is outside the temporary home: \(support.path)")
        let history = ScreenshotHistoryStore.shared
        let index = CaptureLibraryIndex.shared
        let store = CaptureTextIndexStore(directory: support.appendingPathComponent("Library Index", isDirectory: true))
        let scratch = support.appendingPathComponent("fixtures", isDirectory: true)
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        // Search here must see only the text: a model title kept through the
        // edit below would still match. check-library-insights.swift covers titles.
        index.modelAvailability = { false }
        index.start()

        // A screenshot is read (Vision is cold here), stored and found by its words.
        let started = ContinuousClock.now
        try writePNG(["Quarterly Zanzibar report", "The launch moved to November because the",
                      "supplier needs the new café menu."], to: scratch.appendingPathComponent("first.png"))
        let firstURL = history.importScreenshot(from: scratch.appendingPathComponent("first.png"))
        let firstID = try require(history.items.first).id.uuidString
        try await waitUntil("first screenshot read") { index.entries[firstID] != nil }
        let first = try require(index.entries[firstID])
        print("CHECK: read in \(ContinuousClock.now - started): \(first.paragraphs)")
        try check(first.paragraphs.contains { $0.contains("Zanzibar") }, "Screenshot text missing")
        try check(first.paragraphs.contains { $0.contains("November because the supplier") }, "Wrapped lines not joined")
        try await waitUntil("first screenshot saved to the Library Index folder", timeout: .seconds(5)) {
            store.loadAll()[firstID] == first
        }
        try await search("zanzibar", expect: [firstID])
        try await search("CAFE MENU", expect: [firstID])
        try await search("nowhere in it", expect: [])
        let library = CaptureLibraryModel.shared
        for separator in ["&", "-"] {
            library.searchText = "absentneedle"
            try await waitUntil("unmatched query hides the fixture", timeout: .seconds(5)) { library.visibleItems.isEmpty }
            library.searchText = separator
            try await waitUntil("a lone \(separator) restores the capture", timeout: .seconds(5)) {
                library.visibleItems.map(\.id) == [firstID] && library.searchHits.isEmpty
            }
        }
        library.searchText = ""
        print("CHECK: a lone & or - restores the unfiltered Library")

        // Never recorded: no Recordings folder, yet a deleted capture still loses its text.
        try check(!FileManager.default.fileExists(atPath: RecordingSessionStore.recordingsDirectory.path), "Recordings folder exists already")
        try writePNG(["Temporary Lofoten note"], to: scratch.appendingPathComponent("temporary.png"))
        history.importScreenshot(from: scratch.appendingPathComponent("temporary.png"))
        let temporary = try require(history.items.first)
        let temporaryID = temporary.id.uuidString
        try await waitUntil("temporary screenshot read") { index.entries[temporaryID] != nil }
        try FileManager.default.removeItem(at: temporary.url)
        history.removeTrashedItems(ids: [temporary.id])
        try await waitUntil("deleted capture's text removed before any recording") {
            index.entries[temporaryID] == nil && !FileManager.default.fileExists(atPath: store.url(for: temporaryID).path)
        }
        print("CHECK: a Library that never recorded clears a deleted capture's text")

        // An edited screenshot must hide old words immediately and discard its old model title on reread.
        let defaults = UserDefaults.standard
        let indexKeys = [ScreendropPreferences.libraryReadsTextKey, ScreendropPreferences.libraryUsesIntelligenceKey,
                         ScreendropPreferences.libraryInsightsIncludeExistingKey, "libraryInsightsSince"]
        let previousDefaults = indexKeys.map { defaults.object(forKey: $0) }
        let previousDescriber = index.describer
        defaults.set(true, forKey: ScreendropPreferences.libraryUsesIntelligenceKey)
        defaults.set(true, forKey: ScreendropPreferences.libraryInsightsIncludeExistingKey)
        index.modelAvailability = { true }
        index.describer = { item, _, _ in
            .insight(.init(title: item.id == firstID ? "Zanzibar model title" : nil, keywords: ["Zanzibar"]))
        }
        index.settingsDidChange()
        try await waitUntil("pre-edit model title") { index.entries[firstID]?.insight?.title == "Zanzibar model title" }
        index.modelAvailability = { false }
        index.describer = previousDescriber
        let backend = AgentLiveBackend()
        let oldAgentItem = try require(backend.libraryItems().first { $0.id == firstID })
        try check(backend.text(of: oldAgentItem)?.contains("Zanzibar") == true, "The unchanged screenshot lost its agent OCR")
        defaults.set(false, forKey: ScreendropPreferences.libraryReadsTextKey)
        index.settingsDidChange()
        let respectsOptOut = backend.text(of: oldAgentItem) == nil
        try writePNG(["Kilimanjaro shipping update"], to: firstURL)
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(60)], ofItemAtPath: firstURL.path)
        CaptureLibraryModel.shared.refresh()
        try await waitUntil("edited screenshot scanned while OCR is disabled") {
            library.items.first { $0.id == firstID }?.thumbnailKey != first.fingerprint
        }
        defaults.set(true, forKey: ScreendropPreferences.libraryReadsTextKey)
        let edited = try require(backend.libraryItems().first { $0.id == firstID })
        let hidesStaleOCR = edited.foldedText == nil && backend.text(of: edited) == nil
        index.settingsDidChange()
        try await waitUntil("edited screenshot read again") {
            index.entries[firstID]?.paragraphs.contains { $0.contains("Kilimanjaro") } == true
        }
        let keepsOnlyCurrentInsight = index.entries[firstID]?.insight == nil
        for (key, previous) in zip(indexKeys, previousDefaults) { defaults.set(previous, forKey: key) }
        index.settingsDidChange()
        try check(respectsOptOut && hidesStaleOCR && keepsOnlyCurrentInsight,
                  "F5 respects OCR opt-out: \(respectsOptOut). F5 hides stale agent OCR: \(hidesStaleOCR). F11 discards the old model title and keywords: \(keepsOnlyCurrentInsight).")
        try check(!(index.entries[firstID]?.paragraphs.joined().contains("Zanzibar") ?? true), "Old text kept after an edit")
        try await search("zanzibar", expect: [])
        print("CHECK: edit re-read")

        // A tall scrolling capture keeps a readable short side, so all of it is found.
        try writeTallPNG(to: scratch.appendingPathComponent("tall.png"))
        history.importScreenshot(from: scratch.appendingPathComponent("tall.png"))
        let tall = try require(history.items.first)
        try await waitUntil("tall capture read") { index.entries[tall.id.uuidString] != nil }
        let tallText = try require(index.entries[tall.id.uuidString]).paragraphs.joined(separator: " ")
        print("CHECK: tall capture \(tall.pixelWidth)×\(tall.pixelHeight) read: \(tallText)")
        for word in ["Harbour ferry timetable", "Glacier hike permit", "Aurora forecast tonight"] {
            try check(tallText.contains(word), "Tall capture lost \(word)")
        }
        try FileManager.default.removeItem(at: tall.url)
        history.removeTrashedItems(ids: [tall.id])
        try await waitUntil("tall capture removed") { index.entries[tall.id.uuidString] == nil }

        // A recording: its frames and its saved captions.
        let session = try RecordingSessionStore.createSession()
        try await movie(at: session.screenURL)
        var manifest = CaptureManifest()
        manifest.duration = 8; manifest.pixelWidth = 1280; manifest.pixelHeight = 720
        try session.writeCaptureManifest(manifest)
        var document = RecordingEditDocument(style: RecordingStudioStyle(), zoomEnabled: false, zoomCues: [])
        document.subtitleCues = [RecordingSubtitleCue(start: 0, end: 2, text: "Welcome to the"),
                                 RecordingSubtitleCue(start: 2, end: 4, text: "Serengeti walkthrough")]
        try session.writeEditDocument(document)
        await history.importRecordingSession(session)
        let recordingID = "recording:\(session.directoryURL.standardizedFileURL.path)"
        try await waitUntil("recording read") { index.entries[recordingID] != nil }
        let recording = try require(index.entries[recordingID])
        print("CHECK: recording \(recording.paragraphs) transcript \(recording.transcript ?? "nil")")
        try check(recording.transcript == "Welcome to the Serengeti walkthrough", "Transcript missing")
        try check(recording.paragraphs.contains { $0.contains("Okavango") }, "First frame not read")
        try check(recording.paragraphs.contains { $0.contains("Masai") }, "Later frames not read")
        try check(recording.paragraphs.count == 2, "Repeated frame text not merged")
        try await search("walkthrough serengeti", expect: [recordingID])
        try await search("ser walk", expect: [recordingID])
        try await search(#""serengeti walk""#, expect: [])
        try await search("masai mara", expect: [recordingID])
        // A tag, a rename or opening Studio rewrites project.json; the text stands.
        try session.updateProjectMetadata { $0.tags = ["demo"] }
        CaptureLibraryModel.shared.refresh()
        try await waitUntil("tag seen", timeout: .seconds(5)) {
            CaptureLibraryModel.shared.items.first { $0.id == recordingID }?.tags == ["demo"]
        }
        try check(!index.pendingIDs.contains(recordingID) && index.entries[recordingID] == recording,
                  "Touching project.json queued the recording to be read again")
        print("CHECK: project.json changes keep a recording's text")

        // Off stops reading and keeps the index; on again reads what was missed.
        UserDefaults.standard.set(false, forKey: ScreendropPreferences.libraryReadsTextKey)
        index.settingsDidChange()
        try writePNG(["Patagonia expenses"], to: scratch.appendingPathComponent("second.png"))
        history.importScreenshot(from: scratch.appendingPathComponent("second.png"))
        let secondID = try require(history.items.first).id.uuidString
        try await waitUntil("Library sees the second screenshot", timeout: .seconds(5)) {
            CaptureLibraryModel.shared.items.contains { $0.id == secondID }
        }
        try await Task.sleep(for: .seconds(3))
        try check(index.entries[secondID] == nil && index.pendingIDs.isEmpty, "Read while off")
        try await search("kilimanjaro", expect: [])
        UserDefaults.standard.set(true, forKey: ScreendropPreferences.libraryReadsTextKey)
        index.settingsDidChange()
        try await waitUntil("second screenshot read once on") { index.entries[secondID] != nil }
        try await search("kilimanjaro", expect: [firstID])
        print("CHECK: switch off and on")

        // Deleting a capture removes its entry; an empty scan removes nothing.
        let second = try require(history.items.first { $0.id.uuidString == secondID })
        try FileManager.default.removeItem(at: second.url)
        history.removeTrashedItems(ids: [second.id])
        try await waitUntil("deleted capture's entry removed") {
            index.entries[secondID] == nil && !FileManager.default.fileExists(atPath: store.url(for: secondID).path)
        }
        index.sync([], isComplete: true)
        try await Task.sleep(for: .milliseconds(500))
        try check(index.entries[firstID] != nil && index.entries[recordingID] != nil, "An empty scan wiped the index")
        try check(store.loadAll().keys.sorted() == [firstID, recordingID].sorted(), "An empty scan removed index files")
        // History or the Recordings folder read in part: nothing missing is removed.
        index.sync(CaptureLibraryModel.shared.items.filter { $0.id != firstID }, isComplete: false)
        try await Task.sleep(for: .milliseconds(500))
        try check(index.entries[firstID] != nil && FileManager.default.fileExists(atPath: store.url(for: firstID).path),
                  "A partial scan removed an entry")
        CaptureLibraryModel.shared.refresh()
        print("CHECK: delete, empty scan and partial scan")

        try await sourceChecks(scratch: scratch, recordingID: recordingID)
        try await redactionChecks()
        try await openEditorChecks()
        try await heldEntryChecks()
    }

    /// A recording open in Studio isn't read while the editor may hold a mask its files lack, and is
    /// read with that mask once the editor closes.
    static func openEditorChecks() async throws {
        let history = ScreenshotHistoryStore.shared
        let index = CaptureLibraryIndex.shared
        let model = CaptureLibraryModel.shared
        var manifest = CaptureManifest()
        manifest.duration = 8; manifest.pixelWidth = 1280; manifest.pixelHeight = 720
        let open = try RecordingSessionStore.createSession()
        let closed = try RecordingSessionStore.createSession()
        for session in [open, closed] {
            try await movie(at: session.screenURL, firstLine: "VAULTCODE 55107", secondLine: "VAULTCODE 55107")
            try session.writeCaptureManifest(manifest)
        }
        let openID = "recording:\(open.directoryURL.standardizedFileURL.path)"
        let closedID = "recording:\(closed.directoryURL.standardizedFileURL.path)"

        // The mask lives only in Studio: the package is read-only, so its draft can't be written.
        let mask = RecordingRedaction(start: 0, end: 8, rect: CGRect(x: 0, y: 0, width: 1, height: 1), mode: .blur, strength: 1)
        let snapshot = try CaptureSessionSnapshots(directory: open.sessionSnapshotsURL).keep(
            document: CaptureSessionSnapshots.encode(RecordingEditDocument(style: .init(), zoomEnabled: false, zoomCues: [], redactions: [mask])),
            openedAt: Date())[0]
        let studio = RecordingStudioModel(url: open.directoryURL)
        await studio.load()
        try check(studio.isLoaded, "Studio did not open the fixture: \(studio.loadError ?? "")")
        try check(chmod(open.directoryURL.path, 0o555) == 0, "Could not make the recording read-only")
        studio.revertToSession(snapshot)
        try await waitUntil("mask restored in Studio", timeout: .seconds(10)) { !studio.hasRunningWork }
        try check(studio.redactions == [mask] && !FileManager.default.fileExists(atPath: open.draftDocumentURL.path),
                  "Fixture did not leave the mask only in Studio")

        await history.importRecordingSession(open)
        await history.importRecordingSession(closed)
        try await waitUntil("the recording without an editor read") {
            index.entries[closedID]?.paragraphs.joined(separator: " ").contains("VAULTCODE") == true
        }
        try check(index.entries[openID] == nil && !index.pendingIDs.contains(openID),
                  "The index read a recording open in Studio: \(index.entries[openID]?.paragraphs ?? [])")

        _ = chmod(open.directoryURL.path, 0o755)
        studio.teardown()
        try check(open.loadDraftDocument()?.redactions == [mask], "Closing Studio did not keep the mask")
        model.refresh()
        try await waitUntil("the closed recording read with its mask") {
            guard let entry = index.entries[openID] else { return false }
            return CaptureTextIndexPlan.redactionTag(in: entry.fingerprint) != nil
        }
        let text = try require(index.entries[openID]).paragraphs.joined(separator: " ")
        try check(!text.localizedCaseInsensitiveContains("VAULTCODE") && !text.contains("55107"),
                  "The recording closed in Studio was read without its mask: \(text)")
        print("CHECK: a recording open in Studio waits, then is read with Studio's mask")
    }

    /// A recording indexed and titled before Studio masked it: while the mask lives only in Studio, its text,
    /// search, title and the agent tools' copies are out of sight. A recording open with no such mask stays searchable.
    static func heldEntryChecks() async throws {
        let history = ScreenshotHistoryStore.shared
        let index = CaptureLibraryIndex.shared
        let model = CaptureLibraryModel.shared
        // A stand-in model titles each capture with the code it read.
        UserDefaults.standard.set(true, forKey: ScreendropPreferences.libraryUsesIntelligenceKey)
        UserDefaults.standard.set(true, forKey: ScreendropPreferences.libraryInsightsIncludeExistingKey)
        index.modelAvailability = { true }
        index.describer = { _, entry, _ in
            let text = entry.paragraphs.joined(separator: " ")
            return .insight(CaptureInsight(title: ["SIGNALCODE", "LEDGERCODE"].first { text.contains($0) }))
        }
        var manifest = CaptureManifest()
        manifest.duration = 8; manifest.pixelWidth = 1280; manifest.pixelHeight = 720
        let masked = try RecordingSessionStore.createSession()
        let plain = try RecordingSessionStore.createSession()
        for (session, code) in [(masked, "SIGNALCODE 31415"), (plain, "LEDGERCODE 66218")] {
            try await movie(at: session.screenURL, firstLine: code, secondLine: code)
            try session.writeCaptureManifest(manifest)
            await history.importRecordingSession(session)
        }
        let maskedID = "recording:\(masked.directoryURL.standardizedFileURL.path)"
        let plainID = "recording:\(plain.directoryURL.standardizedFileURL.path)"
        index.settingsDidChange()
        try await waitUntil("both recordings read and titled") {
            index.visibleInsight(maskedID)?.title == "SIGNALCODE" && index.visibleInsight(plainID)?.title == "LEDGERCODE"
        }
        try await search("SIGNALCODE", expect: [maskedID])

        let plainStudio = RecordingStudioModel(url: plain.directoryURL)
        await plainStudio.load()
        defer { plainStudio.teardown() }
        // The mask lives only in Studio: the package is read-only, so its draft can't be written.
        let mask = RecordingRedaction(start: 0, end: 8, rect: CGRect(x: 0, y: 0, width: 1, height: 1), mode: .blur, strength: 1)
        let snapshot = try CaptureSessionSnapshots(directory: masked.sessionSnapshotsURL).keep(
            document: CaptureSessionSnapshots.encode(RecordingEditDocument(style: .init(), zoomEnabled: false, zoomCues: [], redactions: [mask])),
            openedAt: Date())[0]
        let studio = RecordingStudioModel(url: masked.directoryURL)
        await studio.load()
        defer {
            _ = chmod(masked.directoryURL.path, 0o755)
            studio.teardown()
        }
        try check(plainStudio.isLoaded && studio.isLoaded, "Studio did not open the fixtures")
        // A read already queued on the main actor when Restore applies the mask finds nothing.
        let queuedAfterRestore = Task(priority: .high) { @MainActor in exposedCopies(of: maskedID) }
        studio.revertToSession(snapshot)
        try check(studio.redactions == [mask] && studio.holdsUnsavedRedactions(), "Restore did not apply its mask at once")
        let exposedAfterRestore = await queuedAfterRestore.value
        try check(exposedAfterRestore.isEmpty, "A read queued during Restore found the \(exposedAfterRestore.joined(separator: ", "))")
        // Before the debounced draft write, so the mask stays only in Studio.
        try check(chmod(masked.directoryURL.path, 0o555) == 0, "Could not make the recording read-only")
        try await waitUntil("mask restored in Studio", timeout: .seconds(10)) { studio.redactions == [mask] && !studio.hasRunningWork }
        try check(!FileManager.default.fileExists(atPath: masked.draftDocumentURL.path), "Fixture wrote the mask to disk")
        try await waitUntil("the held entry out of sight", timeout: .seconds(5)) { index.entries[maskedID] == nil }
        let item = try require(model.items.first { $0.id == maskedID })
        let agent = AgentLiveBackend.item(item)
        try check(index.foldedText[maskedID] == nil && index.visibleInsight(maskedID) == nil && item.modelTitle == nil
                  && AgentLiveBackend().text(of: agent) == nil && agent.foldedText == nil && agent.modelTitle == nil,
                  "A held recording's text, title or agent copy stayed visible")
        try await search("SIGNALCODE", expect: [])
        try check(index.entries[plainID] != nil && index.visibleInsight(plainID)?.title == "LEDGERCODE",
                  "A recording open with no unsaved mask lost its text or title")
        try await search("LEDGERCODE", expect: [plainID])

        // Closing writes the mask: the old entry is purged, not restored, and read again with the mask.
        try check(chmod(masked.directoryURL.path, 0o755) == 0, "Could not make the recording writable")
        studio.teardown()
        model.refresh()
        try await waitUntil("the masked recording read again with its mask") {
            guard let entry = index.entries[maskedID] else { return false }
            return CaptureTextIndexPlan.redactionTag(in: entry.fingerprint) != nil
        }
        let text = try require(index.entries[maskedID]).paragraphs.joined(separator: " ")
        try check(!text.contains("SIGNALCODE") && !text.contains("31415"), "The released entry kept unmasked text: \(text)")
        try await search("SIGNALCODE", expect: [])

        // Add Redaction writes its mask at once, so the hold ends in the same turn; the old entry must go with it.
        let queuedAfterAdd = Task(priority: .high) { @MainActor in exposedCopies(of: plainID) }
        plainStudio.beginRedaction()
        plainStudio.workingVideoCropRect = mask.rect
        plainStudio.addRedaction()
        try check(plain.loadDraftDocument()?.redactions.first?.rect == mask.rect && !plainStudio.holdsUnsavedRedactions(),
                  "Add Redaction did not write its mask")
        let exposedAfterAdd = await queuedAfterAdd.value
        try check(exposedAfterAdd.isEmpty, "A read queued during Add Redaction found the old \(exposedAfterAdd.joined(separator: ", "))")
        try await waitUntil("the recording read again with its new mask while open") {
            guard let entry = index.entries[plainID] else { return false }
            return CaptureTextIndexPlan.redactionTag(in: entry.fingerprint) != nil
        }
        let plainText = try require(index.entries[plainID]).paragraphs.joined(separator: " ")
        try check(!plainText.contains("LEDGERCODE") && !plainText.contains("66218"), "The re-read kept unmasked text: \(plainText)")
        try await search("LEDGERCODE", expect: [])
        print("CHECK: an indexed recording masked only in Studio hides its text, search, title and agent copies at once, until the mask is written; a written mask drops the old entry at once")
    }

    /// The index loads its store once per process, so startup runs in a child with its own home inside this one.
    static func startupChecksInFreshProcess() throws {
        let home = URL(fileURLWithPath: try require(ProcessInfo.processInfo.environment["CFFIXED_USER_HOME"], "No temporary home"))
            .appendingPathComponent("startup", isDirectory: true)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: false)
        let child = Process()
        child.executableURL = try require(Bundle.main.executableURL, "No executable")
        child.arguments = ["--startup"]
        child.environment = ProcessInfo.processInfo.environment.merging(["CFFIXED_USER_HOME": home.path]) { $1 }
        try child.run()
        child.waitUntilExit()
        try check(child.terminationStatus == 0, "Library index startup checks failed")
    }

    /// Studio changes a hold while the store loads. A live mask keeps the stored entry out of sight and
    /// gives it back on an unchanged disk; a mask Add Redaction saved drops the old entry before it can show.
    static func startupChecks() async throws {
        let support = ScreendropStorage.applicationSupportDirectory
        try check(support.path.contains("/tmp/screendrop-idle-save-") && support.path.contains("/startup/"),
                  "Storage is outside the startup home: \(support.path)")
        let history = ScreenshotHistoryStore.shared
        let index = CaptureLibraryIndex.shared
        let library = CaptureLibraryModel.shared
        let store = CaptureTextIndexStore(directory: support.appendingPathComponent("Library Index", isDirectory: true))
        UserDefaults.standard.set(true, forKey: ScreendropPreferences.libraryReadsTextKey)
        UserDefaults.standard.set(true, forKey: ScreendropPreferences.libraryUsesIntelligenceKey)
        UserDefaults.standard.set(true, forKey: ScreendropPreferences.libraryInsightsIncludeExistingKey)
        index.modelAvailability = { true }
        index.describer = { _, _, _ in .insight(CaptureInsight(title: nil)) }
        var manifest = CaptureManifest()
        manifest.duration = 8; manifest.pixelWidth = 1280; manifest.pixelHeight = 720
        let held = try RecordingSessionStore.createSession()
        let saved = try RecordingSessionStore.createSession()
        // Not open in Studio: its entry shows once the store publishes.
        let other = try RecordingSessionStore.createSession()
        for (session, code) in [(held, "HOLDCODE 27182"), (saved, "SAVEDCODE 16180"), (other, "OTHERCODE 14142")] {
            try await movie(at: session.screenURL, firstLine: code, secondLine: code)
            try session.writeCaptureManifest(manifest)
            await history.importRecordingSession(session)
        }
        let heldID = "recording:\(held.directoryURL.standardizedFileURL.path)"
        let savedID = "recording:\(saved.directoryURL.standardizedFileURL.path)"
        let control = "recording:\(other.directoryURL.standardizedFileURL.path)"

        // The last scan before startup has no mask, and the stored entries were read from it.
        library.refresh()
        try await waitUntil("the scan before startup", timeout: .seconds(20)) {
            !library.isLoading && [heldID, savedID, control].allSatisfy { id in library.items.contains { $0.id == id } }
        }
        var scanned: [String: String] = [:]
        for (id, code) in [(heldID, "HOLDCODE"), (savedID, "SAVEDCODE"), (control, "OTHERCODE")] {
            let item = try require(library.items.first { $0.id == id })
            try check(CaptureTextIndexPlan.redactionTag(in: item.thumbnailKey) == nil, "The fixture scan already has a mask")
            scanned[id] = item.thumbnailKey
            try store.save(CaptureTextEntry(id: id, fingerprint: item.thumbnailKey, paragraphs: [code], insight: .init(title: code)))
        }

        let mask = RecordingRedaction(start: 0, end: 8, rect: CGRect(x: 0, y: 0, width: 1, height: 1), mode: .blur, strength: 1)
        let snapshot = try CaptureSessionSnapshots(directory: held.sessionSnapshotsURL).keep(
            document: CaptureSessionSnapshots.encode(RecordingEditDocument(style: .init(), zoomEnabled: false, zoomCues: [], redactions: [mask])),
            openedAt: Date())[0]
        let heldStudio = RecordingStudioModel(url: held.directoryURL)
        let savedStudio = RecordingStudioModel(url: saved.directoryURL)
        await heldStudio.load()
        await savedStudio.load()
        defer {
            _ = chmod(held.directoryURL.path, 0o755)
            heldStudio.teardown()
            savedStudio.teardown()
        }
        try check(heldStudio.isLoaded && savedStudio.isLoaded, "Studio did not open the startup fixtures")
        // The live mask stays only in Studio: the package is read-only.
        try check(chmod(held.directoryURL.path, 0o555) == 0, "Could not make the held recording read-only")
        heldStudio.revertToSession(snapshot)
        try check(heldStudio.holdsUnsavedRedactions(), "The held fixture has no live mask")

        // The store starts loading, and Add Redaction saves a mask before it can publish.
        index.start()
        savedStudio.beginRedaction()
        savedStudio.workingVideoCropRect = mask.rect
        savedStudio.addRedaction()
        try check(saved.loadDraftDocument()?.redactions.first?.rect == mask.rect && !savedStudio.holdsUnsavedRedactions(),
                  "Add Redaction did not save its mask")
        try check(index.entries[control] == nil, "The store published before the mask was saved")
        let deadline = ContinuousClock.now + .seconds(10)
        while index.entries[control] == nil {
            try check(ContinuousClock.now < deadline, "The store did not load")
            try await Task.sleep(for: .milliseconds(2))
        }
        try check(library.items.first { $0.id == savedID }?.thumbnailKey == scanned[savedID], "A new scan ran before the check")
        let exposedHeld = exposedCopies(of: heldID), exposedSaved = exposedCopies(of: savedID)
        try check(exposedHeld.isEmpty, "Startup showed the held recording's \(exposedHeld.joined(separator: ", "))")
        try check(exposedSaved.isEmpty, "Startup showed the saved-mask recording's old \(exposedSaved.joined(separator: ", "))")
        let stored = store.loadAll()
        try check(stored[heldID]?.paragraphs == ["HOLDCODE"] && stored[savedID] == nil,
                  "Startup dropped the held entry from disk or kept the stale one")
        try await search("SAVEDCODE", expect: [])
        try await search("HOLDCODE", expect: [])

        // Closed with its disk unchanged, the held recording gets its entry back.
        try await waitUntil("the held restore settled", timeout: .seconds(10)) { !heldStudio.hasRunningWork }
        heldStudio.teardown()
        try check(index.entries[heldID]?.paragraphs == ["HOLDCODE"], "The held entry did not come back on an unchanged disk")
        try await search("HOLDCODE", expect: [heldID])
        // The saved mask is read again.
        library.refresh()
        try await waitUntil("the saved-mask recording read again with its mask") {
            guard let entry = index.entries[savedID] else { return false }
            return CaptureTextIndexPlan.redactionTag(in: entry.fingerprint) != nil
        }
        let text = try require(index.entries[savedID]).paragraphs.joined(separator: " ")
        try check(!text.contains("SAVEDCODE") && !text.contains("16180"), "The re-read kept unmasked text: \(text)")
        print("CHECK: hold changes made while the store loads apply when it publishes: a live mask hides its entry and returns it on an unchanged disk; a saved mask drops the old one")
    }

    /// Which of an indexed recording's copies the Library or an agent could still read.
    @MainActor static func exposedCopies(of id: String) -> [String] {
        let index = CaptureLibraryIndex.shared
        let item = CaptureLibraryModel.shared.items.first { $0.id == id }
        let agent = item.map { AgentLiveBackend.item($0) }
        return [
            index.entries[id] != nil ? "entry" : nil,
            index.foldedText[id] != nil ? "search text" : nil,
            index.visibleInsight(id) != nil || item?.modelTitle != nil ? "title" : nil,
            agent.map { AgentLiveBackend().text(of: $0) != nil || $0.foldedText != nil || $0.modelTitle != nil } == true ? "agent copy" : nil,
        ].compactMap { $0 }
    }

    /// Redacted content must never enter OCR text or the frame sent to Apple Intelligence,
    /// and adding a redaction to an already-indexed recording rebuilds its entry.
    static func redactionChecks() async throws {
        let history = ScreenshotHistoryStore.shared
        let index = CaptureLibraryIndex.shared
        let model = CaptureLibraryModel.shared

        let session = try RecordingSessionStore.createSession()
        try await movie(at: session.screenURL, firstLine: "SECRETKEY 99421", secondLine: "PASSCODE 88312")
        var manifest = CaptureManifest()
        manifest.duration = 8; manifest.pixelWidth = 1280; manifest.pixelHeight = 720
        try session.writeCaptureManifest(manifest)
        await history.importRecordingSession(session)
        let id = "recording:\(session.directoryURL.standardizedFileURL.path)"

        // First indexed before any redaction: OCR reads both lines.
        try await waitUntil("unredacted recording read") { index.entries[id] != nil }
        let before = try require(index.entries[id])
        try check(before.paragraphs.joined(separator: " ").contains("SECRETKEY"), "Unredacted recording did not read SECRETKEY")
        try check(before.paragraphs.joined(separator: " ").contains("PASSCODE"), "Unredacted recording did not read PASSCODE")
        try await search("SECRETKEY", expect: [id])

        // Add a full-frame redaction covering the text band for the whole recording.
        var redactedDoc = RecordingEditDocument(style: RecordingStudioStyle(), zoomEnabled: false, zoomCues: [])
        redactedDoc.redactions = [
            RecordingRedaction(start: 0, end: 8, rect: CGRect(x: 0.0, y: 0.0, width: 1.0, height: 0.45), mode: .blur, strength: 1.0)
        ]
        try session.writeEditDocument(redactedDoc)
        model.refresh()
        try await waitUntil("redacted recording rebuilt") {
            guard let entry = index.entries[id] else { return false }
            return entry.fingerprint != before.fingerprint && CaptureTextIndexPlan.redactionTag(in: entry.fingerprint) != nil
        }
        let after = try require(index.entries[id])
        let joined = after.paragraphs.joined(separator: " ")
        try check(!joined.localizedCaseInsensitiveContains("SECRETKEY") && !joined.localizedCaseInsensitiveContains("PASSCODE")
                  && !joined.contains("99421") && !joined.contains("88312"),
                  "Redacted recording leaked secret into OCR index: \(after.paragraphs)")
        try await search("SECRETKEY", expect: [])
        try await search("PASSCODE", expect: [])
        let item = try require(model.items.first { $0.id == id })
        let insightImage = try require(await CaptureLibraryIndex.image(for: item), "Redacted insight image missing")
        let insightText = try ImageTextRecognizer.recognizeLines(in: insightImage).map(\.text).joined(separator: " ")
        try check(!insightText.localizedCaseInsensitiveContains("SECRETKEY") && !insightText.contains("99421"),
                  "Redacted insight image leaked secret: \(insightText)")

        // With OCR switched off, adding a new draft redaction purges old OCR & insights from memory and disk.
        let second = try RecordingSessionStore.createSession()
        try await movie(at: second.screenURL, firstLine: "SECRETKEY 99421", secondLine: "PASSCODE 88312")
        try second.writeCaptureManifest(manifest)
        await history.importRecordingSession(second)
        let secondID = "recording:\(second.directoryURL.standardizedFileURL.path)"
        try await waitUntil("second unredacted recording read") {
            index.entries[secondID]?.paragraphs.joined(separator: " ").contains("SECRETKEY") == true
        }
        UserDefaults.standard.set(false, forKey: ScreendropPreferences.libraryReadsTextKey)
        index.settingsDidChange()
        try second.writeDraftDocument(redactedDoc)
        // Before refresh even runs, export title must not reuse an insight from a stale redaction state.
        try check(index.visibleInsight(for: second) == nil, "Stale insight leaked for newly redacted session before scan")
        model.refresh()
        try await waitUntil("draft redaction fingerprint scanned", timeout: .seconds(10)) {
            model.items.first(where: { $0.id == secondID })?.thumbnailKey.contains(":r=") == true
        }
        let diskStore = CaptureTextIndexStore(directory: ScreendropStorage.applicationSupportDirectory.appendingPathComponent("Library Index", isDirectory: true))
        try check(index.entries[secondID] == nil && index.foldedText[secondID] == nil,
                  "Stale OCR entry remained in memory after redaction change with OCR off")
        try check(diskStore.loadAll()[secondID] == nil,
                  "Stale OCR entry remained on disk after redaction change with OCR off")
        UserDefaults.standard.set(true, forKey: ScreendropPreferences.libraryReadsTextKey)
        index.settingsDidChange()

        // Dangling edit.json and dangling edit.draft.json must fail closed (no Guide still, no insight image).
        for (label, createDangling) in [
            ("dangling edit.json", { (s: RecordingSession) throws in
                try FileManager.default.createSymbolicLink(at: s.editDocumentURL, withDestinationURL: s.directoryURL.appendingPathComponent("Missing.json"))
            }),
            ("dangling edit.draft.json", { (s: RecordingSession) throws in
                try s.writeEditDocument(RecordingEditDocument(style: RecordingStudioStyle(), zoomEnabled: false, zoomCues: []))
                try FileManager.default.createSymbolicLink(at: s.draftDocumentURL, withDestinationURL: s.directoryURL.appendingPathComponent("MissingDraft.json"))
            }),
        ] {
            let danglingSession = try RecordingSessionStore.createSession()
            try await movie(at: danglingSession.screenURL, firstLine: "SECRETKEY 99421", secondLine: "PASSCODE 88312")
            try danglingSession.writeCaptureManifest(manifest)
            try createDangling(danglingSession)
            var threw = false
            do { _ = try danglingSession.editDocumentForRendering() } catch { threw = true }
            try check(threw, "\(label): editDocumentForRendering did not throw")
            try check(CaptureLibraryScanner.redactionTag(for: danglingSession) == CaptureTextIndexPlan.unreadableRedactionTag,
                      "\(label): scanner did not mark redactions unreadable")
            let scanned = CaptureLibraryScanner.scan(
                history: [], historyDirectory: ScreendropStorage.applicationSupportDirectory, excludingSessionPath: nil
            ).items
            let danglingID = "recording:\(danglingSession.directoryURL.standardizedFileURL.path)"
            let danglingItem = try require(scanned.first { $0.id == danglingID })
            let frame = await CaptureLibraryIndex.image(for: danglingItem)
            try check(frame == nil, "\(label): insight image returned raw frame")
        }

        // Round 3 checks: model submission fence before rescan, live edit title resolution,
        // and bounded deferral of unavailable video preview frames.
        let prevDescriber = index.describer
        let prevAvailability = index.modelAvailability
        let prevUsesIntelligence = UserDefaults.standard.bool(forKey: ScreendropPreferences.libraryUsesIntelligenceKey)
        let prevIncludeExisting = UserDefaults.standard.bool(forKey: ScreendropPreferences.libraryInsightsIncludeExistingKey)
        defer {
            index.describer = prevDescriber
            index.modelAvailability = prevAvailability
            UserDefaults.standard.set(prevUsesIntelligence, forKey: ScreendropPreferences.libraryUsesIntelligenceKey)
            UserDefaults.standard.set(prevIncludeExisting, forKey: ScreendropPreferences.libraryInsightsIncludeExistingKey)
            index.settingsDidChange()
        }
        UserDefaults.standard.set(true, forKey: ScreendropPreferences.libraryUsesIntelligenceKey)
        UserDefaults.standard.set(true, forKey: ScreendropPreferences.libraryInsightsIncludeExistingKey)

        // 1. Model submission checks current on-disk redactions even before the Library rescans.
        let preScan = try RecordingSessionStore.createSession()
        try await movie(at: preScan.screenURL, firstLine: "SECRETKEY 99421", secondLine: "PASSCODE 88312")
        try preScan.writeCaptureManifest(manifest)
        await history.importRecordingSession(preScan)
        let preScanID = "recording:\(preScan.directoryURL.standardizedFileURL.path)"
        try await waitUntil("pre-scan recording indexed") {
            index.entries[preScanID]?.paragraphs.joined().contains("SECRETKEY") == true
        }
        let staleItem = try require(model.items.first { $0.id == preScanID })
        var leakedPreRedactionOCR = false
        index.describer = { supplied, entry, _ in
            if supplied.id == preScanID && entry.paragraphs.joined().contains("SECRETKEY") {
                leakedPreRedactionOCR = true
            }
            return .insight(CaptureInsight(title: nil))
        }
        try preScan.writeDraftDocument(redactedDoc)
        index.modelAvailability = { true }
        index.sync([staleItem], isComplete: false)
        try await waitUntil("stale pre-scan entry purged", timeout: .seconds(5)) {
            index.entries[preScanID]?.paragraphs.joined().contains("SECRETKEY") != true
        }
        try check(!leakedPreRedactionOCR, "Model boundary received stale pre-redaction OCR before rescan")

        // 2. Live edit document overrides cached pre-redaction model title even before saving to disk.
        index.modelAvailability = { false }
        index.settingsDidChange()
        let liveSession = try RecordingSessionStore.createSession()
        try await movie(at: liveSession.screenURL, firstLine: "LIVETITLE 77321", secondLine: "LIVETITLE 77321")
        try liveSession.writeCaptureManifest(manifest)
        await history.importRecordingSession(liveSession)
        let liveID = "recording:\(liveSession.directoryURL.standardizedFileURL.path)"
        try await waitUntil("live recording indexed") {
            index.entries[liveID]?.paragraphs.joined().contains("LIVETITLE") == true
        }
        let liveItem = try require(model.items.first { $0.id == liveID })
        let privateTitle = "Private Synthetic Phrase 99421"
        index.describer = { supplied, _, _ in
            .insight(CaptureInsight(title: supplied.id == liveID ? privateTitle : nil))
        }
        index.modelAvailability = { true }
        index.sync([liveItem], isComplete: false)
        try await waitUntil("live model title stored", timeout: .seconds(8)) {
            index.visibleInsight(for: liveSession)?.title == privateTitle
        }
        let emptyTranscript = RecordingTranscript(words: [], cues: [])
        let fullTimeline = RecordingClipTimeline.full(sourceDuration: manifest.duration)
        let liveTitle = RecordingAgentPromptExport.plan(for: liveSession, document: redactedDoc,
            timeline: fullTimeline, transcript: emptyTranscript, hasCuts: false).title
        try check(!liveTitle.contains(privateTitle), "Live redacted export reused stale pre-redaction title: \(liveTitle)")
        let visible = RecordingAgentPromptExport.plan(for: liveSession, timeline: fullTimeline,
            transcript: emptyTranscript, hasCuts: false)
        try check(visible.title == privateTitle, "The narration title fixture did not reach the unedited prompt")
        var silentDocument = RecordingEditDocument(style: .init(), zoomEnabled: false, zoomCues: [])
        silentDocument.audioVolume = 0
        silentDocument.showsSubtitles = false
        let silent = RecordingAgentPromptExport.plan(for: liveSession, document: silentDocument,
            timeline: fullTimeline, transcript: emptyTranscript, hasCuts: false)
        try check(silent.title != privateTitle, "F10: an exported prompt carried a model title from hidden narration")

        // 3. Unavailable preview frame on a newer recording is deferred so an older healthy recording proceeds.
        index.modelAvailability = { false }
        index.settingsDidChange()
        let healthySession = try RecordingSessionStore.createSession()
        try await movie(at: healthySession.screenURL, firstLine: "Healthy clip alpha", secondLine: "Healthy clip beta")
        try healthySession.writeCaptureManifest(manifest)
        await history.importRecordingSession(healthySession)
        let healthyID = "recording:\(healthySession.directoryURL.standardizedFileURL.path)"
        let brokenSession = try RecordingSessionStore.createSession()
        try await movie(at: brokenSession.screenURL, firstLine: "Broken clip alpha", secondLine: "Broken clip beta")
        var newerManifest = manifest
        newerManifest.createdAt = Date().addingTimeInterval(120)
        try brokenSession.writeCaptureManifest(newerManifest)
        await history.importRecordingSession(brokenSession)
        let brokenID = "recording:\(brokenSession.directoryURL.standardizedFileURL.path)"
        try await waitUntil("healthy and broken recordings indexed") {
            index.entries[healthyID] != nil && index.entries[brokenID] != nil
        }
        let healthyItem = try require(model.items.first { $0.id == healthyID })
        let brokenItem = try require(model.items.first { $0.id == brokenID })
        try Data("unavailable synthetic frame".utf8).write(to: brokenSession.screenURL, options: .atomic)
        var describedHealthy = false
        index.describer = { supplied, _, _ in
            if supplied.id == healthyID { describedHealthy = true }
            return .insight(CaptureInsight(title: nil))
        }
        index.modelAvailability = { true }
        index.sync([brokenItem, healthyItem], isComplete: false)
        try await waitUntil("healthy recording described despite broken newer preview", timeout: .seconds(8)) {
            describedHealthy
        }

        // 4. Mixed-version package (format-99 saved edit under format-7 draft) must fail closed
        // across editDocumentForRendering, Guide preparation, Library OCR/insight, without writes.
        let mixedSession = try RecordingSessionStore.createSession()
        try await movie(at: mixedSession.screenURL, firstLine: "MIXEDSECRET 55123", secondLine: "MIXEDSECRET 55123")
        try mixedSession.writeCaptureManifest(manifest)
        var futureEdit = redactedDoc
        futureEdit.formatVersion = 99
        let futureBytes = try CaptureManifest.encoder.encode(futureEdit)
        try futureBytes.write(to: mixedSession.editDocumentURL, options: .atomic)
        // Written as bytes: the app refuses to write a draft beside a newer-format edit.
        try CaptureManifest.encoder.encode(RecordingEditDocument(style: RecordingStudioStyle(), zoomEnabled: false, zoomCues: []))
            .write(to: mixedSession.draftDocumentURL, options: .atomic)
        let mixedBefore = try Set(FileManager.default.contentsOfDirectory(atPath: mixedSession.directoryURL.path))
        var rejectedMixed = false
        do {
            _ = try mixedSession.editDocumentForRendering()
        } catch RecordingPackageMedia.ValidationError.unsupportedFormatVersion(99) {
            rejectedMixed = true
        }
        try check(rejectedMixed, "Mixed-version editDocumentForRendering did not throw unsupportedFormatVersion(99)")
        let mixedScanned = CaptureLibraryScanner.scan(
            history: [], historyDirectory: ScreendropStorage.applicationSupportDirectory, excludingSessionPath: nil
        ).items
        let mixedID = "recording:\(mixedSession.directoryURL.standardizedFileURL.path)"
        let mixedItem = try require(mixedScanned.first { $0.id == mixedID })
        try check(mixedItem.thumbnailKey.hasSuffix(CaptureTextIndexPlan.unreadableRedactionTag),
                  "Mixed-version scanner did not mark redactions unreadable")
        let mixedFrame = await CaptureLibraryIndex.image(for: mixedItem)
        try check(mixedFrame == nil, "Mixed-version package leaked an insight frame")
        let mixedAfter = try Set(FileManager.default.contentsOfDirectory(atPath: mixedSession.directoryURL.path))
        try check(mixedAfter == mixedBefore, "Mixed-version scan wrote into the package: \(mixedAfter.subtracting(mixedBefore))")

        // 5. Open read-only Studio editor must not bypass the two-sidecar version check for Guide/Agent Prompt.
        let roStudio = RecordingStudioModel(url: mixedSession.directoryURL)
        let registry = StudioProjectRegistry.shared
        await roStudio.load()
        defer {
            registry.unregister(roStudio)
            roStudio.teardown()
        }
        try check(roStudio.isLoaded && roStudio.isReadOnlyNewerFormat && roStudio.withholdsNewerFormatPreview,
                  "Read-only Studio fixture did not withhold newer-format preview")
        registry.register(roStudio)
        try check(registry.document(for: mixedSession.directoryURL) == nil,
                  "Read-only newer-format Studio supplied a deliverable document via StudioProjectRegistry")
        let liveV7 = RecordingEditDocument(style: RecordingStudioStyle(), zoomEnabled: false, zoomCues: [])
        var guideThrew = false
        do { _ = try await RecordingStepsExport.prepare(session: mixedSession, document: liveV7) { _ in } }
        catch RecordingPackageMedia.ValidationError.unsupportedFormatVersion(99) { guideThrew = true }
        var promptThrew = false
        do { _ = try await RecordingAgentPromptExport.write(session: mixedSession, document: liveV7, to: mixedSession.directoryURL) }
        catch RecordingPackageMedia.ValidationError.unsupportedFormatVersion(99) { promptThrew = true }
        try check(guideThrew && promptThrew,
                  "Evidence entry points did not enforce two-sidecar version guard for live documents")
        print("CHECK: Library OCR and insight image hide redacted content, rebuild on change, purge when OCR is off, fail closed on dangling/mixed-version/read-only-Studio edits, fence pre-scan model/live export, and defer unavailable previews")
    }

    /// The source app and window: History rows written before it decode, and
    /// `app:` narrows search with words, recognized text, tags and kinds.
    static func sourceChecks(scratch: URL, recordingID: String) async throws {
        let history = ScreenshotHistoryStore.shared
        let model = CaptureLibraryModel.shared
        let chrome = CaptureSource(bundleIdentifier: "com.google.Chrome", appName: "Google Chrome", windowTitle: "Quarterly payouts – Stripe")
        let safari = CaptureSource(bundleIdentifier: "com.apple.Safari", appName: "Safari", windowTitle: nil)

        let row = ScreenshotHistoryItem(id: UUID(), createdAt: .now, updatedAt: .now, fileName: "a.png", pixelWidth: 1, pixelHeight: 1, source: chrome)
        var json = try require(JSONSerialization.jsonObject(with: JSONEncoder().encode(row)) as? [String: Any])
        try check(json["source"] != nil, "Source not stored on the History row")
        try check(try JSONDecoder().decode(ScreenshotHistoryItem.self, from: JSONEncoder().encode(row)).source == chrome, "Source didn't round-trip")
        json["source"] = nil
        let old = try JSONDecoder().decode(ScreenshotHistoryItem.self, from: JSONSerialization.data(withJSONObject: json))
        try check(old.source == nil && old.fileName == "a.png", "A row without a source didn't decode")
        print("CHECK: History rows with and without a source decode")

        try writePNG(["Atacama invoice"], to: scratch.appendingPathComponent("chrome.png"))
        history.importScreenshot(from: scratch.appendingPathComponent("chrome.png"), source: chrome)
        let chromeID = try require(history.items.first).id.uuidString
        try writePNG(["Atacama itinerary"], to: scratch.appendingPathComponent("safari.png"))
        history.importScreenshot(from: scratch.appendingPathComponent("safari.png"), source: safari)
        let safariID = try require(history.items.first).id.uuidString
        try await waitUntil("both read") {
            CaptureLibraryIndex.shared.entries[chromeID] != nil && CaptureLibraryIndex.shared.entries[safariID] != nil
        }
        try check(model.items.first { $0.id == chromeID }?.source == chrome, "Library item lost its source")
        try await search("app:chrome", expect: [chromeID])
        try await search("APP:Safari", expect: [safariID])
        try await search("app:google", expect: [chromeID])
        try await search("app:chrome atacama", expect: [chromeID])
        try await search("atacama app:safari", expect: [safariID])
        try await search("app:safari invoice", expect: [])
        try await search("atacama", expect: [chromeID, safariID])
        try await search("stripe", expect: [chromeID])
        try await search("Google Chrome", expect: [chromeID])
        try await search("app:firefox", expect: [])
        try await search("tag:atacama", expect: [])

        history.setTag("client", applied: true, ids: [try require(UUID(uuidString: chromeID))])
        try await waitUntil("tag lands", timeout: .seconds(5)) { model.tags.contains("client") }
        model.tagFilter = "client"
        try await search("app:chrome", expect: [chromeID])
        try await search("app:safari", expect: [])
        model.tagFilter = nil
        model.filter = .recordings
        try await search("app:chrome", expect: [])
        model.filter = .all
        print("CHECK: app: with words, text, tags and kinds")

        // A recording keeps its source in the package's project metadata.
        let session = RecordingSession(directoryURL: URL(fileURLWithPath: String(recordingID.dropFirst("recording:".count)), isDirectory: true))
        try session.updateProjectMetadata { $0.source = CaptureSource(bundleIdentifier: "com.apple.Keynote", appName: "Keynote", windowTitle: "Roadmap") }
        model.refresh()
        try await search("app:keynote", expect: [recordingID])
        try await search("roadmap", expect: [recordingID])
        print("CHECK: recording source from project metadata")
    }
}

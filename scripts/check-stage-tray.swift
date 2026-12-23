// Built by check-stage-tray.sh with the app's sources: the real Stage Tray in a panel that is never shown, and so
// never active, which is how it stands while Finder is in front.
// Exits 1 when a check fails, 5 when Sukusho's folders aren't in the check's own home.
import AppKit
import SwiftUI

@main enum StageTrayCheck {
    static var failures = 0

    static func expect(_ ok: Bool, _ what: String) {
        print((ok ? "ok    " : "FAIL  ") + what)
        if !ok { failures += 1 }
    }

    static func settle(_ seconds: Double = 0.3) async { try? await Task.sleep(for: .seconds(seconds)) }

    static func main() async throws {
        setbuf(stdout, nil)
        let home = ProcessInfo.processInfo.environment["TRAY_CHECK_HOME"] ?? ""
        // Foundation gives a folder that exists as /tmp and one that doesn't yet as /private/tmp.
        func real(_ path: String) -> String { path.hasPrefix("/tmp/") ? "/private" + path : path }
        let support = real(StageTray.folder.path), temporary = real(ShelfReceivedFiles.root.path)
        guard home.hasPrefix("/private/tmp/"), support.hasPrefix(home + "/"), temporary.hasPrefix(home + "/") else {
            print("ABORT: Sukusho's storage isn't in the check's own home: \(support), \(temporary)")
            exit(5)
        }
        NSApplication.shared.setActivationPolicy(.prohibited)

        let desk = URL(fileURLWithPath: home).appending(path: "desk/files", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: desk, withIntermediateDirectories: true)
        let files = try ["a.txt", "b.txt", "c.txt"].map { name in
            let url = desk.appending(path: name, directoryHint: .notDirectory)
            try Data("x".utf8).write(to: url)
            return url
        }
        let tray = StageTray.shared
        _ = await tray.add(files)
        await settle()

        // As the shelf shows it: `cardHost` is what every card of it stands in.
        let view = StageTrayView { _, _ in }
        let size = NSHostingController(rootView: view).sizeThatFits(in: CGSize(width: 2000, height: 2000))
        let panel = NSPanel(contentRect: CGRect(origin: .zero, size: size), styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.isReleasedWhenClosed = false
        let host = ShakeToUpload.cardHost(view)
        host.frame = CGRect(origin: .zero, size: size)
        panel.contentView = host
        host.layoutSubtreeIfNeeded()
        await settle()
        host.layoutSubtreeIfNeeded()

        checkFirstPress(host)
        checkRunStaysBlue(host)
        checkDimmedPlaces(host)
        checkSizes()
        checkRemoveButton(tray.entries.map(\.id))
        checkDragOffers(files)
        try await checkGallery(desk)

        print(failures == 0 ? "Stage Tray check passed" : "Stage Tray check FAILED: \(failures)")
        exit(failures == 0 ? 0 : 1)
    }

    /// AppKit asks the view under the pointer, so each place a person presses is asked for its own.
    static func checkFirstPress(_ host: NSView) {
        func takesIt(_ point: NSPoint) -> Bool { host.hitTest(point)?.acceptsFirstMouse(for: nil) == true }
        guard let sheet = StageTraySheetView.first(in: host) else { return expect(false, "the tray has its sheet") }
        let items = sheet.visibleItems()
        expect(items.count == 3, "the sheet shows 3 files (\(items.count))")
        for item in items {
            let center = item.view.convert(NSPoint(x: item.view.bounds.midX, y: item.view.bounds.midY), to: host.superview)
            expect(takesIt(center), "the first press on \((item as? StageTrayItem)?.entry?.url.lastPathComponent ?? "a picture") counts")
        }
        let run = runCenter(host)
        expect(takesIt(host.convert(run, to: host.superview)), "the first press on Run counts")
        let clear = CGPoint(x: host.bounds.maxX - ShakeShelfView.margin - 60, y: ShakeShelfView.margin + 26)
        expect(takesIt(host.convert(flipped(clear, in: host), to: host.superview)), "the first press on Clear counts")
    }

    private static func flipped(_ point: CGPoint, in host: NSView) -> CGPoint {
        host.isFlipped ? point : CGPoint(x: point.x, y: host.bounds.height - point.y)
    }

    /// Run stands in the card's lower right corner.
    private static func runCenter(_ host: NSView) -> CGPoint {
        flipped(CGPoint(x: host.bounds.maxX - ShakeShelfView.margin - DS.Space.l - 20,
                        y: host.bounds.maxY - ShakeShelfView.margin - DS.Space.l - InspectorMetrics.controlHeight / 2), in: host)
    }

    static func checkRunStaysBlue(_ host: NSView) {
        guard let bitmap = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { return expect(false, "the card can be drawn") }
        host.cacheDisplay(in: host.bounds, to: bitmap)
        let scale = CGFloat(bitmap.pixelsWide) / host.bounds.width
        // Beside the words, at the button's right end.
        let x = Int((host.bounds.maxX - ShakeShelfView.margin - DS.Space.l - 6) * scale)
        let y = Int((host.bounds.height - ShakeShelfView.margin - DS.Space.l - InspectorMetrics.controlHeight / 2) * scale)
        let color = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.sRGB)
        let isBlue = color.map { $0.alphaComponent > 0.9 && $0.blueComponent > 0.7 && $0.blueComponent - $0.redComponent > 0.3 } ?? false
        expect(isBlue, "Run is blue in a card that isn't active (\(color.map(String.init(describing:)) ?? "nothing drawn"))")
    }

    static func checkDimmedPlaces(_ host: NSView) {
        guard let sheet = StageTraySheetView.first(in: host), let coordinator = sheet.delegate as? StageTraySheet.Coordinator else {
            return expect(false, "the sheet has its coordinator")
        }
        let before = sheet.subviews
        let paths: Set<IndexPath> = [IndexPath(item: 0, section: 0), IndexPath(item: 2, section: 0)]
        coordinator.showAway(paths)
        let added = sheet.subviews.filter { !before.contains($0) }
        let places = Set(paths.compactMap { sheet.layoutAttributesForItem(at: $0)?.frame.debugDescription })
        expect(added.count == 2 && Set(added.map(\.frame.debugDescription)) == places, "files dragged out stay in their places (\(added.count) of 2)")
        let behind = added.allSatisfy { away in
            sheet.visibleItems().allSatisfy { item in sheet.subviews.firstIndex(of: away)! < (sheet.subviews.firstIndex(of: item.view) ?? .max) }
        }
        expect(behind, "they stand behind the pictures")
        coordinator.showAway([])
        expect(sheet.subviews.count == before.count, "and go when the drag is over")
    }

    /// On received files there is no Replace row. Gallery adds a whole row once the images are ready.
    static func checkGallery(_ desk: URL) async throws {
        let folder = try ShelfReceivedFiles.makeFolder(in: ShelfReceivedFiles.root.appending(path: "drop"))
        let files = try ["one.png", "two.png"].map { name in
            let file = folder.appending(path: name)
            try Data("sample".utf8).write(to: file)
            return file
        }
        let model = ShelfOptimization(files: files, format: .same, optimizer: ImageOptimizer(toolsDirectory: desk, outputDirectory: desk.appending(path: "out")), effort: .fast) { _ in .lossless }
        let view = ShakeShelfHolding(model: model, offersCloud: true, workerSupportsGalleries: true) { _ in }
        func measure() -> CGSize { NSHostingController(rootView: view).sizeThatFits(in: CGSize(width: 2000, height: 2000)) }
        let size = measure()
        let panel = NSPanel(contentRect: CGRect(origin: .zero, size: size), styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.isReleasedWhenClosed = false
        panel.contentView = ShakeToUpload.shared.fitting(view, in: panel)
        panel.contentView?.layoutSubtreeIfNeeded()
        // Mark the rows settled without waiting for an encoder or contacting Cloud.
        model.stop()
        _ = model.noteSaved(model.rows.map { ($0.id, .saved($0.file)) })
        expect(ShakeShelfFiles.canShareGallery(model.galleryCandidates, workerSupportsGalleries: true), "the two files qualify for Gallery")
        await settle()
        panel.contentView?.layoutSubtreeIfNeeded()
        await settle()
        let final = measure()
        expect(panel.frame.height >= final.height, "Gallery fits when processing ends (initial \(size.height), panel \(panel.frame.height), required \(final.height))")
    }

    static func checkSizes() {
        let row = StageTraySheet.pictureSize(count: 5, isDragOver: false).height + StageTraySheet.nameHeight
        let gap = StageTraySheet.spacing.height, picture = StageTraySheet.pictureSize(count: 14, isDragOver: false).height
        func height(_ count: Int, _ isDragOver: Bool = false) -> CGFloat { StageTraySheet.height(count: count, isDragOver: isDragOver) }
        expect(height(5) == 2 * row + gap && height(8) == height(5), "5 to 8 files take two rows")
        expect(height(12) == 3 * row + 2 * gap, "12 files take three rows, with no empty place")
        expect(height(13) == 3 * (row + gap) + picture / 2 && height(40) == height(13), "more scroll, with half a row showing")
        expect(StageTraySheet.showsSlot(count: 12, isDragOver: true) && !StageTraySheet.showsSlot(count: 12, isDragOver: false),
               "a full row gets an empty place only for a drag")
        expect(StageTraySheet.pictureSize(count: 1, isDragOver: false).width > StageTraySheet.pictureSize(count: 1, isDragOver: true).width,
               "one file is shown large, until more come")
    }

    static func checkRemoveButton(_ ids: [UUID]) {
        func shows(_ entry: UUID, _ hovered: UUID?, missing: Bool = false, away: Bool = false) -> Bool {
            StageTrayCell.showsRemove(on: entry, hovered: hovered, isMissing: missing, isAway: away)
        }
        expect(shows(ids[0], ids[0]) && !shows(ids[0], nil), "the × is on the file under the pointer")
        // Delete and ⌘Z put another file in the cell while the pointer rests there.
        expect(!shows(ids[1], ids[0]), "a cell that shows another file has no × left over")
        expect(shows(ids[0], nil, missing: true), "a missing file keeps its ×")
        expect(!shows(ids[0], ids[0], away: true), "a file being dragged out has none")
    }

    static func checkDragOffers(_ files: [URL]) {
        let photo = URL(fileURLWithPath: "/Users/someone/Pictures/Photos Library.photoslibrary/originals/1/a.jpeg")
        // As AppKit asks: once for each context as the drag starts, then at every move, narrowing the first answer.
        let sheet = StageTraySheetView()
        func ask(_ modifiers: NSEvent.ModifierFlags, _ context: NSDraggingContext = .outsideApplication) -> NSDragOperation {
            sheet.operations(modifiers: modifiers, in: context)
        }
        for _ in 1...2 {
            sheet.dragged = files
            expect(ask([], .withinApplication) == [.copy, .move] && ask([]) == [.copy, .move], "a drag out starts with both, or Command could only count at the press")
            expect(ask([]) == .copy, "it copies")
            expect(ask(.command) == .move, "with Command it moves")
            expect(ask([]) == .copy, "and copies again when Command is let go")
        }
        expect(!sheet.ignoresModifiers, "AppKit asks again as the keys change")
        sheet.dragged = files + [photo]
        expect(sheet.ignoresModifiers && ask(.command) == .copy && ask(.command) == .copy, "a Photos library's file is never moved")
    }
}

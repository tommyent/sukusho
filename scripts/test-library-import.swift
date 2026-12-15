// Compile against the Debug Dev module as in test-library-card-press.swift.
// Run with harness-guard.c loaded and both CFFIXED_USER_HOME and HARNESS_TEMP_DIR inside a disposable folder.
import AppKit
import ImageIO
import UniformTypeIdentifiers
@testable import Screendrop

@main
struct LibraryImportTest {
    @MainActor static func main() async throws {
        let home = URL(fileURLWithPath: ProcessInfo.processInfo.environment["CFFIXED_USER_HOME"]!).resolvingSymlinksInPath()
        let temp = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
        precondition(temp.path.hasPrefix(home.path + "/"))
        precondition(ScreendropStorage.applicationSupportDirectory.resolvingSymlinksInPath().path.hasPrefix(home.path + "/"))
        let domain = ProcessInfo.processInfo.processName
        UserDefaults.standard.removePersistentDomain(forName: domain)
        defer { UserDefaults.standard.removePersistentDomain(forName: domain) }
        let target = LibraryImportTarget(filter: .all)
        CaptureLibraryModel.shared.isDraggingCards = true
        precondition(target.acceptedTypes.isEmpty)
        CaptureLibraryModel.shared.isDraggingCards = false
        precondition(target.acceptedTypes.contains(.fileURL))
        let file = temp.appendingPathComponent("Retina screenshot.png")
        let output = temp.appendingPathComponent("Imported.png")
        let image = ImageTextWarmUp.sampleImage()!
        precondition(ScreenshotManager.writePNG(image, to: file, scale: 2) != nil)
        let original = try Data(contentsOf: file)
        let board = NSPasteboard(name: .init("LibraryImportTest-\(UUID())"))
        defer { board.releaseGlobally() }
        board.clearContents()
        board.setString(file.path, forType: .string)
        let inputs = LibraryMediaInput.pasted(from: board)
        precondition(inputs.count == 1 && inputs.first?.kind == .screenshots)
        let size = try inputs[0].writePicture(to: output)
        let source = CGImageSourceCreateWithURL(output as CFURL, nil)!
        precondition(size == CGSize(width: image.width, height: image.height))
        precondition(abs(AnnotationCanvasExpansion.pixelsPerPoint(of: source) - 2) < 0.01, "Lost Retina scale")
        let unchanged = try Data(contentsOf: file)
        precondition(original == unchanged)
        let tiff = NSMutableData()
        let destination = CGImageDestinationCreateWithData(tiff, "public.tiff" as CFString, 1, nil)!
        CGImageDestinationAddImage(destination, image, [kCGImagePropertyDPIWidth: 144, kCGImagePropertyDPIHeight: 144] as CFDictionary)
        precondition(CGImageDestinationFinalize(destination))
        board.clearContents()
        board.setData(tiff as Data, forType: .tiff)
        let pasted = temp.appendingPathComponent("Pasted.png")
        _ = try LibraryMediaInput.pasted(from: board)[0].writePicture(to: pasted)
        let pastedSource = CGImageSourceCreateWithURL(pasted as CFURL, nil)!
        precondition(abs(AnnotationCanvasExpansion.pixelsPerPoint(of: pastedSource) - 2) < 0.01, "Lost TIFF scale")
        let bad = temp.appendingPathComponent("Broken.png")
        do {
            _ = try LibraryMediaInput.picture(Data("invalid".utf8)).writePicture(to: bad)
            fatalError("Accepted corrupt image")
        } catch {
            precondition(!FileManager.default.fileExists(atPath: bad.path))
        }
        let clip = ClipboardEntry(id: UUID().uuidString, kind: .files, text: file.path, title: nil,
                                  imageURL: nil, libraryPath: nil, byteSize: 0, pixelWidth: 0, pixelHeight: 0,
                                  sourceBundleID: "com.apple.finder", isRemote: false, firstCopiedAt: .now,
                                  lastCopiedAt: .now, timesCopied: 1, pinnedAt: nil)
        var opened = [URL]()
        PreviewPanelPresenter.shared.onAnnotate = { opened.append($0) }
        let clipboard = ClipboardHistoryModel.shared
        clipboard.openInEditor(clip)
        clipboard.openInEditor(clip)
        precondition(opened.count == 2 && opened[0] == opened[1] && opened[0] != file)
        precondition(ScreenshotHistoryStore.shared.items.isEmpty)
        var missing = clip
        missing.text = bad.path
        clipboard.openInEditor(missing) { fatalError("Dismissed the popup on failure") }
        precondition(clipboard.feedback.isShowing && opened.count == 2)
        let history = ScreenshotHistoryStore.shared
        let render = temp.appendingPathComponent("render.png")
        let document = AnnotationDocument(shapes: [], background: AnnotationBackgroundSettings())
        let changed = image.cropping(to: CGRect(x: 0, y: 0, width: 12, height: 12))!
        precondition(ScreenshotManager.writePNG(changed, to: render, scale: 2) != nil)
        let saved = try history.commitAnnotations(displayURL: opened[0], baseURL: opened[0],
                                                  renderedURL: render, document: document)
        let savedData = try Data(contentsOf: saved)
        ClipboardHistoryModel.editorOpened(opened[0])
        ClipboardHistoryModel.clearEditCopies()
        var linked = clip
        linked.libraryPath = saved.path
        func reopen() async throws -> URL {
            let count = opened.count
            clipboard.openInEditor(linked)
            for _ in 0..<200 where opened.count == count { try await Task.sleep(for: .milliseconds(10)) }
            precondition(opened.count == count + 1)
            return opened[count]
        }
        let same = try await reopen()
        precondition(same == saved, "Editing an unchanged Finder file should reopen its annotations")
        try savedData.write(to: file, options: .atomic)
        let replacement = try await reopen()
        guard replacement != saved && replacement != file else {
            print("FAIL: Edit reopened the previous capture for a replaced Finder file")
            exit(2)
        }
        let copyData = try Data(contentsOf: replacement)
        precondition(copyData == savedData && history.items.count == 1)
        try original.write(to: render)
        let second = try history.commitAnnotations(displayURL: replacement, baseURL: replacement,
                                                   renderedURL: render, document: document)
        let preserved = try Data(contentsOf: saved)
        guard second != saved && history.items.count == 2 && preserved == savedData else {
            print("FAIL: Saving the second picture overwrote the first capture")
            exit(3)
        }
        print("PASS: Library drop policy, paste, Retina scale, Clipboard Edit, missing and replaced files")
    }
}

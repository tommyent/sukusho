import AppKit
import ImageIO
import SwiftUI
import UniformTypeIdentifiers

nonisolated enum LibraryMediaInput: Sendable {
    case file(URL)
    case picture(Data)

    var title: String? {
        guard case .file(let url) = self else { return nil }
        return url.deletingPathExtension().lastPathComponent
    }

    var kind: CaptureLibraryFilter? {
        guard case .file(let url) = self else { return .screenshots }
        guard url.isFileURL, let type = UTType(filenameExtension: url.pathExtension) else { return nil }
        if type.conforms(to: .image) { return .screenshots }
        if type.conforms(to: .movie) { return .recordings }
        return nil
    }

    @MainActor static func pasted(from board: NSPasteboard) -> [Self] {
        let files = ShakeShelfFiles.fileURLs(on: board)
        if !files.isEmpty { return files.map(Self.file) }
        // Keep the source resolution until writePicture has read it, including for TIFF.
        for type in ClipboardCapturePolicy.imageTypes {
            if let data = board.data(forType: .init(type)) { return [.picture(data)] }
        }
        if let data = AnnoImageAsset.pasteboardData(board) { return [.picture(data)] }
        guard let path = board.string(forType: .string), path.hasPrefix("/"),
              !path.contains(where: \.isNewline) else { return [] }
        return [.file(URL(fileURLWithPath: path, isDirectory: false))]
    }

    func writePicture(to url: URL) throws -> CGSize {
        let source: CGImageSource?
        switch self {
        case .file(let file):
            try Self.requireFile(file)
            source = CGImageSourceCreateWithURL(file as CFURL, nil)
        case .picture(let data):
            source = CGImageSourceCreateWithData(data as CFData, nil)
        }
        guard let source, let type = CGImageSourceGetType(source) as String?,
              UTType(type)?.conforms(to: .image) == true,
              let size = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = size[kCGImagePropertyPixelWidth] as? Int, width > 0,
              let height = size[kCGImagePropertyPixelHeight] as? Int, height > 0,
              width <= ClipboardCapturePolicy.maxImagePixels / height,
              let image = UprightImageDecoder.decode(source) else { throw CocoaError(.fileReadCorruptFile) }
        let staging = url.deletingLastPathComponent().appendingPathComponent(".\(UUID()).png")
        defer { try? FileManager.default.removeItem(at: staging) }
        let scale = AnnotationCanvasExpansion.pixelsPerPoint(of: source)
        guard ScreenshotManager.writePNG(image, to: staging, scale: scale) != nil else { throw CocoaError(.fileWriteUnknown) }
        try FileManager.default.moveItem(at: staging, to: url)
        return CGSize(width: image.width, height: image.height)
    }

    private static func requireFile(_ url: URL) throws {
        guard url.isFileURL, try url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else {
            throw CocoaError(.fileReadUnsupportedScheme)
        }
    }

    /// Publish the project only once its movie and manifest are complete, so recovery never sees a partial copy.
    @concurrent static func copyMovie(_ url: URL) async throws -> RecordingSession {
        try requireFile(url)
        let files = FileManager.default
        let root = RecordingSessionStore.recordingsDirectory
        try files.createDirectory(at: root, withIntermediateDirectories: true)
        let staging = RecordingSession(directoryURL: root.appendingPathComponent(".\(UUID())", isDirectory: true))
        try files.createDirectory(at: staging.directoryURL, withIntermediateDirectories: false)
        defer { try? files.removeItem(at: staging.directoryURL) }
        try files.copyItem(at: url, to: staging.screenURL)
        try requireFile(staging.screenURL)
        guard let info = await RecordingRecoveryCoordinator.playableMetadata(for: staging.screenURL),
              info.width > 0, info.height > 0 else { throw CocoaError(.fileReadCorruptFile) }
        try staging.writeCaptureManifest(CaptureManifest(duration: info.duration, pixelWidth: info.width, pixelHeight: info.height))
        try staging.updateProjectMetadata { $0.rename(to: url.deletingPathExtension().lastPathComponent) }
        let destination = root.appendingPathComponent(SukushoFileNames.recordingName())
            .appendingPathExtension(SukushoFileNames.recordingExtension)
        try files.moveItem(at: staging.directoryURL, to: destination)
        return RecordingSession(directoryURL: destination)
    }
}

extension CaptureLibraryModel {
    func importMedia(_ inputs: [LibraryMediaInput], into filter: CaptureLibraryFilter) {
        guard !isBusy else { actionFeedback.show("Wait for the current operation to finish."); return }
        let hint = switch filter {
        case .all: "Choose an image or movie."
        case .screenshots: "Choose an image for Screenshots."
        case .recordings: "Choose a movie for Recordings."
        }
        guard !inputs.isEmpty else { actionFeedback.show(hint); return }
        run("Importing…") {
            let history = ScreenshotHistoryStore.shared
            var failures: [String] = []
            var imported = 0
            for input in inputs {
                guard let kind = input.kind, filter == .all || filter == kind else {
                    failures.append(hint)
                    continue
                }
                do {
                    let editor: URL
                    if case .file(let file) = input, kind == .recordings {
                        let session = try await LibraryMediaInput.copyMovie(file)
                        await history.importRecordingSession(session)
                        editor = session.directoryURL
                    } else {
                        editor = try await history.importPicture(input)
                    }
                    imported += 1
                    if inputs.count == 1 {
                        QuickLookPreviewPresenter.dismiss()
                        let presenter = PreviewPanelPresenter.shared
                        if kind == .recordings { presenter.onEditVideo?(editor) }
                        else { presenter.onAnnotate?(editor) }
                    }
                } catch {
                    failures.append([input.title, error.localizedDescription].compactMap { $0 }.joined(separator: " — "))
                }
            }
            if imported > 0 {
                if inputs.contains(where: { $0.kind == .recordings }) { RecordingProjectStore.shared.reload() }
                CaptureLibrarySidebarSelection.show(.kind(filter))
                self.searchText = ""
                self.refresh()
                self.actionFeedback.show("Imported \(filter.countLabel(for: imported))")
            }
            if let reason = failures.first {
                self.errorMessage = failures.count == 1 ? reason : "Couldn’t import \(failures.count) items. \(reason)"
            }
        }
    }
}

struct LibraryImportTarget: ViewModifier {
    let filter: CaptureLibraryFilter
    @State private var targeted = false

    var acceptedTypes: [UTType] {
        CaptureLibraryModel.shared.isDraggingCards ? [] : [.fileURL, .image]
    }

    func body(content: Content) -> some View {
        content
            .overlay {
                if targeted {
                    RoundedRectangle(cornerRadius: DS.Radius.m)
                        .fill(Color.accentColor.opacity(0.12))
                        .strokeBorder(Color.accentColor, lineWidth: 2)
                        .allowsHitTesting(false)
                }
            }
            .onDrop(of: acceptedTypes, isTargeted: $targeted) { providers in
                let model = CaptureLibraryModel.shared
                guard !model.isBusy, !model.isDraggingCards else { return false }
                if providers.count == 1, let provider = providers.first,
                   !provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
                    guard filter != .recordings else { return false }
                    provider.loadDataRepresentation(forTypeIdentifier: UTType.image.identifier) { data, _ in
                        Task { @MainActor in model.importMedia(data.map { [.picture($0)] } ?? [], into: filter) }
                    }
                    return true
                }
                return StudioMediaDropLoader.loadFileURLs(from: providers) { urls in
                    model.importMedia(urls.map(LibraryMediaInput.file), into: filter)
                }
            }
    }
}

//
//  DropPipeline.swift
//  Screendrop
//
//  Saved multi-step pipelines for Sukusho's Drop Zone (menu bar icon drop,
//  shake grid, and Library › Drop Zone). Every step maps to an existing
//  Sukusho capability: resize (PixelBuffer.resized), optimize / WebP / JPEG
//  (ImageOptimizer), OCR (ImageTextRecognizer), and finish (ShelfFileSave,
//  VideoFileActions, CloudLibraryModel).
//

import Foundation
import Observation

/// Maximum long-edge pixel limit for the optional Resize step.
nonisolated enum DropResizeLimit: Int, Codable, CaseIterable, Identifiable, Sendable {
    case original = 0
    case px1920 = 1920
    case px1600 = 1600
    case px1200 = 1200

    var id: Int { rawValue }

    var title: String {
        switch self {
        case .original: "Original"
        case .px1920: "1920 px"
        case .px1600: "1600 px"
        case .px1200: "1200 px"
        }
    }

    var shortChip: String? {
        switch self {
        case .original: nil
        case .px1920: "≤1920 px"
        case .px1600: "≤1600 px"
        case .px1200: "≤1200 px"
        }
    }

    var maxPixelSize: CGFloat? {
        rawValue > 0 ? CGFloat(rawValue) : nil
    }
}

/// How a WebP step picks lossless vs smaller: inherit Settings › Optimize or override per chain.
nonisolated enum DropWebPMode: String, Codable, CaseIterable, Identifiable, Sendable {
    case useSettings
    case lossless
    case smaller

    var id: String { rawValue }

    var title: String {
        switch self {
        case .useSettings: "Settings"
        case .lossless: "Lossless"
        case .smaller: "Smaller"
        }
    }
}

/// Where a chain sends its finished files.
nonisolated enum DropPipelineFinish: Codable, Hashable, Sendable {
    case saveBeside
    /// `path == nil` writes to `ScreendropPreferences.exportDirectory`.
    case saveToFolder(path: String?)
    case replaceOriginals
    case copyFiles
    case uploadNow
    case shareOptions
    case gallery

    enum Kind: String, CaseIterable, Identifiable, Sendable {
        case saveBeside, saveToFolder, replaceOriginals, copyFiles, uploadNow, shareOptions, gallery
        var id: String { rawValue }
    }

    var kind: Kind {
        switch self {
        case .saveBeside: .saveBeside
        case .saveToFolder: .saveToFolder
        case .replaceOriginals: .replaceOriginals
        case .copyFiles: .copyFiles
        case .uploadNow: .uploadNow
        case .shareOptions: .shareOptions
        case .gallery: .gallery
        }
    }

    var title: String {
        switch self {
        case .saveBeside: "Save Beside"
        case .saveToFolder: "Save Folder"
        case .replaceOriginals: "Replace"
        case .copyFiles: "Copy Files"
        case .uploadNow: "Upload Now"
        case .shareOptions: "Share…"
        case .gallery: "Gallery…"
        }
    }

    var symbol: String {
        switch self {
        case .saveBeside: "square.and.arrow.down"
        case .saveToFolder: "folder"
        case .replaceOriginals: "arrow.left.arrow.right"
        case .copyFiles: "doc.on.doc"
        case .uploadNow: "icloud.and.arrow.up"
        case .shareOptions: "square.and.arrow.up"
        case .gallery: "square.grid.2x2"
        }
    }

    var requiresCloud: Bool {
        switch self {
        case .uploadNow, .shareOptions, .gallery: true
        case .saveBeside, .saveToFolder, .replaceOriginals, .copyFiles: false
        }
    }

    var destinationSummary: String {
        switch self {
        case .saveBeside: "Save beside originals"
        case .saveToFolder(let path):
            if let path, !path.isEmpty {
                "Save to \(URL(fileURLWithPath: path).lastPathComponent)"
            } else {
                "Save to save folder"
            }
        case .replaceOriginals: "Replace originals (Trash old)"
        case .copyFiles: "Copy files to clipboard"
        case .uploadNow: "Upload Now · Copy links"
        case .shareOptions: "Share with Share Options"
        case .gallery: "Share as one gallery"
        }
    }

    var shortSubtitle: String {
        switch self {
        case .saveBeside: "Save beside"
        case .saveToFolder: "Save folder"
        case .replaceOriginals: "Replace"
        case .copyFiles: "Copy files"
        case .uploadNow: "Copy links"
        case .shareOptions: "Share…"
        case .gallery: "Gallery…"
        }
    }

    /// Folder URL for `.saveToFolder`, resolving `nil` / empty to `defaultFolder`.
    func resolvedFolder(defaultFolder: URL) -> URL? {
        guard case .saveToFolder(let path) = self else { return nil }
        guard let path, !path.isEmpty else { return defaultFolder }
        return URL(fileURLWithPath: path, isDirectory: true)
    }
}

/// One saved chain of steps that runs in order on dropped files.
nonisolated struct DropPipeline: Identifiable, Codable, Equatable, Sendable {
    var id: UUID
    var name: String
    var symbol: String
    var resize: DropResizeLimit
    var format: ShelfOptimization.Format
    var webPMode: DropWebPMode
    /// When converting to WebP or JPEG (and not replacing originals), also run an Optimize pass
    /// in the source format so both the optimized original and the converted copy are produced.
    var keepOptimizedOriginal: Bool
    /// When converting to JPEG, leave images containing transparent pixels untouched instead of flattening them onto white.
    var skipTransparentImages: Bool
    /// Run Vision OCR on each readable image and copy the recognized text.
    var extractOCRText: Bool
    var finish: DropPipelineFinish
    var isBuiltIn: Bool

    init(
        id: UUID = UUID(),
        name: String,
        symbol: String = "sparkles",
        resize: DropResizeLimit = .original,
        format: ShelfOptimization.Format = .webP,
        webPMode: DropWebPMode = .useSettings,
        keepOptimizedOriginal: Bool = false,
        skipTransparentImages: Bool = false,
        extractOCRText: Bool = false,
        finish: DropPipelineFinish = .saveBeside,
        isBuiltIn: Bool = false
    ) {
        self.id = id
        self.name = name
        self.symbol = symbol
        self.resize = resize
        self.format = format
        self.webPMode = webPMode
        self.keepOptimizedOriginal = keepOptimizedOriginal
        self.skipTransparentImages = skipTransparentImages
        self.extractOCRText = extractOCRText
        self.finish = finish
        self.isBuiltIn = isBuiltIn
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let id = try container.decode(UUID.self, forKey: .id)
        let format = try container.decode(ShelfOptimization.Format.self, forKey: .format)
        let isBuiltIn = try container.decode(Bool.self, forKey: .isBuiltIn)
        self.id = id
        self.name = try container.decode(String.self, forKey: .name)
        self.symbol = try container.decode(String.self, forKey: .symbol)
        self.resize = try container.decode(DropResizeLimit.self, forKey: .resize)
        self.format = format
        self.webPMode = try container.decode(DropWebPMode.self, forKey: .webPMode)
        self.keepOptimizedOriginal = try container.decode(Bool.self, forKey: .keepOptimizedOriginal)
        // Older copies of the built-in JPEG preset omit this flag.
        self.skipTransparentImages = try container.decodeIfPresent(Bool.self, forKey: .skipTransparentImages)
            ?? (id == Self.convertJPEGID && isBuiltIn && format == .jpeg)
        self.extractOCRText = try container.decode(Bool.self, forKey: .extractOCRText)
        self.finish = try container.decode(DropPipelineFinish.self, forKey: .finish)
        self.isBuiltIn = isBuiltIn
    }

    var requiresCloud: Bool { finish.requiresCloud }

    /// Whether `keepOptimizedOriginal` makes sense for this pipeline's format and finish.
    var allowsDualOutput: Bool {
        format != .same && finish != .replaceOriginals
    }

    /// Cleans up contradictory combinations and empty names before saving or running.
    func normalized() -> DropPipeline {
        var copy = self
        if !copy.allowsDualOutput {
            copy.keepOptimizedOriginal = false
        }
        if copy.format != .webP {
            copy.webPMode = .useSettings
        }
        if copy.format != .jpeg {
            copy.skipTransparentImages = false
        }
        let trimmed = copy.name.trimmingCharacters(in: .whitespacesAndNewlines)
        copy.name = trimmed.isEmpty ? copy.derivedName : trimmed
        if copy.symbol.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            copy.symbol = copy.finish.symbol
        }
        return copy
    }

    var derivedName: String {
        var parts: [String] = []
        if let resizeChip = resize.shortChip { parts.append(resizeChip) }
        switch format {
        case .same: parts.append("Optimize")
        case .webP: parts.append(keepOptimizedOriginal ? "Optimize + WebP" : "WebP")
        case .jpeg: parts.append(keepOptimizedOriginal ? "Optimize + JPEG" : "JPEG")
        }
        if finish != .saveBeside {
            parts.append(finish.title)
        }
        return parts.joined(separator: " → ")
    }

    /// Resolves the primary encoder target from the pipeline's format + current Settings › Optimize values.
    func primaryTarget(defaultWebPLossless: Bool, webPQuality: Int, jpegQuality: Int) -> ImageOptimizationTarget {
        switch format {
        case .same:
            return .smaller(jpegQuality: jpegQuality)
        case .webP:
            let lossless: Bool = switch webPMode {
            case .useSettings: defaultWebPLossless
            case .lossless: true
            case .smaller: false
            }
            return .webP(quality: lossless ? nil : webPQuality, photoQuality: webPQuality)
        case .jpeg:
            return .jpeg(quality: jpegQuality)
        }
    }

    /// Secondary encoder target when `keepOptimizedOriginal` is active, else `nil`.
    func secondaryTarget(jpegQuality: Int) -> ImageOptimizationTarget? {
        guard allowsDualOutput && keepOptimizedOriginal else { return nil }
        return .smaller(jpegQuality: jpegQuality)
    }

    /// Short human-readable chips describing each step in execution order.
    func stepChips(defaultWebPLossless: Bool, webPQuality: Int, jpegQuality: Int) -> [String] {
        var chips: [String] = []
        if let resizeChip = resize.shortChip { chips.append(resizeChip) }
        switch format {
        case .same:
            chips.append("Optimize")
        case .webP:
            if allowsDualOutput && keepOptimizedOriginal { chips.append("Optimize") }
            let lossless: Bool = switch webPMode {
            case .useSettings: defaultWebPLossless
            case .lossless: true
            case .smaller: false
            }
            chips.append(lossless ? "WebP Lossless" : "WebP \(webPQuality)%")
        case .jpeg:
            if allowsDualOutput && keepOptimizedOriginal { chips.append("Optimize") }
            chips.append("JPEG \(jpegQuality)%")
        }
        if extractOCRText { chips.append("OCR") }
        chips.append(finish.title)
        return chips
    }

    /// Compact subtitle shown inside a 2nd-row tile of the shake / menu bar grid.
    var gridSubtitle: String {
        if let resizeChip = resize.shortChip {
            return "\(resizeChip) · \(finish.shortSubtitle)"
        }
        if allowsDualOutput && keepOptimizedOriginal {
            return "Both · \(finish.shortSubtitle)"
        }
        return finish.shortSubtitle
    }

    /// Stable built-in presets matching the owner-approved spec.
    static let optimizePlusWebPID = UUID(uuidString: "A1000001-0000-0000-0000-000000000001")!
    static let webPAndUploadID = UUID(uuidString: "A1000001-0000-0000-0000-000000000002")!
    static let webReadyID = UUID(uuidString: "A1000001-0000-0000-0000-000000000003")!
    static let convertJPEGID = UUID(uuidString: "A1000001-0000-0000-0000-000000000004")!
    static let convertJPEGName = "Convert to JPEG"

    static let builtInPresets: [DropPipeline] = [
        DropPipeline(
            id: optimizePlusWebPID,
            name: "Optimize + WebP",
            symbol: "arrow.down.right.and.arrow.up.left",
            resize: .original,
            format: .webP,
            webPMode: .useSettings,
            keepOptimizedOriginal: true,
            extractOCRText: false,
            finish: .saveBeside,
            isBuiltIn: true
        ),
        DropPipeline(
            id: webPAndUploadID,
            name: "WebP & Upload",
            symbol: "icloud.and.arrow.up",
            resize: .original,
            format: .webP,
            webPMode: .smaller,
            keepOptimizedOriginal: false,
            extractOCRText: false,
            finish: .uploadNow,
            isBuiltIn: true
        ),
        DropPipeline(
            id: webReadyID,
            name: "Web Ready",
            symbol: "arrow.down.forward.and.arrow.up.backward",
            resize: .px1920,
            format: .webP,
            webPMode: .smaller,
            keepOptimizedOriginal: false,
            extractOCRText: false,
            finish: .saveToFolder(path: nil),
            isBuiltIn: true
        ),
        DropPipeline(
            id: convertJPEGID,
            name: convertJPEGName,
            symbol: "photo",
            resize: .original,
            format: .jpeg,
            webPMode: .useSettings,
            keepOptimizedOriginal: false,
            skipTransparentImages: true,
            extractOCRText: false,
            finish: .replaceOriginals,
            isBuiltIn: true
        ),
    ]
}

/// Persisted collection of saved drop pipelines, shared by the Library Drop Zone page,
/// the menu bar drop bar, and the shake shelf grid.
@MainActor
@Observable
final class DropPipelineStore {
    static let shared = DropPipelineStore()
    nonisolated static let storageKey = "dropZone.pipelines.v1"

    private(set) var pipelines: [DropPipeline]
    var selectedID: UUID?

    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let storageKey: String

    init(defaults: UserDefaults = .standard, storageKey: String = DropPipelineStore.storageKey) {
        self.defaults = defaults
        self.storageKey = storageKey
        if let data = defaults.data(forKey: storageKey),
           let decoded = try? JSONDecoder().decode([DropPipeline].self, from: data),
           !decoded.isEmpty {
            pipelines = decoded.map { $0.normalized() }
        } else {
            pipelines = DropPipeline.builtInPresets
        }
        selectedID = pipelines.first?.id
        let renameKey = storageKey + ".renamedBuiltInJPEG"
        if !defaults.bool(forKey: renameKey) {
            if let index = pipelines.firstIndex(where: {
                $0.id == DropPipeline.convertJPEGID && $0.isBuiltIn && $0.name == "Clean JPEG"
            }) {
                pipelines[index].name = DropPipeline.convertJPEGName
                persist()
            }
            defaults.set(true, forKey: renameKey)
        }
    }

    var selectedPipeline: DropPipeline? {
        if let selectedID, let match = pipelines.first(where: { $0.id == selectedID }) {
            return match
        }
        return pipelines.first
    }

    func pipeline(id: UUID) -> DropPipeline? {
        pipelines.first { $0.id == id }
    }

    /// Chains shown in Row 2 of the floating drop grid (leaving one slot for Stage Tray).
    func shelfPipelines(offersCloud: Bool, limit: Int = 3) -> [DropPipeline] {
        let eligible = offersCloud ? pipelines : pipelines.filter { !$0.requiresCloud }
        return Array(eligible.prefix(max(0, limit)))
    }

    @discardableResult
    func add(_ pipeline: DropPipeline) -> DropPipeline {
        let clean = pipeline.normalized()
        pipelines.append(clean)
        selectedID = clean.id
        persist()
        return clean
    }

    @discardableResult
    func createNew() -> DropPipeline {
        let count = pipelines.count + 1
        let created = DropPipeline(
            name: "Custom Chain \(count)",
            symbol: "wand.and.stars",
            resize: .original,
            format: .webP,
            webPMode: .smaller,
            keepOptimizedOriginal: false,
            extractOCRText: false,
            finish: .saveBeside,
            isBuiltIn: false
        )
        return add(created)
    }

    func update(_ pipeline: DropPipeline) {
        let clean = pipeline.normalized()
        guard let index = pipelines.firstIndex(where: { $0.id == clean.id }) else { return }
        guard pipelines[index] != clean else { return }
        pipelines[index] = clean
        persist()
    }

    @discardableResult
    func duplicate(_ id: UUID) -> DropPipeline? {
        guard let source = pipeline(id: id) else { return nil }
        var copy = source
        copy.id = UUID()
        copy.name = "\(source.name) Copy"
        copy.isBuiltIn = false
        return add(copy)
    }

    /// Removes a pipeline, always keeping at least one preset so the drop zone never empties out.
    @discardableResult
    func delete(_ id: UUID) -> Bool {
        guard pipelines.count > 1, let index = pipelines.firstIndex(where: { $0.id == id }) else { return false }
        pipelines.remove(at: index)
        if selectedID == id {
            selectedID = pipelines[min(index, pipelines.count - 1)].id
        }
        persist()
        return true
    }

    func move(fromOffsets source: IndexSet, toOffset destination: Int) {
        let moving = source.sorted().map { pipelines[$0] }
        for index in source.sorted(by: >) {
            pipelines.remove(at: index)
        }
        let adjusted = destination - source.filter { $0 < destination }.count
        let clamped = min(max(0, adjusted), pipelines.count)
        pipelines.insert(contentsOf: moving, at: clamped)
        persist()
    }

    private func persist() {
        guard let data = try? JSONEncoder().encode(pipelines) else { return }
        defaults.set(data, forKey: storageKey)
    }
}

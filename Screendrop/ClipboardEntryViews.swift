import AppKit
import SwiftUI

extension ClipboardEntry {
    var filePaths: [String] { kind == .files ? (text ?? "").split(separator: "\n").map(String.init) : [] }
}

/// A referenced file can move or change. Leave its normal file or text tile in place if it can't be read.
struct ClipboardFilePreview<Fallback: View>: View {
    let entry: ClipboardEntry
    var size = 640
    var mode: ContentMode = .fit
    @ViewBuilder let fallback: () -> Fallback
    @State private var thumbnail: CGImage?

    var body: some View {
        Group {
            if let thumbnail {
                Image(decorative: thumbnail, scale: 2).resizable().aspectRatio(contentMode: mode)
            } else {
                fallback()
            }
        }
        .task(id: entry.lastCopiedAt) {
            thumbnail = nil
            guard let file = entry.referencedImage else { return }
            thumbnail = await CaptureLibraryThumbnails.shared.referencedImage(at: file, size: size)
        }
    }
}

extension Color {
    /// #RGB, #RRGGBB or #RRGGBBAA, as `ClipboardCapturePolicy.hexColor` gives them.
    init?(clipboardHex hex: String) {
        guard let parts = ClipboardCapturePolicy.components(ofHex: hex) else { return nil }
        self.init(.sRGB, red: parts.red, green: parts.green, blue: parts.blue, opacity: parts.alpha)
    }
}

/// A clipboard image, decoded at the size it's drawn through the Library's bounded thumbnail cache.
struct ClipboardThumbnail: View {
    let url: URL
    var maxPixelSize = 128
    var contentMode: ContentMode = .fill
    /// A ★ Saved recording's frame.
    var isVideo = false
    @State private var image: CGImage?

    var body: some View {
        Group {
            if let image {
                Image(decorative: image, scale: 2).resizable().aspectRatio(contentMode: contentMode)
            } else {
                Rectangle().fill(.quaternary)
            }
        }
        .task(id: url) { image = await CaptureLibraryThumbnails.shared.image(at: url, isVideo: isVideo, maxPixelSize: maxPixelSize) }
    }
}

/// The leading tile of a row: a thumbnail, a colour swatch, or the kind's symbol.
struct ClipboardRowTile: View {
    let entry: ClipboardEntry
    var size: CGFloat = 24
    var imageURL: URL?

    var body: some View {
        ClipboardFilePreview(entry: entry, size: Int(size * 2), mode: .fill) {
            let form = ClipboardList.textForm(of: entry)
            if entry.kind == .image, let url = imageURL ?? entry.imageURL {
                ClipboardThumbnail(url: url, maxPixelSize: Int(size * 2), isVideo: entry.capture?.isVideo == true)
            } else if case .color(let hex) = form, let color = Color(clipboardHex: hex) {
                color.overlay(RoundedRectangle(cornerRadius: DS.Radius.s).strokeBorder(.black.opacity(0.15), lineWidth: 0.5))
            } else if case .palette(let hexes) = form {
                PaletteStripes(hexes: hexes)
                    .overlay(RoundedRectangle(cornerRadius: DS.Radius.s).strokeBorder(.black.opacity(0.15), lineWidth: 0.5))
            } else if entry.kind == .files, let path = entry.filePaths.first {
                Image(nsImage: NSWorkspace.shared.icon(forFile: path)).resizable()
            } else {
                Image(systemName: symbol)
                    .font(.system(size: size * 0.5, weight: .medium))
                    .foregroundStyle(CardMark.kindSymbol)
            }
        }
        .frame(width: size, height: size)
        .clipShape(RoundedRectangle(cornerRadius: DS.Radius.s))
        .accessibilityHidden(true)
    }

    private var symbol: String {
        switch entry.kind {
        case .snippet: "text.badge.star"
        case .files: "doc"
        case .image: "photo"
        case .text: (ClipboardList.clipKind(of: entry) ?? .text).symbol
        }
    }
}

/// The big preview: the picture, a colour's swatch, a palette's stripes, the text, a link or the files.
struct ClipboardPreview: View {
    let entry: ClipboardEntry
    var imageURL: URL?
    /// Clicking a palette's stripe copies its hex (the Library's inspector); the popup pastes the whole palette instead.
    var allowsCopyStripe = false
    @State private var copiedIndex: Int?
    @State private var clearCopied: Task<Void, Never>?

    var body: some View {
        ClipboardFilePreview(entry: entry, size: 1080) { contents }
    }

    @ViewBuilder private var contents: some View {
        switch entry.kind {
        case .image:
            if let url = imageURL ?? entry.imageURL {
                ClipboardThumbnail(url: url, maxPixelSize: 1080, contentMode: .fit, isVideo: entry.capture?.isVideo == true)
                    .clipShape(RoundedRectangle(cornerRadius: DS.Radius.l))
                    .shadow(color: .black.opacity(0.18), radius: 9, y: 4)
                    .padding(DS.Space.xl)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .accessibilityLabel(ClipboardList.title(of: entry))
            }
        case .files:
            ScrollView {
                VStack(alignment: .leading, spacing: DS.Space.m) {
                    ForEach(entry.filePaths, id: \.self) { path in
                        HStack(spacing: DS.Space.m) {
                            Image(nsImage: NSWorkspace.shared.icon(forFile: path)).resizable().frame(width: 32, height: 32)
                            VStack(alignment: .leading, spacing: 1) {
                                Text((path as NSString).lastPathComponent).font(DS.TypeScale.body)
                                Text((path as NSString).deletingLastPathComponent).font(DS.TypeScale.label).foregroundStyle(.secondary)
                                    .lineLimit(1).truncationMode(.middle)
                            }
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(DS.Space.xl)
            }
        case .text, .snippet:
            let form = ClipboardList.textForm(of: entry)
            if case .color(let hex) = form, let color = Color(clipboardHex: hex) {
                VStack(spacing: DS.Space.l) {
                    RoundedRectangle(cornerRadius: 30).fill(color).frame(width: 132, height: 132)
                        .overlay(RoundedRectangle(cornerRadius: 30).strokeBorder(.black.opacity(0.15), lineWidth: 0.5))
                        .shadow(color: .black.opacity(0.18), radius: 10, y: 4)
                    Text(hex).font(.system(size: 19, weight: .semibold)).textSelection(.enabled)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if case .palette(let hexes) = form {
                PaletteStripes(hexes: hexes, showsLabels: true, copiedIndex: copiedIndex,
                               onCopy: allowsCopyStripe ? { index, hex in copy(hex, at: index) } : nil)
                    .clipShape(RoundedRectangle(cornerRadius: DS.Radius.l))
                    .overlay(RoundedRectangle(cornerRadius: DS.Radius.l).strokeBorder(.black.opacity(0.15), lineWidth: 0.5))
                    .shadow(color: .black.opacity(0.18), radius: 9, y: 4)
                    .padding(DS.Space.l)
                    .onChange(of: entry.id) { _, _ in copiedIndex = nil }
            } else {
                ScrollView {
                    Text(entry.text ?? "")
                        .font(ClipboardList.looksLikeCode(entry) ? .system(size: 12.5, design: .monospaced) : DS.TypeScale.body)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(DS.Space.l)
                }
                .background(.background.opacity(0.4), in: RoundedRectangle(cornerRadius: DS.Radius.l))
                .overlay(RoundedRectangle(cornerRadius: DS.Radius.l).strokeBorder(.separator, lineWidth: 0.5))
                .padding(DS.Space.l)
            }
        }
    }

    /// One stripe's hex alone, as a copy the user meant, so History keeps it as a colour.
    private func copy(_ hex: String, at index: Int) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(hex, forType: .string)
        copiedIndex = index
        AccessibilityNotification.Announcement("Copied \(hex)").post()
        clearCopied?.cancel()
        clearCopied = Task {
            try? await Task.sleep(for: .seconds(1.2))
            guard !Task.isCancelled else { return }
            copiedIndex = nil
        }
    }
}

/// The "Information" block under the preview.
struct ClipboardInfo: View {
    let entry: ClipboardEntry
    let model: ClipboardHistoryModel

    var body: some View {
        VStack(alignment: .leading, spacing: InspectorMetrics.rowSpacing) {
            Text("Information")
                .font(.inspectorSectionHeader)
                .foregroundStyle(Palette.label)
                .accessibilityAddTraits(.isHeader)
            if entry.kind == .snippet {
                row("Name") { Text(ClipboardList.title(of: entry)) }
                textRows
                row("Edited") { Text(Self.when(entry.lastCopiedAt)) }
            } else {
                if let source = model.appName(entry.sourceBundleID) {
                    row("Source") {
                        HStack(spacing: DS.Space.s) {
                            if let icon = model.appIcon(entry.sourceBundleID) {
                                Image(nsImage: icon).resizable().frame(width: 16, height: 16)
                            }
                            Text(source)
                            if entry.isRemote { badge("Another device", .gray) }
                        }
                    }
                }
                row("Content type") { Text(ClipboardList.typeName(of: entry)) }
                if let category = entry.category { row("Category") { Text(category) } }
                if !entry.keywords.isEmpty {
                    row("Keywords") { Text(entry.keywords.joined(separator: ", ")).help(entry.keywords.joined(separator: ", ")) }
                }
                fileRows
                if entry.kind == .image, entry.pixelWidth > 0 {
                    // Verbatim: a localized Text groups the digits ("1,920 × 1,080"), unlike the capture inspector (Fable 15).
                    row("Dimensions") { Text(verbatim: "\(entry.pixelWidth) × \(entry.pixelHeight)") }
                }
                switch ClipboardList.textForm(of: entry) {
                case .link: if let host = URL(string: entry.text ?? "")?.host() { row("Domain") { Text(host) } }
                case .color(let hex): colorRows(hex)
                case .palette(let hexes): row("Colors") { Text(hexes.count, format: .number) }
                case .plain: textRows
                case nil: EmptyView()
                }
                if entry.isCaptureRow {
                    // A ★ Saved capture: never copied as a clip, so when it was taken and saved.
                    row("Created") { Text(Self.when(entry.firstCopiedAt)) }
                    if let saved = entry.capture?.savedAt { row("Saved") { Text(Self.when(saved)) } }
                } else {
                    row("Size") { Text(ByteCountFormatter.string(fromByteCount: Int64(entry.byteSize), countStyle: .file)) }
                    row("Times copied") { Text(entry.timesCopied, format: .number) }
                    row("First copied") { Text(Self.when(entry.firstCopiedAt)) }
                    if entry.lastCopiedAt != entry.firstCopiedAt { row("Last copied") { Text(Self.when(entry.lastCopiedAt)) } }
                }
            }
        }
        .font(DS.TypeScale.secondary)
    }

    /// Where an image's capture or the copied files are: the file name, its folder and a way to Finder.
    @ViewBuilder private var fileRows: some View {
        let paths = entry.filePaths
        if let first = paths.first {
            row(paths.count == 1 ? "File" : "Files") {
                HStack(spacing: DS.Space.xs) {
                    Text(paths.count == 1 ? (first as NSString).lastPathComponent : "\(paths.count) files")
                        .truncationMode(.middle)
                        .help(paths.joined(separator: "\n"))
                    Button("Show in Finder", systemImage: "arrow.right.circle.fill") {
                        NSWorkspace.shared.activateFileViewerSelecting(paths.map { URL(fileURLWithPath: $0) })
                    }
                    .labelStyle(.iconOnly).buttonStyle(.borderless).foregroundStyle(.secondary)
                    .help("Show in Finder")
                }
            }
            row("Where") {
                Text(((first as NSString).deletingLastPathComponent as NSString).abbreviatingWithTildeInPath)
                    .truncationMode(.head)
                    .help((first as NSString).deletingLastPathComponent)
            }
        }
    }

    @ViewBuilder private var textRows: some View {
        let text = entry.text ?? ""
        row("Characters") { Text(text.count, format: .number) }
        row("Words") { Text(text.split(whereSeparator: { $0.isWhitespace }).count, format: .number) }
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false).count
        if lines > 1 { row("Lines") { Text(lines, format: .number) } }
    }

    @ViewBuilder private func colorRows(_ hex: String) -> some View {
        if let color = Color(clipboardHex: hex).map(NSColor.init)?.usingColorSpace(.sRGB) {
            let rgb = [color.redComponent, color.greenComponent, color.blueComponent].map { Int(($0 * 255).rounded()) }
            row("RGB") { Text(rgb.map(String.init).joined(separator: ", ")).monospacedDigit() }
            row("HSB") {
                Text("\(Int((color.hueComponent * 360).rounded()))°, \(Int((color.saturationComponent * 100).rounded()))%, \(Int((color.brightnessComponent * 100).rounded()))%")
                    .monospacedDigit()
            }
        }
    }

    private func row(_ label: String, @ViewBuilder value: () -> some View) -> some View {
        HStack(alignment: .firstTextBaseline) {
            Text(label).foregroundStyle(InspectorControlPalette.label)
            Spacer(minLength: DS.Space.l)
            value().foregroundStyle(Palette.label).lineLimit(1)
        }
        .accessibilityElement(children: .combine)
    }

    private func badge(_ text: String, _ color: Color) -> some View {
        Text(text).font(DS.TypeScale.badge).foregroundStyle(color)
            .padding(.horizontal, 6).padding(.vertical, 1)
            .background(color.opacity(0.15), in: Capsule())
    }

    /// A card's time: "14:38" today, "Yesterday", else the date. The page's Today, Yesterday and Earlier headings
    /// carry the rest, and the card's line has room for the app after it (Fable #3).
    static func shortWhen(_ date: Date) -> String {
        let calendar = Calendar.current
        if calendar.isDateInToday(date) { return date.formatted(date: .omitted, time: .shortened) }
        if calendar.isDateInYesterday(date) { return "Yesterday" }
        return date.formatted(.dateTime.month(.abbreviated).day())
    }

    /// "Today at 14:38", else the date and time.
    static func when(_ date: Date) -> String {
        Calendar.current.isDateInToday(date)
            ? "Today at " + date.formatted(date: .omitted, time: .shortened)
            : date.formatted(date: .abbreviated, time: .shortened)
    }
}

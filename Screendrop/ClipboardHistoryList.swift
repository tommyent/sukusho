import Foundation
import UniformTypeIdentifiers

extension ClipboardEntry {
    /// Finder can copy the file or just its pathname. Keep the original paste format in both cases.
    nonisolated var referencedImage: URL? {
        guard kind == .files || (kind == .text && sourceBundleID == "com.apple.finder"),
              !isRemote, let text, text.hasPrefix("/"), !text.contains(where: \.isNewline) else { return nil }
        let url = URL(fileURLWithPath: text, isDirectory: false)
        return UTType(filenameExtension: url.pathExtension)?.conforms(to: .image) == true ? url : nil
    }

    nonisolated var canEditImage: Bool {
        (kind == .image && capture?.isVideo != true) || referencedImage != nil
    }
}

/// What the popup's and the Library page's type menu shows.
nonisolated enum ClipboardFilter: String, CaseIterable, Identifiable, Sendable {
    case all, images, text, links, colors, files, snippets, saved

    static let types = allCases.filter { $0 != .saved }
    var typeMenuTitle: String { self == .saved ? Self.all.title : title }

    var id: Self { self }

    var title: String {
        switch self {
        case .all: "All Types"
        case .images: "Images"
        case .text: "Text"
        case .links: "Links"
        case .colors: "Colors"
        case .files: "Files"
        case .saved: "Saved"
        case .snippets: "Snippets"
        }
    }

    var symbol: String {
        switch self {
        case .all: "square.stack"
        case .images: "photo"
        case .text: "text.alignleft"
        case .links: "link"
        case .colors: "paintpalette"
        case .files: "doc"
        case .saved: "star"
        case .snippets: "text.badge.star"
        }
    }
}

/// Sorting, grouping, naming and searching entries, kept apart from AppKit
/// so tests can check them.
nonisolated enum ClipboardList {
    static func emptyResultsTitle(filter: String?, query: String) -> String? {
        if !query.isEmpty { return "No matches for “\(query)”" }
        return filter.map { "No \($0.lowercased())" }
    }

    struct Section: Identifiable, Equatable, Sendable {
        let title: String
        let entries: [ClipboardEntry]
        var id: String { title }
    }

    static func textForm(of entry: ClipboardEntry) -> ClipboardTextForm? {
        entry.kind == .text ? ClipboardCapturePolicy.textForm(entry.text ?? "") : nil
    }

    static func matches(_ entry: ClipboardEntry, filter: ClipboardFilter) -> Bool {
        switch filter {
        case .all: entry.kind != .snippet
        case .images: entry.kind == .image || entry.referencedImage != nil
        case .text: textForm(of: entry) == .plain
        case .links: textForm(of: entry) == .link
        case .colors: switch textForm(of: entry) {
            case .color, .palette: true
            case .plain, .link, nil: false
            }
        case .files: entry.kind == .files
        case .saved: entry.isArchived
        case .snippets: entry.kind == .snippet
        }
    }

    /// The entry `step` places from `selection` in `ids`, kept inside the list; the first one when nothing is
    /// selected. Nil when there's nowhere to go, so the key goes on to whatever else wants it.
    static func move(from selection: String?, by step: Int, in ids: [String]) -> String? {
        guard !ids.isEmpty else { return nil }
        guard let selection, let index = ids.firstIndex(of: selection) else { return ids[0] }
        let target = min(max(index + step, 0), ids.count - 1)
        return target == index ? nil : ids[target]
    }

    /// The Library's own search rules, `app:` included.
    static func matches(_ entry: ClipboardEntry, query: CaptureLibraryQuery, appName: String?, readsText: Bool = true) -> Bool {
        guard !query.isEmpty else { return true }
        let source = entry.sourceBundleID.map { CaptureSource(bundleIdentifier: $0, appName: appName ?? $0) }
        return query.matches(fields: [title(of: entry, usesModelTitle: readsText), entry.text ?? "", appName ?? "", readsText ? entry.readText ?? "" : "",
                                      readsText ? entry.keywords.joined(separator: " ") : "", readsText ? entry.category ?? "" : ""],
                             source: source, createdAt: entry.lastCopiedAt)
    }

    static func sections(
        _ entries: [ClipboardEntry],
        filter: ClipboardFilter,
        query: CaptureLibraryQuery,
        includesSnippets: Bool = false,
        includesSaved: Bool = false,
        readsText: Bool = true,
        appName: (String?) -> String? = { _ in nil },
        now: Date = .now,
        calendar: Calendar = .current
    ) -> [Section] {
        let shown = entries.filter { matches($0, filter: filter) && matches($0, query: query, appName: appName($0.sourceBundleID), readsText: readsText) }
        let pinned = shown.filter { $0.isArchived }.sorted { $0.pinnedAt! > $1.pinnedAt! }
        let rest = (includesSaved ? onClipboardPage(shown) : shown.filter { !$0.isArchived })
            .sorted { $0.lastCopiedAt > $1.lastCopiedAt }
        var sections = pinned.isEmpty ? [] : [Section(title: "Saved", entries: pinned)]
        if filter == .saved { return sections }
        if !includesSnippets { sections = [] }
        if filter == .snippets {
            if !rest.isEmpty { sections.append(Section(title: "Snippets", entries: rest.sorted { title(of: $0) < title(of: $1) })) }
            return sections
        }
        let today = calendar.startOfDay(for: now)
        let yesterday = calendar.date(byAdding: .day, value: -1, to: today) ?? today
        let groups: [(String, (Date) -> Bool)] = [
            ("Today", { $0 >= today }),
            ("Yesterday", { $0 >= yesterday && $0 < today }),
            ("Earlier", { $0 < yesterday }),
        ]
        for (name, contains) in groups {
            let group = rest.filter { contains($0.lastCopiedAt) }
            if !group.isEmpty { sections.append(Section(title: name, entries: group)) }
        }
        if includesSnippets, filter == .all {
            let snippets = entries.filter { $0.kind == .snippet && matches($0, query: query, appName: appName($0.sourceBundleID), readsText: readsText) }
            if !snippets.isEmpty { sections.append(Section(title: "Snippets", entries: snippets.sorted { title(of: $0) < title(of: $1) })) }
        }
        return sections
    }

    /// The ⌃⌘V popup's list, and the command palette's clips. A search finds snippets too (Astra, 2026-11-16), saved
    /// clips in a section of their own first; without one it's history, saved clips among the copies in copy order, so
    /// one copied again is ⌘1 (the lead, 2026-12-09). ★ Saved lists what Library › Saved lists (`savedSections`).
    static func popupSections(_ entries: [ClipboardEntry], filter: ClipboardFilter, query: CaptureLibraryQuery,
                              savedCaptures: [ClipboardEntry] = [], readsText: Bool = true,
                              appName: (String?) -> String? = { _ in nil }) -> [Section] {
        if filter == .saved {
            return savedSections(entries, captures: savedCaptures, query: query, readsText: readsText, appName: appName)
        }
        return sections(entries, filter: filter, query: query, includesSnippets: !query.isEmpty, includesSaved: query.isEmpty,
                        readsText: readsText, appName: appName)
    }

    /// The Library's Clipboard page: saved clips stay among the copies (the owner, 2026-12-09), each once. An unsaved
    /// copy of a saved clip's content, kept from before a copy found saved clips, is left out, and the saved clip shows
    /// the later of their copy times. The data stays as it is.
    static func onClipboardPage(_ entries: [ClipboardEntry]) -> [ClipboardEntry] {
        struct Content: Hashable { let kind: ClipboardEntryKind, hash: String }
        let saved = Set(entries.filter(\.isArchived).map { Content(kind: $0.kind, hash: $0.hash) })
        var twins: [Content: Date] = [:]
        let copies = entries.filter { entry in
            let content = Content(kind: entry.kind, hash: entry.hash)
            guard !entry.isArchived, entry.kind != .snippet, saved.contains(content) else { return true }
            twins[content] = max(twins[content] ?? .distantPast, entry.lastCopiedAt)
            return false
        }
        return copies.map { entry in
            guard entry.isArchived, let twin = twins[Content(kind: entry.kind, hash: entry.hash)] else { return entry }
            var entry = entry
            entry.lastCopiedAt = max(entry.lastCopiedAt, twin)
            return entry
        }
    }

    /// Each clip that is a copy of one of `captures`, by its `libraryPath`, with that capture on it.
    static func linked(_ entries: [ClipboardEntry], to captures: [LinkedCapture]) -> [ClipboardEntry] {
        let byPath = Dictionary(captures.map { ($0.path, $0) }, uniquingKeysWith: { first, _ in first })
        return entries.map { entry in
            var entry = entry
            entry.capture = entry.libraryPath.flatMap { byPath[$0] }
            return entry
        }
    }

    /// Copy Screenshot’s Link: the links of the shared screenshots these clips are copies of, each once, as the
    /// screenshots have them now, less those the menu's own Copy Link already offers. The screenshot may be newer than
    /// a clip's picture, so the link is offered as the screenshot's, and nothing is copied into the clip.
    static func screenshotLinks(_ clips: [ClipboardEntry], offered: [String] = []) -> [String] {
        var seen = Set(offered)
        return clips.compactMap(\.capture?.cloudURL).filter { seen.insert($0).inserted }
    }

    /// The popup's ★ Saved: what Library › Saved lists (`LibrarySavedCard.cards`), starred screenshots and recordings and
    /// saved clips, each once, newest saved first, then as its cards sort. A starred capture is its own row, with or
    /// without a clip (`captures`, `ClipboardEntry.captureRow`); a clip that's only a copy of it isn't listed.
    static func savedSections(_ entries: [ClipboardEntry], captures: [ClipboardEntry], query: CaptureLibraryQuery,
                              readsText: Bool = true, appName: (String?) -> String? = { _ in nil }) -> [Section] {
        func savedAt(_ entry: ClipboardEntry) -> Date { (entry.isCaptureRow ? entry.capture?.savedAt : entry.pinnedAt) ?? .distantPast }
        func cardID(_ entry: ClipboardEntry) -> String { entry.isCaptureRow ? entry.id : "clip:" + entry.id }
        let rows = (captures.filter { $0.isCaptureRow && $0.isSaved } + entries.filter(\.isArchived))
            .filter { matches($0, query: query, appName: appName($0.sourceBundleID), readsText: readsText) }
            .sorted { savedAt($0) != savedAt($1) ? savedAt($0) > savedAt($1) : cardID($0) < cardID($1) }
        return rows.isEmpty ? [] : [Section(title: "Saved", entries: rows)]
    }

    /// The capture a ★ Saved row puts on the clipboard, as the Library's Copy does, when the row is a capture; nil for a
    /// clip, which pastes its own copy (a clip of a capture included: what was copied, not the capture as it is now).
    static func captureToCopy(_ entry: ClipboardEntry) -> LinkedCapture? {
        entry.isCaptureRow ? entry.capture : nil
    }

    /// The image the describer reads or asks the model about next. A copy of a Library capture has its text read, so
    /// search finds words in it, but keeps the capture's name: the model isn't asked (`ClipboardDescriber`).
    static func nextToDescribe(_ entries: [ClipboardEntry], reads: Bool, describes: Bool,
                               skipping skipped: Set<String> = []) -> ClipboardEntry? {
        entries.first { entry in
            entry.kind == .image && entry.imageURL != nil && !skipped.contains(entry.hash)
                && ((reads && entry.readText == nil) || (describes && entry.capture == nil && !entry.isDescribed))
        }
    }

    /// What ⌘., the ⌘K menu's star item and a clip's star do to the star it shows: add it (true) or take it off
    /// (false); nil for a snippet, which has none.
    static func starToggle(of entry: ClipboardEntry) -> Bool? {
        entry.kind == .snippet ? nil : !entry.isSaved
    }

    /// What the popup's list says when it has no rows.
    static func emptyMessage(filter: ClipboardFilter, query: String, hasLoaded: Bool, historyOn: Bool) -> String {
        if !hasLoaded { return "Loading…" }
        if !historyOn { return "Clipboard history is off. Turn it on in Settings › Clipboard." }
        if !query.isEmpty { return "No matches." }
        return filter == .saved ? "Nothing saved yet. Press ⌘. on an entry, or star a capture in the Library, to keep it here."
            : "Nothing here yet. Copy something."
    }

    /// What Add to Saved (`saving`) or Remove from Saved changes for these clips. A copy of a Library capture stars the
    /// capture and never itself: one star, kept by the capture (the owner, 2026-12-09). Any other clip keeps its own.
    /// Taking the star off a linked clip saved before then clears both.
    struct StarChange: Equatable {
        var captures: [LinkedCapture] = []
        var clips: [ClipboardEntry] = []
        var isEmpty: Bool { captures.isEmpty && clips.isEmpty }
    }

    /// `captures` are a selection's own captures (Library › Saved, a mixed selection): their stars change with the
    /// clips', in one Undo step.
    static func starChange(_ entries: [ClipboardEntry], captures: [LinkedCapture] = [], saving: Bool) -> StarChange {
        var change = StarChange()
        for capture in captures where (capture.savedAt == nil) == saving && !change.captures.contains(where: { $0.id == capture.id }) {
            change.captures.append(capture)
        }
        for entry in entries where entry.kind != .snippet {
            if let capture = entry.capture, (capture.savedAt == nil) == saving,
               !change.captures.contains(where: { $0.id == capture.id }) {
                change.captures.append(capture)
            }
            if saving ? entry.capture == nil && entry.canMoveToSaved : entry.isArchived { change.clips.append(entry) }
        }
        return change
    }

    static func numberedEntries(_ sections: [Section]) -> [ClipboardEntry] {
        Array(sections.lazy.flatMap(\.entries).prefix(10))
    }

    /// One line for the list: "Image (2880×1800)", a colour's hex, a text's
    /// first line, file names, or a snippet's name.
    static func title(of entry: ClipboardEntry, usesModelTitle: Bool = true) -> String {
        switch entry.kind {
        case .image:
            // A copy of a capture the user named, or a ★ Saved capture, is called as the Library calls it (bug 13).
            if let name = entry.capture?.name, !name.isEmpty { return name }
            // The model's title; plain without one.
            if usesModelTitle, let title = entry.modelTitle, !title.isEmpty { return title }
            return entry.pixelWidth > 0 ? "Image (\(entry.pixelWidth) × \(entry.pixelHeight))" : "Image"
        case .files:
            let names = (entry.text ?? "").split(separator: "\n").map { ($0 as NSString).lastPathComponent }
            return names.count > 3 ? "\(names.count) files" : names.joined(separator: ", ")
        case .snippet:
            // Unnamed, it's called by its first line, as a note is (Fable #10: a fresh one was literally "New Snippet").
            if let name = entry.title?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty { return name }
            let line = (entry.text ?? "").split(whereSeparator: \.isNewline)
                .first { !$0.allSatisfy(\.isWhitespace) }.map { $0.trimmingCharacters(in: .whitespaces) }
            return line.map { String($0.prefix(300)) } ?? "Untitled Snippet"
        case .text:
            switch textForm(of: entry) {
            case .color(let hex): return hex
            case .palette(let hexes): return hexes.joined(separator: ", ")
            case .plain, .link, nil: break
            }
            let line = (entry.text ?? "").split(whereSeparator: \.isNewline)
                .first { !$0.allSatisfy(\.isWhitespace) }.map { $0.trimmingCharacters(in: .whitespaces) } ?? ""
            return String(line.prefix(300))
        }
    }

    static func fileTitle(of entry: ClipboardEntry) -> String {
        String(title(of: entry).prefix(60)).replacingOccurrences(of: "/", with: "-").replacingOccurrences(of: ":", with: "-")
    }

    /// Terminals and code editors: shell commands and code copied from them show in a monospaced face.
    static let codeApps: Set<String> = [
        "com.superlogical.rex", "com.mitchellh.ghostty", "com.apple.Terminal", "com.googlecode.iterm2",
        "com.apple.dt.Xcode", "com.microsoft.VSCode", "com.sublimetext.4", "dev.zed.Zed",
    ]

    /// Text that reads as code, or a shell command copied from a terminal or code editor.
    /// Prose copied from an agent's pane stays plain text.
    static func looksLikeCode(_ entry: ClipboardEntry) -> Bool {
        guard textForm(of: entry) == .plain else { return false }
        let text = entry.text ?? ""
        if isCodeLike(text) { return true }
        return entry.sourceBundleID.map(codeApps.contains) == true && isCommandLike(text)
    }

    private static let lineCheckLimit = 50

    private static let proseWords: Set<String> = [
        "the", "a", "an", "to", "of", "with", "is", "are", "was", "were", "be", "been", "that", "this", "it",
        "and", "or", "but", "you", "we", "they", "my", "your", "our", "can", "could", "would", "should", "will",
        "have", "has", "had", "not", "just", "from", "into", "about", "sure", "please",
    ]

    /// Up to `lineCheckLimit` trimmed non-empty lines from the start of `text`, without scanning the rest.
    private static func sampleLines(_ text: String) -> [String] {
        var lines: [String] = []
        lines.reserveCapacity(lineCheckLimit)
        var start = text.startIndex
        while start < text.endIndex, lines.count < lineCheckLimit {
            let end = text[start...].firstIndex(where: \.isNewline) ?? text.endIndex
            let line = text[start..<end].trimmingCharacters(in: .whitespaces)
            if !line.isEmpty { lines.append(line) }
            start = end < text.endIndex ? text.index(after: end) : text.endIndex
        }
        return lines
    }

    /// A sentence: it starts with a capitalized word, has an apostrophe inside a word, ends a word with
    /// . ? ! , :, or uses English's small words outside quotes. Commands and their quoted messages don't.
    static func readsAsProse(_ line: String) -> Bool {
        let bare = line.replacingOccurrences(of: #"(^|[\s=])("[^"]*"|'[^']*')"#, with: "$1", options: .regularExpression)
        let words = bare.split(whereSeparator: \.isWhitespace).map(String.init)
        guard let first = words.first else { return false }
        if first.range(of: #"^[A-Z][a-z]"#, options: .regularExpression) != nil { return true }
        // An apostrophe inside a word would open a quote in a shell: "don't", "it's".
        if bare.range(of: #"[A-Za-z]'[A-Za-z]"#, options: .regularExpression) != nil { return true }
        if words.contains(where: { $0.range(of: #"^[A-Za-z]{2,}[.?!,:]$"#, options: .regularExpression) != nil }) { return true }
        return words.contains { proseWords.contains($0.lowercased()) }
    }

    /// From a terminal or code editor, text is code unless one of its first lines reads as a sentence.
    static func isCommandLike(_ text: String) -> Bool {
        let lines = sampleLines(text).filter { !$0.hasPrefix("#") && !$0.hasPrefix("//") }
        return !lines.isEmpty && !lines.contains(where: readsAsProse)
    }

    /// At least half the lines carry code's own syntax. A keyword or a closing semicolon alone isn't enough: "let me know
    /// tomorrow", "return home before dinner" and "Please send the revised draft;" are prose (Astra R2).
    static func isCodeLike(_ text: String) -> Bool {
        let lines = sampleLines(text)
        guard let first = lines.first else { return false }
        if first.hasPrefix("#!/") || first.hasPrefix("#! /") { return true }
        if first.hasPrefix("{") || first.hasPrefix("["),
           (try? JSONSerialization.jsonObject(with: Data(text.utf8))) != nil { return true }
        return lines.filter(isCodeLine).count * 2 >= lines.count
    }

    private static let codeKeywords = ["func ", "def ", "class ", "struct ", "enum ", "import ", "return ", "const ", "let ",
                                       "var ", "fn ", "#include", "public ", "private ", "if ", "for ", "while ", "function "]

    /// One line of code: a lone brace; an arrow, a comparison or another operator prose doesn't use; a keyword or a line
    /// end with brackets, an assignment or a brace near it; an assignment to a name; or a call. A line that starts like a
    /// sentence (a capital, then lowercase) needs one of the operators.
    static func isCodeLine(_ line: String) -> Bool {
        if ["{", "}", "};", "})", "]"].contains(line) { return true }
        let operators = ["->", "=>", "==", "!=", "&&", "||", "::", "+=", "-="]
        if operators.contains(where: line.contains) { return true }
        let first = line.prefix(2)
        if first.first?.isUppercase == true, first.last?.isLowercase == true { return false }
        let syntax = line.contains { "(){}[]=".contains($0) }
        if codeKeywords.contains(where: line.hasPrefix) { return syntax }
        if line.hasSuffix("{") || line.hasSuffix(";") || line.hasSuffix(")") { return syntax }
        return line.range(of: #"^[A-Za-z_$][\w.$]*(\[[^\]]*\])?\s*=\s*\S"#, options: .regularExpression) != nil
            || line.range(of: #"^[A-Za-z_$][\w.$]*\([^)]*\);?$"#, options: .regularExpression) != nil
    }

    /// A card's title line, or nil where the card's face already shows the text, so it isn't said twice (Fable #3).
    static func cardTitle(of entry: ClipboardEntry) -> String? {
        switch entry.kind {
        case .text:
            switch textForm(of: entry) {
            case .color: return (entry.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            case .palette(let hexes): return "\(hexes.count) colors"
            case .plain, .link, nil: return nil
            }
        case .image:
            if let name = entry.capture?.name, !name.isEmpty { return name }
            if let title = entry.modelTitle, !title.isEmpty { return title }
            return imageSizeTitle(of: entry)
        case .files, .snippet:
            return title(of: entry)
        }
    }

    private static func imageSizeTitle(of entry: ClipboardEntry) -> String {
        entry.pixelWidth > 0 ? "\(entry.pixelWidth) × \(entry.pixelHeight)" : "Image"
    }

    static func gridTitle(of entry: ClipboardEntry) -> String {
        for candidate in [entry.capture?.name, entry.title, entry.modelTitle] {
            if let name = candidate?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty { return name }
        }
        let body = (entry.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        switch entry.kind {
        case .image: return imageSizeTitle(of: entry)
        case .snippet: return title(of: entry)
        case .files:
            return body.split(whereSeparator: \.isNewline).first.map { (String($0) as NSString).lastPathComponent } ?? "File"
        case .text:
            switch textForm(of: entry) {
            case .color: return body
            case .palette(let hexes): return "\(hexes.count) colors"
            case .link:
                if let url = URL(string: body), let host = url.host {
                    let tail = url.lastPathComponent
                    return tail.isEmpty || tail == "/" ? host : host + "/" + tail
                }
            case .plain, nil: break
            }
            let lines = body.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
            if looksLikeCode(entry) {
                let declaration = #"^(?:(?:public|private|open|final|static|async|export|internal)\s+)*(?:func|def|class|struct|enum|interface|protocol|function|fn|let|var|const|type|actor)\s+\S"#
                if let line = lines.first(where: { $0.range(of: declaration, options: .regularExpression) != nil }) {
                    return String(line.prefix(300))
                }
            }
            let first = lines.first ?? "Text"
            let heading = first.replacingOccurrences(of: #"^#{1,6}\s+"#, with: "", options: .regularExpression)
            return String(heading.prefix(300))
        }
    }

    static func clipKind(of entry: ClipboardEntry) -> LibraryClipKind? {
        switch textForm(of: entry) {
        case .plain: looksLikeCode(entry) ? .code : .text
        case .link: .link
        case .color, .palette, nil: nil
        }
    }

    /// The Information block's "Content type".
    static func typeName(of entry: ClipboardEntry) -> String {
        if entry.isCaptureRow { return entry.capture?.isVideo == true ? "Recording" : "Screenshot" }
        switch entry.kind {
        case .image:
            let ext = (entry.imageURL?.pathExtension ?? "").uppercased()
            return ext.isEmpty ? "Image" : "\(ext == "JPG" ? "JPEG" : ext) image"
        case .files:
            let count = (entry.text ?? "").split(separator: "\n").count
            return count == 1 ? "File" : "\(count) files"
        case .snippet:
            return "Snippet"
        case .text:
            switch textForm(of: entry) {
            case .link: return "Link"
            case .color: return "Color"
            case .palette: return "Palette"
            case .plain, nil: return "Text"
            }
        }
    }
}

nonisolated struct LibraryDeletionPrompt {
    let captures: Int
    let entries: [ClipboardEntry]

    private var snippets: Int { entries.count { $0.kind == .snippet } }
    private var archived: Int { entries.count(where: \.isArchived) }
    private var history: Int { entries.count - snippets - archived }

    var action: String { entries.isEmpty ? "Move to Trash" : "Delete" }

    var title: String {
        if entries.isEmpty { return captures == 1 ? "Move capture to Trash?" : "Move \(captures) captures to Trash?" }
        if captures == 0 {
            if snippets == entries.count { return snippets == 1 ? "Delete this snippet?" : "Delete \(snippets) snippets?" }
            if archived == entries.count { return archived == 1 ? "Delete this clip from Saved?" : "Delete \(archived) clips from Saved?" }
            if history == entries.count { return history == 1 ? "Delete this clipboard entry?" : "Delete \(history) clipboard entries?" }
        }
        return "Delete \(captures + entries.count) selected items?"
    }

    var message: String {
        var parts: [String] = []
        if snippets > 0 { parts.append(snippets == 1 ? "The snippet will be permanently deleted from Snippets." : "The snippets will be permanently deleted from Snippets.") }
        if archived > 0 { parts.append(archived == 1 ? "The clip will be permanently deleted from Saved." : "The clips will be permanently deleted from Saved.") }
        if history > 0 { parts.append("Selected entries will be deleted from clipboard history.") }
        if captures > 0 { parts.append("Selected captures and their edits will move to Trash. Exported copies and cloud links will remain available.") }
        return parts.joined(separator: " ")
    }
}

/// What Send to Rex… sends for the chosen clips (sd-h6o3): image clips as pictures, in their order, and one plain-text
/// clip or snippet as the message. Nil where it isn't offered: files, links, colours, several texts or a mix.
nonisolated enum ClipboardRexSend: Equatable, Sendable {
    case pictures([ClipboardEntry])
    case text(String)

    init?(_ entries: [ClipboardEntry]) {
        if !entries.isEmpty, entries.allSatisfy({ $0.kind == .image && $0.imageURL != nil }) {
            self = .pictures(entries)
        } else if entries.count == 1, let entry = entries.first,
                  entry.kind == .snippet || ClipboardList.textForm(of: entry) == .plain,
                  // The text goes as it was copied: a code block's first indent counts (Sol's review).
                  let text = entry.text, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            self = .text(text)
        } else {
            return nil
        }
    }

    /// The most text Send to Rex takes from a clip, in UTF-8 bytes. Rex gets a paste as one argument of the `rex`
    /// command, which macOS caps near 1 MiB with the environment; JSON can double the text, as each line break does.
    static let textLimit = 256 * 1024

    /// A text clip longer than `textLimit`: offered, off, with the reason (Sol's review: a 2 MiB clip failed as
    /// "Rex couldn't be started").
    var isTooLong: Bool {
        guard case .text(let text) = self else { return false }
        return text.utf8.count > Self.textLimit
    }

    /// The message that goes: a text clip's own text, then, after a blank line, what was typed in the list.
    func message(typed: String) -> String {
        guard case .text(let text) = self else { return typed }
        return typed.isEmpty ? text : text + "\n\n" + typed
    }
}

extension ClipboardEntry {
    /// A row of the popup's ★ Saved that is a starred capture: drawn as an image clip is, with the capture's title
    /// (`capture.name`), and pasted as the Library's Copy puts the capture on the clipboard (`ClipboardList.captureToCopy`).
    static func captureRow(_ capture: LinkedCapture, createdAt: Date, pixelWidth: Int, pixelHeight: Int,
                           sourceBundleID: String?) -> ClipboardEntry {
        var row = ClipboardEntry(id: "capture:" + capture.id, kind: .image, text: nil, title: nil,
                                 imageURL: URL(fileURLWithPath: capture.path), libraryPath: capture.path, byteSize: 0,
                                 pixelWidth: pixelWidth, pixelHeight: pixelHeight, sourceBundleID: sourceBundleID, isRemote: false,
                                 firstCopiedAt: createdAt, lastCopiedAt: createdAt, timesCopied: 0, pinnedAt: nil)
        row.capture = capture
        row.isCaptureRow = true
        return row
    }
}

/// Caches grouped clipboard sections keyed by revision, filter, query, text-reading flag, and calendar day.
/// Clears automatically whenever entries, saved captures, text-reading preference, or calendar day change
/// so old entry slices are never retained after invalidation.
nonisolated struct ClipboardSectionsCache {
    struct Generation: Equatable, Sendable {
        let contentRevision: Int
        let savedCapturesRevision: Int
        let readsText: Bool
        let dayStart: Date
    }

    struct QueryKey: Hashable, Sendable {
        let filter: ClipboardFilter
        let query: String
        let includesSnippets: Bool
        let includesSaved: Bool
        let isPopup: Bool
    }

    private static let maxEntries = 8
    private var generation: Generation?
    private var entries: [QueryKey: [ClipboardList.Section]] = [:]
    private var order: [QueryKey] = []

    mutating func sections(
        generation: Generation,
        key: QueryKey,
        compute: () -> [ClipboardList.Section]
    ) -> [ClipboardList.Section] {
        if self.generation != generation {
            self.generation = generation
            entries.removeAll(keepingCapacity: true)
            order.removeAll(keepingCapacity: true)
        }
        if let cached = entries[key] {
            return cached
        }
        let computed = compute()
        if order.count >= Self.maxEntries, let evicted = order.first {
            order.removeFirst()
            entries.removeValue(forKey: evicted)
        }
        entries[key] = computed
        order.append(key)
        return computed
    }

    mutating func clear() {
        generation = nil
        entries.removeAll()
        order.removeAll()
    }

    var cachedQueryCount: Int { entries.count }
}

/// Presentation gate for the warm `ClipboardPopupView` hosting hierarchy: when `isPresented` is false,
/// pixel-heavy subviews (wallpaper backdrop, row thumbnails, detail preview, launcher rows/icons) are
/// unmounted while the panel and SwiftUI AttributeGraph shell stay warm for fast reopens.
nonisolated struct ClipboardPopupPresentationGate: Equatable, Sendable {
    var isPresented: Bool

    var showsBackdrop: Bool { isPresented }
    var showsContent: Bool { isPresented }

    func showsClipboardContent(activeModeIsClipboard: Bool) -> Bool {
        isPresented && activeModeIsClipboard
    }

    func showsLauncherContent(activeModeIsApps: Bool) -> Bool {
        isPresented && activeModeIsApps
    }
}

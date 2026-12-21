import CryptoKit
import Darwin
import Foundation
import os

/// Thread-safe session generation so background scans, zoxide reads, disk cache writes, and icon loads
/// started in an earlier open/enabled session never publish or write after close or disable.
nonisolated final class LauncherSession: Sendable {
    private struct State {
        var generation: UInt64 = 0
        var isActive = false
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    /// Starts a new active session, or returns the active session's token if already active.
    func begin() -> UInt64 {
        state.withLock { s in
            if !s.isActive {
                s.generation &+= 1
                s.isActive = true
            }
            return s.generation
        }
    }

    /// Returns the active session token if a session is currently active, or nil while closed/disabled.
    var currentToken: UInt64? {
        state.withLock { $0.isActive ? $0.generation : nil }
    }

    /// Ends the active session so any in-flight work from it sees `isCurrent(token) == false`.
    func invalidate() {
        state.withLock { s in
            s.generation &+= 1
            s.isActive = false
        }
    }

    func isCurrent(_ token: UInt64) -> Bool {
        state.withLock { $0.isActive && $0.generation == token }
    }
}

/// Which view the popup is showing: the launcher (apps, snippets, commands, folders, sums), when it's on, or the clipboard.
nonisolated enum ClipboardPopupMode: String, CaseIterable, Identifiable, Sendable {
    case clipboard, apps

    var id: Self { self }

    /// Toggles between Clipboard and Apps when enabled; stays in Clipboard when disabled.
    func toggled(launcherEnabled: Bool) -> Self {
        guard launcherEnabled else { return .clipboard }
        return self == .clipboard ? .apps : .clipboard
    }

    /// The popup opens in the launcher, with the clipboard on Tab, as launchers do (the owner, 2026-12-21).
    static func initial(launcherEnabled: Bool) -> Self {
        launcherEnabled ? .apps : .clipboard
    }

    /// Plain Tab toggles Clipboard ↔ Apps when enabled; Shift-Tab leaves the mode unchanged.
    func afterTab(shifted: Bool = false, launcherEnabled: Bool) -> Self {
        guard launcherEnabled else { return .clipboard }
        return shifted ? self : toggled(launcherEnabled: true)
    }
}

/// Which responder currently holds keyboard focus inside the clipboard popup.
nonisolated enum ClipboardPopupFocus: Equatable, Sendable {
    case search
    case control
    case other
}

/// Pure routing decision for key events when the launcher option is enabled.
nonisolated enum ClipboardPopupKeyPolicy {
    enum Decision: Equatable, Sendable {
        case toggleMode
        case handlePopupKey
        case passThroughWithoutRefocus
    }

    static let tabKeyCode = 48
    static let spaceKeyCode = 49
    static let returnKeyCode = 36
    static let keypadEnterKeyCode = 76
    static let escapeKeyCode = 53
    static let arrowKeyCodes: Set<Int> = [123, 124, 125, 126]

    /// Decides how to handle a key press when `launcherEnabled` is true:
    /// - Marked text (IME composition) in the search field passes straight through.
    /// - Plain Tab toggles Clipboard ↔ Apps only while the search field has focus.
    /// - Shift-Tab always passes through without refocusing search (so keyboard navigation works).
    /// - When a non-search control has focus, Tab, Space, Return, and arrows pass through to that control
    ///   without stealing focus back to search; Escape and modified shortcuts still reach the popup.
    static func decide(
        keyCode: Int,
        hasShift: Bool,
        hasCommandOrControlOrOption: Bool,
        focus: ClipboardPopupFocus,
        hasMarkedText: Bool
    ) -> Decision {
        if focus == .search, hasMarkedText {
            return .passThroughWithoutRefocus
        }
        if keyCode == tabKeyCode, !hasCommandOrControlOrOption {
            if !hasShift, focus == .search {
                return .toggleMode
            }
            return .passThroughWithoutRefocus
        }
        if focus == .control, !hasCommandOrControlOrOption {
            if keyCode == escapeKeyCode, !hasShift {
                return .handlePopupKey
            }
            if keyCode == spaceKeyCode || keyCode == returnKeyCode || keyCode == keypadEnterKeyCode
                || arrowKeyCodes.contains(keyCode) {
                return .passThroughWithoutRefocus
            }
        }
        return .handlePopupKey
    }
}

// MARK: - App Catalog & Scanner (ported from Unleash)

/// One app or folder entry. `path` is the identity (favorites are kept by path).
nonisolated struct LauncherAppEntry: Codable, Hashable, Sendable {
    var path: String
    var name: String
    var version: String?

    init(path: String, name: String, version: String? = nil) {
        self.path = path
        self.name = name
        self.version = version
    }

    var folder: String { (path as NSString).deletingLastPathComponent }
}

nonisolated enum LauncherItemKind: Equatable, Sendable {
    case app
    case folder
    case windowCommand(WindowAction)
    case command(LauncherCommand)
    case snippet
    case calculation(LauncherCalculation)
}

/// Sukusho's own pages, as launcher rows.
nonisolated enum LauncherCommand: String, CaseIterable, Sendable {
    case clipboardHistory, snippets, newSnippet

    var itemID: String { "command.\(rawValue)" }

    var title: String {
        switch self {
        case .clipboardHistory: "Clipboard History"
        case .snippets: "Snippets"
        case .newSnippet: "New Snippet"
        }
    }

    var symbolName: String {
        switch self {
        case .clipboardHistory: "list.clipboard"
        case .snippets: "text.badge.star"
        case .newSnippet: "plus"
        }
    }
}

/// Composite row identity so a favorited item listed under both Favorites and its source section has distinct IDs.
nonisolated struct LauncherRowID: Hashable, Sendable {
    let inFavorites: Bool
    let path: String
}

nonisolated struct LauncherRow: Identifiable, Equatable, Sendable {
    let id: LauncherRowID
    let kind: LauncherItemKind
    let path: String
    let title: String
    let detail: String?
    let isFavorite: Bool
}

nonisolated struct LauncherSection: Identifiable, Equatable, Sendable {
    let title: String
    let inFavorites: Bool
    let rows: [LauncherRow]
    var id: String { title }
}

/// Case- and accent-folded Unicode scalars, so matching is an integer loop and a subsequence can
/// never match half of a character. ASCII (most app names) skips Foundation.
nonisolated enum LauncherFold {
    static func scalars<S: StringProtocol>(_ s: S) -> [UInt32] {
        if s.utf8.allSatisfy({ $0 < 0x80 }) {
            return s.utf8.map { UInt32($0 &- 65 < 26 ? $0 | 0x20 : $0) }
        }
        return String(s).folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive],
                                 locale: nil).unicodeScalars.map(\.value)
    }
}

private nonisolated let launcherSpaceScalar: UInt32 = 0x20

/// A name ready for matching: folded scalars, where each word starts, and the words' first letters.
/// Words split at spaces and punctuation, at lower-to-upper case ("TextEdit"), and between
/// letters and digits ("1Password").
nonisolated struct LauncherSearchKey: Sendable {
    let text: [UInt32]
    let wordStarts: [Int]  // offsets into `text`, excluding 0
    let initials: [UInt32]

    init(_ name: String) {
        var text: [UInt32] = []
        var starts: [Int] = []
        var initials: [UInt32] = []
        text.reserveCapacity(name.unicodeScalars.count)

        enum Kind { case sep, lower, upper, digit }
        func kind(_ c: Character) -> Kind {
            if c.isNumber { return .digit }
            if c.isLetter { return c.isUppercase ? .upper : .lower }
            return .sep
        }
        // Split into runs; fold each run on its own so word offsets stay exact.
        var runStart = name.startIndex
        var prev: Kind? = nil
        func flush(_ end: String.Index, isWord: Bool) {
            guard runStart < end else { return }
            let folded = LauncherFold.scalars(name[runStart..<end])
            if isWord, let first = folded.first {
                if !text.isEmpty { starts.append(text.count) }
                initials.append(first)
            }
            text += folded
        }
        for i in name.indices {
            let k = kind(name[i])
            if let p = prev {
                let wasWord = p != .sep, isWord = k != .sep
                let split = wasWord != isWord
                    || (wasWord && isWord && (
                        (p == .lower && k == .upper) || ((p == .digit) != (k == .digit))))
                if split {
                    flush(i, isWord: wasWord)
                    runStart = i
                }
            }
            prev = k
        }
        flush(name.endIndex, isWord: prev.map { $0 != .sep } ?? false)

        self.text = text
        self.wordStarts = starts
        self.initials = initials
    }

    func match(_ q: [UInt32], _ compact: [UInt32]) -> LauncherMatchTier? {
        text.withUnsafeBufferPointer { t in
            q.withUnsafeBufferPointer { q in
                if q.count <= t.count {
                    if Self.matches(q, t, at: 0) { return .prefix }
                    for s in wordStarts where Self.matches(q, t, at: s) { return .wordPrefix }
                    if t.count > q.count {
                        for s in 1...(t.count - q.count) where Self.matches(q, t, at: s) { return .substring }
                    }
                }
                if Self.hasPrefix(initials, compact) { return .initials }
                return compact.withUnsafeBufferPointer { Self.subsequence($0, t) } ? .subsequence : nil
            }
        }
    }

    private static func matches(_ q: UnsafeBufferPointer<UInt32>, _ t: UnsafeBufferPointer<UInt32>, at s: Int) -> Bool {
        if s + q.count > t.count { return false }
        for j in 0..<q.count where t[s + j] != q[j] { return false }
        return true
    }

    private static func hasPrefix(_ a: [UInt32], _ p: [UInt32]) -> Bool {
        p.count <= a.count && a.starts(with: p)
    }

    private static func subsequence(_ q: UnsafeBufferPointer<UInt32>, _ t: UnsafeBufferPointer<UInt32>) -> Bool {
        if q.isEmpty { return true }
        var j = 0
        for c in t where c == q[j] {
            j += 1
            if j == q.count { return true }
        }
        return false
    }
}

nonisolated enum LauncherMatchTier: Int, Sendable { case prefix, wordPrefix, substring, initials, subsequence }

nonisolated struct LauncherRankedMatch: Equatable, Sendable {
    let index: Int
    let tier: LauncherMatchTier
}

/// One list from several sources' ranked matches.
nonisolated enum LauncherRanking {
    /// Bucket = tier's place * 2 + not-favorite; initials and subsequence share the last tier but
    /// initials sort first within it.
    static func slot(_ tier: LauncherMatchTier, favorite: Bool) -> Int {
        switch tier {
        case .prefix, .wordPrefix, .substring: tier.rawValue * 2 + (favorite ? 0 : 1)
        case .initials: favorite ? 6 : 8
        case .subsequence: favorite ? 7 : 9
        }
    }

    /// By tier, favorites first within a tier (in pin order), then what's used most and latest, then in source order,
    /// each source's own order kept. A `demoted` source's matches (folders) never outrank another source's
    /// prefix or word-prefix match, unless they're favorites: "Pro" stays on Premiere Pro rather
    /// than a Projects folder.
    static func merge<T>(_ sources: [(matches: [(value: T, id: String, tier: LauncherMatchTier)], demoted: Bool)],
                         favorites: [String], usage: LauncherUsage = LauncherUsage()) -> [T] {
        let place = Dictionary(favorites.enumerated().map { ($1, $0) }, uniquingKeysWith: { a, _ in a })
        var buckets = [[(value: T, place: Int, rank: Double)]](repeating: [], count: 10)
        for source in sources {
            for match in source.matches {
                let pin = place[match.id]
                var slot = slot(match.tier, favorite: pin != nil)
                if source.demoted, pin == nil { slot = max(slot, 4) }
                buckets[slot].append((match.value, pin ?? .max, usage.rank(match.id)))
            }
        }
        return buckets.flatMap { bucket in
            bucket.enumerated().sorted { ($0.element.place, -$0.element.rank, $0.offset) < ($1.element.place, -$1.element.rank, $1.offset) }
                .map(\.element.value)
        }
    }
}

/// The scanned apps sorted A to Z (or folders in zoxide score order), with what each row needs precomputed:
/// the secondary label that tells same-named apps apart, and the folded scalars the search matches against.
nonisolated struct LauncherCatalog: Sendable {
    let apps: [LauncherAppEntry]
    /// Secondary text after the name, set only when another app has the same name.
    let details: [String?]
    let keys: [LauncherSearchKey]
    private let indexByPath: [String: Int]

    init(_ entries: [LauncherAppEntry], home: String = NSHomeDirectory(), sorted: Bool = true) {
        let apps = sorted ? LauncherCatalog.sortedAZ(entries) : entries
        self.apps = apps
        self.details = LauncherCatalog.details(apps, home: home)
        self.keys = apps.map { LauncherSearchKey($0.name) }
        self.indexByPath = Dictionary(apps.enumerated().map { ($1.path, $0) }, uniquingKeysWith: { a, _ in a })
    }

    static let empty = LauncherCatalog([])

    var count: Int { apps.count }

    func index(ofPath path: String) -> Int? { indexByPath[path] }

    /// Ranked matches with their match tiers, for interleaving apps and folders.
    func searchRanked(_ query: String, pinned: [Int?]) -> [LauncherRankedMatch] {
        let q = LauncherFold.scalars(query.drop(while: { $0 == " " }))
        let compact = q.filter { $0 != launcherSpaceScalar }
        if compact.isEmpty { return [] }
        var buckets = [[LauncherRankedMatch]](repeating: [], count: 10)
        for i in keys.indices {
            guard let tier = keys[i].match(q, compact) else { continue }
            let fav = i < pinned.count && pinned[i] != nil
            buckets[LauncherRanking.slot(tier, favorite: fav)].append(LauncherRankedMatch(index: i, tier: tier))
        }
        for slot in [0, 2, 4, 6, 7] where buckets[slot].count > 1 {
            buckets[slot].sort { pinned[$0.index]! < pinned[$1.index]! }
        }
        return Array(buckets.joined())
    }

    /// Ranked matches as indices into `apps`: name prefix, word prefix, substring, then initials or
    /// subsequence (initials first). Favorites come first within each tier, in pin order; the rest stay A to Z.
    func search(_ query: String, pinned: [Int?]) -> [Int] {
        searchRanked(query, pinned: pinned).map(\.index)
    }

    /// The tier `name` matches `query` at, for tests.
    static func tier(of name: String, for query: String) -> LauncherMatchTier? {
        let q = LauncherFold.scalars(query.drop(while: { $0 == " " }))
        return LauncherSearchKey(name).match(q, q.filter { $0 != launcherSpaceScalar })
    }

    /// Display-name order: case- and accent-insensitive, numbers by value, in the user's locale.
    /// Ties (same name) fall back to the path so the order is stable.
    static func sortedAZ(_ entries: [LauncherAppEntry]) -> [LauncherAppEntry] {
        let locale = Locale.current
        return entries.sorted { a, b in
            switch a.name.compare(b.name, options: [.caseInsensitive, .diacriticInsensitive, .numeric],
                                  range: nil, locale: locale) {
            case .orderedAscending: return true
            case .orderedDescending: return false
            case .orderedSame: return a.path < b.path
            }
        }
    }

    /// For apps that share a (folded) name: the version when it is unique in that group,
    /// otherwise the folder, with the home folder written as `~`.
    static func details(_ apps: [LauncherAppEntry], home: String) -> [String?] {
        var groups: [[UInt32]: [Int]] = [:]
        for (i, app) in apps.enumerated() { groups[LauncherFold.scalars(app.name), default: []].append(i) }
        var out = [String?](repeating: nil, count: apps.count)
        for members in groups.values where members.count > 1 {
            var versionUses: [String: Int] = [:]
            for i in members {
                if let v = apps[i].version, !v.isEmpty { versionUses[v, default: 0] += 1 }
            }
            for i in members {
                if let v = apps[i].version, versionUses[v] == 1 {
                    out[i] = v
                } else {
                    out[i] = abbreviate(apps[i].folder, home: home)
                }
            }
        }
        return out
    }

    static func abbreviate(_ path: String, home: String = NSHomeDirectory()) -> String {
        guard !home.isEmpty, path == home || path.hasPrefix(home + "/") else { return path }
        return "~" + path.dropFirst(home.count)
    }
}

/// Builds the launcher's sections. With nothing typed: Favorites, Suggestions (what's used most and latest), then each
/// source, used ones first. `z ` matches zoxide folders by full path in score order. Anything else is a fuzzy search
/// across every source, under a sum's answer when it is one.
nonisolated enum LauncherList {
    /// One kind of row, with its catalog.
    private struct Source {
        let title: String
        let catalog: LauncherCatalog
        /// Listed with nothing typed; snippets have the Snippets command instead.
        var isListed = true
        /// Listed first but searched last, so "s" finds Safari before Snippets until Snippets is used more.
        var yieldsTies = false
        var isDemoted = false
        let row: (Int) -> (kind: LauncherItemKind, detail: String?)
    }

    private static let suggestionCount = 8

    private static let windowCommandsCatalog = LauncherCatalog(
        WindowAction.allCases.map { LauncherAppEntry(path: $0.itemID, name: $0.title) },
        sorted: false
    )

    static func sections(
        query: String,
        apps: LauncherCatalog,
        folders: LauncherCatalog,
        favorites: LauncherFavorites,
        usage: LauncherUsage = LauncherUsage(),
        commands: [LauncherCommand] = [],
        snippets: LauncherCatalog = .empty,
        includeWindowCommands: Bool = false,
        activeWindowShortcutLabel: (WindowAction) -> String? = { _ in nil },
        home: String = NSHomeDirectory()
    ) -> [LauncherSection] {
        withoutActuallyEscaping(activeWindowShortcutLabel) { shortcutLabel in
            var sources = [
                Source(title: "Commands", catalog: LauncherCatalog(commands.map { .init(path: $0.itemID, name: $0.title) }, sorted: false),
                       yieldsTies: true) {
                    (.command(commands[$0]), nil)
                },
                Source(title: "Applications", catalog: apps) { (.app, apps.details[$0]) },
                // A snippet's version is its keyword (`ClipboardLauncherModel.snippetCatalog`).
                Source(title: "Snippets", catalog: snippets, isListed: false) { (.snippet, snippets.apps[$0].version) },
            ]
            if includeWindowCommands {
                sources.append(Source(title: "Window Management", catalog: windowCommandsCatalog) {
                    let action = WindowAction.allCases[$0]
                    return (.windowCommand(action), shortcutLabel(action))
                })
            }
            sources.append(Source(title: "Folders", catalog: folders, isDemoted: true) {
                (.folder, LauncherCatalog.abbreviate(folders.apps[$0].folder, home: home))
            })
            return sections(query: query, sources: sources, favorites: favorites, usage: usage)
        }
    }

    private static func sections(query: String, sources: [Source], favorites: LauncherFavorites, usage: LauncherUsage) -> [LauncherSection] {
        let pinned = Set(favorites.paths)

        func row(_ index: Int, of source: Source, inFavorites: Bool = false) -> LauncherRow {
            let entry = source.catalog.apps[index]
            let (kind, detail) = source.row(index)
            return LauncherRow(id: LauncherRowID(inFavorites: inFavorites, path: entry.path), kind: kind, path: entry.path,
                               title: entry.name, detail: detail, isFavorite: pinned.contains(entry.path))
        }

        func row(withID id: String, inFavorites: Bool = false) -> LauncherRow? {
            for source in sources {
                if let index = source.catalog.index(ofPath: id) { return row(index, of: source, inFavorites: inFavorites) }
            }
            return nil
        }

        if query.allSatisfy({ $0 == " " }) {
            let favoriteRows = favorites.paths.compactMap { row(withID: $0, inFavorites: true) }
            let suggestions = Array(usage.ranks.filter { !pinned.contains($0.key) }.sorted { $0.value > $1.value }
                .lazy.compactMap { row(withID: $0.key) }.prefix(suggestionCount))
            let suggested = Set(suggestions.map(\.path))
            var sections = [LauncherSection(title: "Favorites", inFavorites: true, rows: favoriteRows),
                            LauncherSection(title: "Suggestions", inFavorites: false, rows: suggestions)]
            for source in sources where source.isListed {
                let entries = source.catalog.apps
                let order = entries.indices.filter { !suggested.contains(entries[$0].path) }
                    .map { (index: $0, rank: usage.rank(entries[$0].path)) }
                    .sorted { ($1.rank, $0.index) < ($0.rank, $1.index) }
                sections.append(LauncherSection(title: source.title, inFavorites: false, rows: order.map { row($0.index, of: source) }))
            }
            return sections.filter { !$0.rows.isEmpty }
        }

        // Leading `z ` routes strictly to zoxide full-path matching in score order (ignoring favorites).
        if let zQuery = Zoxide.keywordQuery(query) {
            let rows = sources.filter(\.isDemoted).flatMap { source in
                source.catalog.apps.indices.filter { Zoxide.matches(source.catalog.apps[$0].path, query: zQuery) }.map { row($0, of: source) }
            }
            return rows.isEmpty ? [] : [LauncherSection(title: "Folders", inFavorites: false, rows: rows)]
        }

        let searched = sources.filter { !$0.yieldsTies } + sources.filter(\.yieldsTies)
        let matches = searched.map { source in
            let places = favorites.paths.enumerated().compactMap { place, path in source.catalog.index(ofPath: path).map { ($0, place) } }
            var pins = [Int?](repeating: nil, count: source.catalog.count)
            for (index, place) in places { pins[index] = place }
            return (matches: source.catalog.searchRanked(query, pinned: pins).map {
                let row = row($0.index, of: source)
                return (value: row, id: row.path, tier: $0.tier)
            }, demoted: source.isDemoted)
        }
        var rows = LauncherRanking.merge(matches, favorites: favorites.paths, usage: usage)
        if let calculation = LauncherCalculation.evaluate(query) {
            rows.insert(LauncherRow(id: LauncherRowID(inFavorites: false, path: "calculation"), kind: .calculation(calculation),
                                    path: "calculation", title: calculation.answer, detail: calculation.expression, isFavorite: false), at: 0)
        }
        return rows.isEmpty ? [] : [LauncherSection(title: "Results", inFavorites: false, rows: rows)]
    }

    /// Moves `selection` by `offset` within `rows` in a single pass, falling back to index 0.
    static func movedSelection(from selection: LauncherRowID?, by offset: Int, in rows: [LauncherRow]) -> LauncherRowID? {
        guard !rows.isEmpty else { return nil }
        let current = selection.flatMap { id in rows.firstIndex { $0.id == id } } ?? 0
        return rows[min(max(current + offset, 0), rows.count - 1)].id
    }
}

/// Finds apps by listing folders. No Spotlight, no LaunchServices database walk.
nonisolated enum LauncherAppScanner {
    struct Root: Sendable {
        var path: String
        /// How many folder levels below `path` to look into for more apps.
        var depth: Int
        init(_ path: String, depth: Int) { self.path = path; self.depth = depth }
    }

    static let finder = "/System/Library/CoreServices/Finder.app"

    /// `/Applications` and `~/Applications` one level down (Utilities, `Chrome Apps.localized`,
    /// vendor folders), `/System/Applications` and its `Utilities`, plus Finder.
    static func defaultRoots(home: String = NSHomeDirectory()) -> [Root] {
        [Root("/Applications", depth: 1),
         Root("/System/Applications", depth: 1),
         Root(home + "/Applications", depth: 1)]
    }

    /// Narrow system app locations reachable from Apple's own `/Applications` symlinks
    /// (e.g. Feedback Assistant in CoreServices and Safari in its Cryptex). Never trusts `/System`
    /// broadly or `/System/Volumes/Data`.
    static let systemAppAliasRoots = [
        "/System/Applications",
        "/System/Library/CoreServices/Applications",
        safariCryptexAliasPath,
        safariCryptexResolvedPath,
    ]

    private static let safariCryptexAliasPath = "/System/Cryptexes/App/System/Applications/Safari.app"
    private static let safariCryptexResolvedPath = "/System/Volumes/Preboot/Cryptexes/App/System/Applications/Safari.app"

    /// Where an `.app` bundle ships its own user-facing apps (Xcode keeps Icon Composer,
    /// Instruments, FileMerge, and Simulator in these folders).
    private static let embeddedAppFolders = [
        ["Contents", "Applications"],
        ["Contents", "Developer", "Applications"],
    ]

    /// Every `.app` under the roots, plus `extras`, each once (a symlinked app counts once),
    /// including apps one level deep in each found app's `Contents/Applications` and
    /// `Contents/Developer/Applications`.
    /// Stays strictly inside non-symlink configured roots: symlinked roots are rejected before
    /// resolving or trusting them, directory symlinks are never descended into, and `.app` symlinks
    /// are validated component-by-component without trusting `/System` broadly.
    static func scan(
        _ roots: [Root] = defaultRoots(),
        extras: [String] = [finder],
        isCancelled: () -> Bool = { false }
    ) -> [LauncherAppEntry] {
        var seen = Set<String>()
        var out: [LauncherAppEntry] = []

        var validRoots: [Root] = []
        var allowedRoots: [String] = []
        for root in roots {
            // Reject symlinked configured roots before resolving or trusting them.
            guard fileType(at: root.path) == S_IFDIR else { continue }
            validRoots.append(root)
            let std = URL(fileURLWithPath: root.path).standardizedFileURL.path
            allowedRoots.append(std)
            let resolved = realPath(root.path)
            if resolved != std { allowedRoots.append(resolved) }
            if std == "/Applications" || std == "/System/Applications" {
                allowedRoots.append(contentsOf: systemAppAliasRoots)
            }
        }

        func add(_ path: String) {
            guard !isCancelled(), seen.insert(realPath(path)).inserted, let entry = entry(at: path) else { return }
            out.append(entry)
        }

        func walkEmbeddedApps(in appPath: String) {
            folders: for components in embeddedAppFolders {
                if isCancelled() { return }
                var dir = appPath
                for component in components {
                    dir += "/" + component
                    guard fileType(at: dir) == S_IFDIR else { continue folders }
                }
                walk(dir, 0, includeNested: false)
            }
        }

        func walk(_ dir: String, _ depth: Int, includeNested: Bool = true) {
            guard !isCancelled(),
                  fileType(at: dir) == S_IFDIR,
                  let names = try? FileManager.default.contentsOfDirectory(atPath: dir) else { return }
            for name in names.sorted() where !name.hasPrefix(".") {
                if isCancelled() { return }
                let path = dir + "/" + name
                guard let kind = fileType(at: path) else { continue }
                if name.hasSuffix(".app") {
                    if kind == S_IFDIR {
                        add(path)
                        if includeNested {
                            walkEmbeddedApps(in: path)
                        }
                    } else if kind == S_IFLNK, symlinkStaysInside(path, allowedRoots: allowedRoots) {
                        add(path)
                    }
                } else if depth > 0, kind == S_IFDIR {
                    walk(path, depth - 1, includeNested: includeNested)
                }
            }
        }

        for root in validRoots {
            if isCancelled() { return out }
            walk(root.path, root.depth)
        }
        for path in extras {
            if isCancelled() { return out }
            add(path)
        }
        return out
    }

    /// Name as Finder shows it (localized, no `.app`), and the short version string.
    static func entry(at path: String) -> LauncherAppEntry? {
        guard isDirectory(path) else { return nil }
        var name = FileManager.default.displayName(atPath: path)
        if name.hasSuffix(".app") { name.removeLast(4) }
        let info = NSDictionary(contentsOfFile: path + "/Contents/Info.plist")
        let version = (info?["CFBundleShortVersionString"] as? String)?
            .trimmingCharacters(in: .whitespaces)
        return LauncherAppEntry(path: path, name: name, version: version?.isEmpty == false ? version : nil)
    }

    static func fileType(at path: String) -> mode_t? {
        var st = stat()
        guard lstat(path, &st) == 0 else { return nil }
        return st.st_mode & S_IFMT
    }

    /// Follows symlink targets lexically via `readlink` and validates every intermediate path component
    /// beneath a trusted root using `lstat`, so no intermediate symlink is followed anywhere under a
    /// trusted root. For Apple's Safari Cryptex link (`/System/Cryptexes/App`), only that exact link
    /// resolving to `/System/Volumes/Preboot/Cryptexes/App` is mapped before verifying components.
    static func symlinkStaysInside(_ path: String, allowedRoots: [String], maxHops: Int = 8) -> Bool {
        var current = path
        var hopsLeft = maxHops
        while hopsLeft > 0 {
            hopsLeft -= 1
            guard let target = try? FileManager.default.destinationOfSymbolicLink(atPath: current) else {
                return false
            }
            let parent = URL(fileURLWithPath: (current as NSString).deletingLastPathComponent, isDirectory: true)
            let resolved = URL(fileURLWithPath: target, relativeTo: parent).standardizedFileURL.path
            guard let verified = verifyComponents(of: resolved, allowedRoots: allowedRoots) else {
                return false
            }
            switch verified {
            case .directory:
                return true
            case .leafSymlink(let leaf):
                current = leaf
            }
        }
        return false
    }

    private enum VerifiedTarget {
        case directory
        case leafSymlink(String)
    }

    private static func verifyComponents(of path: String, allowedRoots: [String]) -> VerifiedTarget? {
        guard let matchedRoot = matchingRoot(for: path, in: allowedRoots) else { return nil }
        var effectiveRoot = matchedRoot
        var effectivePath = path
        // Map Apple's specific Safari Cryptex path strictly to `/System/Volumes/Preboot/Cryptexes/App/System/Applications/Safari.app`.
        if matchedRoot == safariCryptexAliasPath {
            guard path == safariCryptexAliasPath,
                  fileType(at: "/System/Cryptexes") == S_IFDIR,
                  fileType(at: "/System/Cryptexes/App") == S_IFLNK,
                  let linkTarget = try? FileManager.default.destinationOfSymbolicLink(atPath: "/System/Cryptexes/App") else {
                return nil
            }
            let expanded = URL(
                fileURLWithPath: linkTarget,
                relativeTo: URL(fileURLWithPath: "/System/Cryptexes", isDirectory: true)
            ).standardizedFileURL.path
            guard expanded == "/System/Volumes/Preboot/Cryptexes/App" else { return nil }
            effectiveRoot = safariCryptexResolvedPath
            effectivePath = safariCryptexResolvedPath
        }
        if effectiveRoot == safariCryptexResolvedPath {
            return effectivePath == safariCryptexResolvedPath && fileType(at: safariCryptexResolvedPath) == S_IFDIR
                ? .directory : nil
        }
        guard fileType(at: effectiveRoot) == S_IFDIR else { return nil }
        guard effectivePath != effectiveRoot else { return .directory }
        let relative = String(effectivePath.dropFirst(effectiveRoot.count + 1))
        let components = relative.split(separator: "/").map(String.init)
        var cursor = effectiveRoot
        for (index, comp) in components.enumerated() {
            let isLeaf = index == components.count - 1
            cursor += "/" + comp
            guard let kind = fileType(at: cursor) else { return nil }
            if isLeaf {
                if kind == S_IFDIR { return .directory }
                if kind == S_IFLNK { return .leafSymlink(cursor) }
                return nil
            }
            guard kind == S_IFDIR else { return nil }
        }
        return nil
    }

    private static func matchingRoot(for path: String, in roots: [String]) -> String? {
        roots
            .map { $0.hasSuffix("/") ? String($0.dropLast()) : $0 }
            .filter { path == $0 || path.hasPrefix($0 + "/") }
            .max(by: { $0.count < $1.count })
    }

    static func isDirectory(_ path: String) -> Bool {
        var dir: ObjCBool = false
        return FileManager.default.fileExists(atPath: path, isDirectory: &dir) && dir.boolValue
    }

    static func realPath(_ path: String) -> String {
        guard let p = realpath(path, nil) else { return path }
        defer { free(p) }
        return String(cString: p)
    }
}

/// Pinned apps and folders by path, in the order they were pinned. Saved as a JSON array of paths.
nonisolated struct LauncherFavorites: Equatable, Sendable {
    private(set) var paths: [String]

    init(_ paths: [String] = []) { self.paths = paths }

    func contains(_ path: String) -> Bool { paths.contains(path) }

    /// Pins at the end, or unpins. Returns whether it is pinned now.
    @discardableResult
    mutating func toggle(_ path: String) -> Bool {
        if let i = paths.firstIndex(of: path) {
            paths.remove(at: i)
            return false
        }
        paths.append(path)
        return true
    }

    /// A missing or unreadable file is an empty list, so a bad file never stops the app.
    static func load(_ url: URL) -> LauncherFavorites {
        guard let data = try? Data(contentsOf: url),
              let paths = try? JSONDecoder().decode([String].self, from: data) else { return LauncherFavorites() }
        return LauncherFavorites(paths)
    }

    func save(_ url: URL) throws {
        try LauncherStore.write(paths, to: url)
    }
}

/// How often and how lately each row was opened, as one number. Each opening adds 1 to a score that halves every week;
/// what's kept is that score's log₂ as it would have been at a fixed date, so rows keep their order as time passes and
/// only an opening computes anything.
nonisolated struct LauncherUsage: Codable, Equatable, Sendable {
    static let halfLife: TimeInterval = 7 * 86_400
    /// By row id. shortcut: never pruned; cap it if the file ever passes a few thousand rows.
    private(set) var ranks: [String: Double] = [:]

    /// Higher first; a row never opened ranks below all others.
    func rank(_ id: String) -> Double { ranks[id] ?? -.infinity }

    mutating func record(_ id: String, at date: Date = .now) {
        let opening = date.timeIntervalSinceReferenceDate / Self.halfLife
        let before = rank(id)
        // log₂(2^before + 2^opening), without the powers' overflow.
        ranks[id] = max(before, opening) + log2(1 + exp2(-abs(before - opening)))
    }

    /// A missing or unreadable file is no usage yet.
    static func load(_ url: URL) -> LauncherUsage {
        (try? Data(contentsOf: url)).flatMap { try? JSONDecoder().decode(LauncherUsage.self, from: $0) } ?? LauncherUsage()
    }
}

nonisolated enum LauncherStore {
    static func loadApps(_ url: URL) -> [LauncherAppEntry]? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode([LauncherAppEntry].self, from: data)
    }

    static func encode<T: Encodable>(_ value: T) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .withoutEscapingSlashes]
        return try encoder.encode(value)
    }

    static func writeData(_ data: Data, to url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(),
                                                withIntermediateDirectories: true)
        try data.write(to: url, options: .atomic)
    }

    static func write<T: Encodable>(_ value: T, to url: URL) throws {
        try writeData(try encode(value), to: url)
    }
}

// MARK: - zoxide Folders (ported from Unleash)

/// The folders zoxide knows (`zoxide query --list --score --all`). An app gets no shell PATH, so the
/// binary is looked for where Homebrew (and cargo/local installs) put it.
nonisolated enum Zoxide {
    struct Folder: Equatable, Sendable {
        let path: String
        let score: Double

        init(path: String, score: Double) {
            self.path = path
            self.score = score
        }
    }

    static let candidates = ["/opt/homebrew/bin/zoxide", "/usr/local/bin/zoxide"]

    static func defaultCandidates(home: String = NSHomeDirectory()) -> [String] {
        candidates + [home + "/.local/bin/zoxide", home + "/.cargo/bin/zoxide"]
    }

    struct Identity: Codable, Equatable, Sendable {
        let path: String
        fileprivate let digest: Data
    }

    @MainActor
    struct Approval {
        let storage: AgentAuthorizationStorage

        func load() -> Identity? {
            guard let data = try? storage.load() else { return nil }
            return try? JSONDecoder().decode(Identity?.self, from: data)
        }

        func save(_ identity: Identity?) throws {
            try storage.save(JSONEncoder().encode(identity))
        }
    }

    struct Binary: Sendable {
        let identity: Identity
        fileprivate let bytes: Data
    }

    static func binary(in candidates: [String] = candidates) -> Binary? {
        for candidate in candidates {
            let path = URL(fileURLWithPath: candidate).resolvingSymlinksInPath().path
            if let binary = readBinary(at: path) { return binary }
        }
        return nil
    }

    private static func readBinary(at path: String) -> Binary? {
        guard access(path, X_OK) == 0 else { return nil }
        let fd = open(path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else { return nil }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_mode & 0o111 != 0,
              info.st_size > 0, info.st_size <= 32 * 1024 * 1024,
              let bytes = try? handle.read(upToCount: Int(info.st_size) + 1), bytes.count == info.st_size else { return nil }
        return Binary(identity: Identity(path: path, digest: Data(SHA256.hash(data: bytes))), bytes: bytes)
    }

    /// Lines like `  96.0 /Users/me/My Folder`: a right-aligned score, one space, the path (which
    /// may itself hold spaces). Lines that don't fit are skipped.
    static func parse(_ output: String) -> [Folder] {
        output.split(separator: "\n").compactMap { line in
            let trimmed = line.drop(while: { $0 == " " })
            guard let gap = trimmed.firstIndex(of: " "), let score = Double(trimmed[..<gap]) else { return nil }
            let path = trimmed[trimmed.index(after: gap)...]
            guard path.hasPrefix("/") else { return nil }
            return Folder(path: String(path), score: score)
        }
    }

    enum FetchResult: Equatable, Sendable {
        case success([Folder])
        case needsApproval(Identity)
        case failed
        case cancelled
    }

    /// Runs zoxide (most-used first, as it prints them) with a monotonic deadline, output byte cap,
    /// and cancellation hook on both the non-blocking pipe read and child exit so neither a hung child
    /// nor a background descendant holding stdout open can wedge folder refreshes.
    /// `--all` so zoxide never prunes its database or probes protected folders on listing; Finder
    /// resolves the chosen folder when the user explicitly opens it.
    static func fetch(
        binary: Binary,
        approved: Identity?,
        timeout: TimeInterval = 3.0,
        maxBytes: Int = 4 * 1024 * 1024,
        isCancelled: @escaping @Sendable () -> Bool = { false },
        launch: (Process) throws -> Void = { try $0.run() }
    ) -> FetchResult {
        if isCancelled() { return .cancelled }
        guard binary.identity == approved else { return .needsApproval(binary.identity) }

        // Run the bytes we hashed so an install or symlink replacement can't swap the checked file before launch.
        let files = FileManager.default
        let staging = files.temporaryDirectory.appendingPathComponent("Sukusho-zoxide-\(UUID().uuidString)", isDirectory: true)
        do { try files.createDirectory(at: staging, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700]) }
        catch { return .failed }
        defer { try? files.removeItem(at: staging) }
        let executable = staging.appendingPathComponent("zoxide")
        do {
            try binary.bytes.write(to: executable, options: .withoutOverwriting)
            try files.setAttributes([.posixPermissions: 0o500], ofItemAtPath: executable.path)
        } catch { return .failed }

        let process = Process()
        process.executableURL = executable
        process.arguments = ["query", "--list", "--score", "--all"]
        let out = Pipe()
        process.standardOutput = out
        process.standardError = FileHandle.nullDevice
        if isCancelled() { return .cancelled }
        do { try launch(process) } catch { return .failed }

        try? out.fileHandleForWriting.close()
        let reader = out.fileHandleForReading
        defer { try? reader.close() }

        let fd = reader.fileDescriptor
        let currentFlags = fcntl(fd, F_GETFL, 0)
        if currentFlags >= 0 {
            _ = fcntl(fd, F_SETFL, currentFlags | O_NONBLOCK)
        }

        let deadlineNs = monotonicNowNs() &+ UInt64(max(0, timeout) * 1_000_000_000)
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 16_384)
        var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)

        readLoop: while true {
            if isCancelled() {
                stopProcess(process)
                return .cancelled
            }
            let now = monotonicNowNs()
            if now >= deadlineNs {
                stopProcess(process)
                return .failed
            }
            let remainingMs = Int32(min(40, max(1, (deadlineNs - now + 999_999) / 1_000_000)))
            pfd.revents = 0
            let ready = poll(&pfd, 1, remainingMs)
            if ready == 0 { continue }
            if ready < 0 {
                if errno == EINTR { continue }
                stopProcess(process)
                return .failed
            }
            if (pfd.revents & Int16(POLLERR | POLLNVAL)) != 0 {
                stopProcess(process)
                return .failed
            }
            while true {
                let n = buffer.withUnsafeMutableBytes { ptr in
                    read(fd, ptr.baseAddress, ptr.count)
                }
                if n > 0 {
                    data.append(buffer, count: n)
                    if data.count > maxBytes {
                        stopProcess(process)
                        return .failed
                    }
                } else if n == 0 {
                    break readLoop
                } else if errno == EAGAIN || errno == EWOULDBLOCK {
                    break
                } else if errno == EINTR {
                    continue
                } else {
                    stopProcess(process)
                    return .failed
                }
            }
        }

        // Wait boundedly for the direct child to finish after stdout EOF.
        while process.isRunning {
            if isCancelled() {
                stopProcess(process)
                return .cancelled
            }
            if monotonicNowNs() >= deadlineNs {
                stopProcess(process)
                return .failed
            }
            usleep(10_000)
        }
        process.waitUntilExit()
        if isCancelled() { return .cancelled }
        guard process.terminationStatus == 0 else { return .failed }
        return .success(parse(String(decoding: data, as: UTF8.self)))
    }

    private static func monotonicNowNs() -> UInt64 {
        clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
    }

    private static func stopProcess(_ process: Process) {
        guard process.isRunning else {
            process.waitUntilExit()
            return
        }
        let pid = process.processIdentifier
        process.terminate()
        let killAt = monotonicNowNs() &+ 60_000_000
        while process.isRunning, monotonicNowNs() < killAt {
            usleep(10_000)
        }
        if process.isRunning {
            kill(pid, SIGKILL)
        }
        process.waitUntilExit()
    }

    /// As list rows: named after the folder, kept in zoxide's order. Folders inside app bundles are
    /// skipped: they'd share the app's id (its path).
    static func entries(_ folders: [Folder]) -> [LauncherAppEntry] {
        folders.filter { !$0.path.contains(".app/") && !$0.path.hasSuffix(".app") }
            .map { LauncherAppEntry(path: $0.path, name: ($0.path as NSString).lastPathComponent) }
    }

    /// Catalog of zoxide folders in descending score order (not A to Z).
    static func catalog(_ folders: [Folder]) -> LauncherCatalog {
        LauncherCatalog(entries(folders.sorted { $0.score > $1.score }), sorted: false)
    }

    /// The query after a leading `z ` keyword, or nil for normal search.
    static func keywordQuery(_ query: String) -> String? {
        query.hasPrefix("z ") ? String(query.dropFirst(2)) : nil
    }

    private static let rootLocale = Locale(identifier: "")

    /// Whether `path` matches `query` the way `z` does: every word in order, after lowercasing,
    /// matched literally on UTF-8 bytes, with the last word inside the last path component. An
    /// empty query matches every path.
    static func matches(_ path: String, query: String) -> Bool {
        let words = query.split(whereSeparator: \.isWhitespace).map { Array($0.lowercased(with: rootLocale).utf8) }
        guard let last = words.last else { return true }
        let bytes = Array(path.lowercased(with: rootLocale).utf8)
        guard let lastStart = lastIndex(of: last, in: bytes) else { return false }
        if bytes[(lastStart + last.count)...].contains(UInt8(ascii: "/")) { return false }
        var cursor = 0
        for word in words.dropLast() {
            guard let start = firstIndex(of: word, in: bytes, from: cursor, end: lastStart) else { return false }
            cursor = start + word.count
        }
        return true
    }

    private static func firstIndex(of needle: [UInt8], in haystack: [UInt8], from start: Int, end: Int) -> Int? {
        guard needle.count <= end - start else { return nil }
        for i in start...(end - needle.count) where haystack[i..<(i + needle.count)].elementsEqual(needle) {
            return i
        }
        return nil
    }

    private static func lastIndex(of needle: [UInt8], in haystack: [UInt8]) -> Int? {
        guard needle.count <= haystack.count else { return nil }
        for i in stride(from: haystack.count - needle.count, through: 0, by: -1)
            where haystack[i..<(i + needle.count)].elementsEqual(needle)
        {
            return i
        }
        return nil
    }

    /// Folders matching `query` the way `z` does, ranked by zoxide's score (highest first).
    static func match(_ query: String, in folders: [Folder]) -> [Folder] {
        folders.filter { matches($0.path, query: query) }.sorted { $0.score > $1.score }
    }
}

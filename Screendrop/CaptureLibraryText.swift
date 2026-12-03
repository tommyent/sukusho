import CoreGraphics
import CryptoKit
import Foundation

/// One line Vision read, its box normalized to the image with a top-left origin.
nonisolated struct CaptureTextLine: Sendable, Equatable {
    var text: String
    var box: CGRect
}

/// The words the Library found in one capture. Kept apart from the capture,
/// its sidecar and History, so the whole index can be thrown away and read
/// again. It never leaves this Mac.
nonisolated struct CaptureTextEntry: Codable, Sendable, Equatable {
    /// Bump to read every capture again after the reading changes.
    static let currentVersion = 2

    var id: String
    var version = Self.currentVersion
    /// The capture's path plus modification date when it was read, so an
    /// edited capture is read again.
    var fingerprint: String
    var paragraphs: [String]
    /// A recording's saved captions, joined.
    var transcript: String?
    var annotationText: String?
    var keystrokeText: String?
    /// What Apple Intelligence made of it, once asked.
    var insight: CaptureInsight?
    /// Suggested tags the user dismissed, folded.
    var dismissedSuggestions: [String]?

    /// What the inspector shows and Copy Text copies.
    var displayParagraphs: [String] { paragraphs + (transcript.map { [$0] } ?? []) }

    func isCurrent(fingerprint: String) -> Bool {
        version == Self.currentVersion && self.fingerprint == fingerprint
    }
}

nonisolated extension CaptureTextEntry {
    /// What a read found: each frame's lines regrouped into paragraphs, with
    /// text a later frame repeats dropped. Nil when no frame could be read,
    /// even beside a transcript, so the capture stays unread and is tried
    /// again instead of being stored without the words on screen.
    init?(id: String, fingerprint: String, frames: [[CaptureTextLine]?], transcript: String?) {
        let read = frames.compactMap { $0 }
        guard !read.isEmpty else { return nil }
        var seen = Set<String>()
        self.init(id: id, fingerprint: fingerprint,
                  paragraphs: read.flatMap(CaptureReadableText.paragraphs).filter { seen.insert($0).inserted },
                  transcript: transcript?.isEmpty == false ? transcript : nil)
    }
}

nonisolated enum CaptureRecordingSearchText {
    static func transcript(cues: [RecordingSubtitleCue]?, words: [RecordingTranscriptWord]?, masks: [RecordingRedaction]) -> String? {
        cues?.filter { cue in !masks.contains { $0.covers(sourceStart: cue.start, sourceEnd: cue.end) } }
            .map(\.text).joined(separator: " ")
            ?? words?.filter { word in !masks.contains { $0.covers(sourceStart: word.start, sourceEnd: word.end) } }
            .map(\.displayText).joined(separator: " ")
    }

    static func shortcuts(_ events: [RecordingKeystrokeEvent], masks: [RecordingRedaction]) -> String {
        events.filter { key in !masks.contains { $0.covers(sourceStart: key.time, sourceEnd: key.time) } }
            .map(RecordingAgentPromptPlan.shortcutLabel).joined(separator: " ")
    }
}

/// Decode just visible labels, without loading embedded images or private base-image metadata.
nonisolated enum CaptureAnnotationSearchText {
    private struct Sidecar: Decodable {
        var version: Int
        var shapes: [Shape]
        struct Shape: Decodable {
            var opacity: Double?
            var kind: Kind
        }
        struct Kind: Decodable {
            struct Payload: Decodable { var _0: Label }
            struct Label: Decodable { var text: String?; var label: String? }
            struct Mask: Decodable {}
            var text: Payload?
            var arrow: Payload?
            var redaction: Mask?
        }
    }

    static func read(_ url: URL) -> String? {
        guard let data = try? Data(contentsOf: url),
              let sidecar = try? JSONDecoder().decode(Sidecar.self, from: data),
              (2...3).contains(sidecar.version),
              !sidecar.shapes.contains(where: { $0.kind.redaction != nil }) else { return nil }
        return sidecar.shapes.filter { ($0.opacity ?? 1) > 0 }
            .compactMap { $0.kind.text?._0.text ?? $0.kind.arrow?._0.label }.joined(separator: "\n")
    }
}

/// What Apple Intelligence wrote about one capture. Kept in its index entry
/// on this Mac; it never reaches a file name, an upload or a share page.
nonisolated struct CaptureInsight: Codable, Sendable, Equatable {
    /// Bump to ask the model about every capture again after the prompt changes.
    static let currentVersion = 1

    var version = Self.currentVersion
    var title: String?
    var keywords: [String] = []
    var category: String?
    /// The model refused or its guardrails stopped it: not asked again
    /// until `currentVersion` changes.
    var declined = false

    var isCurrent: Bool { version == Self.currentVersion }
}

/// Model titles and suggested tags: which to show and which to offer.
nonisolated enum CaptureInsightRules {
    /// The user's name always wins, then the model's title, then the date.
    /// The user's name, else the model's title, else the app and window it was taken from, else the date. Without a
    /// model (macOS 26, or switched off) the source tells captures apart where the date doesn't (Fable #2).
    static func title(customName: String?, modelTitle: String?, sourceTitle: String? = nil, dateTitle: String) -> String {
        customName ?? modelTitle ?? sourceTitle ?? dateTitle
    }

    /// A multi-selection's names, one a line, as the cards show them: up to five, else four and "and N more" (owner,
    /// 2026-12-03: "N captures selected" said too little, sd-b8gx).
    static func selectionNames(_ names: [String]) -> [String] {
        names.count <= 5 ? names : names.prefix(4) + ["and \(names.count - 4) more"]
    }

    static func gridTitle(name: String?, model: String?, app: String?, window: String?, fallback: String) -> String {
        [name, model, sourceTitle(appName: app, windowTitle: window), app]
            .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .first { !$0.isEmpty } ?? fallback
    }

    /// "Safari: Screenshot - Wikipedia", when the window has a title; nil without one, since an app's name alone
    /// says less than the time.
    static func sourceTitle(appName: String?, windowTitle: String?) -> String? {
        guard let window = windowTitle?.trimmingCharacters(in: .whitespacesAndNewlines), !window.isEmpty else { return nil }
        guard let app = appName?.trimmingCharacters(in: .whitespacesAndNewlines), !app.isEmpty, app != window else { return window }
        return "\(app): \(window)"
    }

    /// Stored model output shows while its switch is on, even once the model
    /// is gone (removed to free disk space): it's data by then. The switch
    /// off hides it and keeps it; it stays in force while Settings hides it.
    static func visible(_ insight: CaptureInsight?, enabled: Bool) -> CaptureInsight? {
        enabled && insight?.declined == false ? insight : nil
    }

    /// The model is asked about new captures only while it's here, switched
    /// on, and the Library reads text.
    static func runs(modelAvailable: Bool, enabled: Bool, readsText: Bool) -> Bool {
        modelAvailable && enabled && readsText
    }

    /// Tags to offer one capture: the app it came from (no model needed),
    /// then the model's category and keywords. None it has or the user
    /// dismissed, compared ignoring case, each in the Library's spelling.
    static func suggestions(appName: String?, insight: CaptureInsight?, tags: [String], libraryTags: [String],
                            dismissed: [String]) -> [String] {
        let candidates = [appName, insight?.category].compactMap { $0 } + (insight?.keywords.prefix(5) ?? [])
        var taken = Set((tags + dismissed).map(fold))
        return candidates.compactMap { candidate in
            let trimmed = candidate.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, taken.insert(fold(trimmed)).inserted else { return nil }
            return libraryTags.first { $0.caseInsensitiveCompare(trimmed) == .orderedSame } ?? trimmed
        }
    }

    /// A keyword the model lowercased, in the capture's own spelling when a
    /// line writes it with capitals past its start ("lisbon" → "Lisbon");
    /// a word capitalized only where a line starts keeps the model's case.
    static func spelling(of keyword: String, in lines: [String]) -> String {
        guard keyword == keyword.lowercased() else { return keyword }
        for line in lines {
            var from = line.startIndex
            while let range = line.range(of: keyword, options: .caseInsensitive, range: from..<line.endIndex) {
                let isWord = !(line[..<range.lowerBound].last?.isLetter ?? false) && !(line[range.upperBound...].first?.isLetter ?? false)
                if isWord, range.lowerBound != line.startIndex, line[range] != keyword { return String(line[range]) }
                from = range.upperBound
            }
        }
        return keyword
    }

    /// How a dismissed suggestion is remembered.
    static func fold(_ tag: String) -> String {
        tag.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    /// A model title as it shows: 2–6 words, no quotes or trailing period,
    /// starting with a capital unless its first word is cased on purpose
    /// ("iPhone"). A longer one loses its trailing phrase ("… with a
    /// whetstone"), else what follows a heading read together with the text
    /// under it, where a capital follows a word with none ("Quarterly
    /// roadmap review Q4 goals: …"; Title Case and all caps aren't cut, so
    /// the date stays); a lone word gets
    /// what it belongs to from the window title or the app ("Battery ·
    /// System Settings"). Nil when none of that fits.
    static func cleanTitle(_ raw: String, windowTitle: String? = nil, appName: String? = nil) -> String? {
        let title = raw.trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: "\"'“”‘’.:")))
        var words = title.split(whereSeparator: \.isWhitespace).map(String.init)
        if words.count > 6, let cut = words.indices.last(where: { (2...6).contains($0) && connectors.contains(words[$0].lowercased()) })
            ?? words.indices.first(where: { (2...6).contains($0) && words[$0].first?.isUppercase == true && words[$0 - 1] == words[$0 - 1].lowercased() }) {
            words = Array(words[..<cut])
        }
        if words.count == 1, let context = context(for: words[0], windowTitle: windowTitle, appName: appName) {
            words += ["·"] + context.split(separator: " ").map(String.init)
        }
        guard (2...6).contains(words.filter { $0 != "·" }.count), words.joined(separator: " ").count <= 60 else { return nil }
        if words[0] == words[0].lowercased() { words[0] = words[0].prefix(1).uppercased() + words[0].dropFirst() }
        return words.joined(separator: " ")
    }

    private static let connectors: Set<String> = ["with", "in", "for", "from", "by", "via"]

    /// The first part of the window title that isn't the word itself
    /// ("Payouts – Stripe Dashboard" → "Stripe Dashboard"), else the app.
    private static func context(for word: String, windowTitle: String?, appName: String?) -> String? {
        let separators = [" – ", " — ", " - ", " | ", " · ", ": "]
        let parts = separators.reduce([windowTitle ?? ""]) { parts, separator in parts.flatMap { $0.components(separatedBy: separator) } }
            .map { $0.trimmingCharacters(in: .whitespaces) }
        return (parts + [appName ?? ""]).first { part in
            !part.isEmpty && part.caseInsensitiveCompare(word) != .orderedSame && (1...4).contains(part.split(separator: " ").count)
        }
    }
}

nonisolated struct InsightModelCooldown {
    private(set) var retryAt: Date?
    private var backoff: TimeInterval = 0

    mutating func recordFailure(at now: Date, retryDelay: TimeInterval) {
        backoff = min(60 * 60, max(retryDelay, backoff * 2))
        retryAt = now.addingTimeInterval(backoff)
    }

    mutating func expire(at now: Date) {
        if let retryAt, retryAt <= now { self.retryAt = nil }
    }

    mutating func reset() {
        self = Self()
    }
}

/// Which captures to read and which entries to forget after a Library scan.
nonisolated enum CaptureTextIndexPlan {
    struct Capture: Sendable, Equatable {
        var id: String
        var fingerprint: String
        var createdAt: Date
    }

    /// Extracts the trailing redaction tag (`:r=...`) from a capture fingerprint, if any.
    static func redactionTag(in fingerprint: String?) -> String? {
        guard let fingerprint, let range = fingerprint.range(of: ":r=", options: .backwards) else { return nil }
        return String(fingerprint[range.lowerBound...])
    }

    static let unreadableRedactionTag = ":r=unreadable"

    /// Live captures whose stored OCR/insight entry no longer matches the current
    /// redaction state (or whose redaction state is unreadable) and must be purged
    /// immediately from memory and disk, even when Library text reading is off.
    static func redactionInvalidated(_ captures: [Capture], entries: [String: CaptureTextEntry]) -> [String] {
        captures.compactMap { capture in
            guard let entry = entries[capture.id] else { return nil }
            let currentTag = redactionTag(in: capture.fingerprint)
            if currentTag == unreadableRedactionTag || redactionTag(in: entry.fingerprint) != currentTag {
                return capture.id
            }
            return nil
        }
    }

    /// Captures with no current entry, newest first.
    static func stale(_ captures: [Capture], entries: [String: CaptureTextEntry], skipping: Set<String> = []) -> [Capture] {
        captures.filter { capture in
            !skipping.contains(capture.fingerprint) && entries[capture.id]?.isCurrent(fingerprint: capture.fingerprint) != true
        }
        .sorted { $0.createdAt > $1.createdAt }
    }

    /// How long a capture whose read failed waits before it's read again.
    /// Vision can keep failing in one process for a while (2026-10-24), so
    /// a failure isn't final until the app quits.
    static let retryDelay: TimeInterval = 300

    /// Fingerprints still waiting for their next OCR attempt.
    static func waiting(retryAt: [String: Date], now: Date) -> [String: Date] {
        retryAt.filter { $0.value > now }
    }

    /// Captures whose text is read but that the model hasn't seen, newest
    /// first: those taken since `since`, or all of them once the user asks
    /// for existing captures. `older` counts the ones still waiting for that.
    static func dueForInsight(_ captures: [Capture], entries: [String: CaptureTextEntry], since: Date,
                              includesExisting: Bool, lastFailure: [String: Date] = [:],
                              skipping: Set<String> = []) -> (due: [Capture], older: Int) {
        var due: [Capture] = [], older = 0
        for capture in captures {
            guard !skipping.contains(capture.fingerprint),
                  let entry = entries[capture.id], entry.isCurrent(fingerprint: capture.fingerprint),
                  entry.insight?.isCurrent != true else { continue }
            if includesExisting || capture.createdAt >= since { due.append(capture) } else { older += 1 }
        }
        // Give other captures a turn when a particular input repeatedly times out.
        return (due.sorted { lhs, rhs in
            let left = lastFailure[lhs.id] ?? .distantPast, right = lastFailure[rhs.id] ?? .distantPast
            return left == right ? lhs.createdAt > rhs.createdAt : left < right
        }, older)
    }

    /// The long side, in pixels, to read a width × height image at: at most
    /// 4096, but never shrinking the short side below 1600, so Retina body
    /// text in a tall scrolling capture stays legible when read in tiles
    /// (at 1000, Vision misread 24 px text), never past 40 MP decoded, and
    /// never larger than the image. 4096 for an unknown size.
    static func readingSize(width: Int, height: Int) -> Int {
        let long = Double(max(width, height)), short = Double(min(width, height))
        guard short > 0 else { return 4096 }
        let scale = min(1, max(4096 / long, 1600 / short), (40_000_000 / (long * short)).squareRoot())
        return Int((long * scale).rounded())
    }

    /// Entries whose capture is gone. Only a complete scan can say that: one
    /// where History and the Recordings folder both read in full. An empty
    /// scan more likely means a failed load than a Library emptied at once,
    /// so it removes nothing either.
    static func removed(entryIDs: some Sequence<String>, liveIDs: Set<String>, isComplete: Bool) -> [String] {
        !isComplete || liveIDs.isEmpty ? [] : entryIDs.filter { !liveIDs.contains($0) }
    }
}

/// Vision reads an image at a bounded size of its own, so a long scrolling
/// capture read in one go comes back empty. One more than twice as long as
/// it is wide (or the other way round) is read in overlapping tiles about
/// 1.5 short sides long; each tile keeps only the lines centred in its own
/// band, so the overlap yields each line once.
nonisolated enum CaptureTextTiling {
    struct Tile: Equatable {
        /// In the image's pixels, top-left origin, as `CGImage.cropping` takes it.
        var rect: CGRect
        /// Where along the long side this tile's lines may be centred.
        var owned: Range<CGFloat>
    }

    static func tiles(width: Int, height: Int) -> [Tile] {
        let w = CGFloat(width), h = CGFloat(height)
        let isTall = h >= w
        let long = max(w, h), short = min(w, h)
        guard short > 0, long > short * 2 else { return [Tile(rect: CGRect(x: 0, y: 0, width: w, height: h), owned: 0..<max(long, 1))] }
        let length = (short * 1.5).rounded(), overlap = (short / 5).rounded()
        var tiles: [Tile] = []
        var start: CGFloat = 0
        while true {
            let end = min(start + length, long)
            let owned = (start == 0 ? 0 : start + overlap / 2)..<(end >= long ? long : end - overlap / 2)
            tiles.append(Tile(rect: isTall ? CGRect(x: 0, y: start, width: w, height: end - start)
                                           : CGRect(x: start, y: 0, width: end - start, height: h), owned: owned))
            if end >= long { return tiles }
            start = end - overlap
        }
    }

    /// Each tile's lines, its boxes normalized to the tile, as one image's.
    static func merge(_ pieces: [(tile: Tile, lines: [CaptureTextLine])], width: Int, height: Int) -> [CaptureTextLine] {
        let w = CGFloat(width), h = CGFloat(height)
        return pieces.flatMap { tile, lines in
            lines.compactMap { line in
                let r = tile.rect
                let box = CGRect(x: (r.minX + line.box.minX * r.width) / w, y: (r.minY + line.box.minY * r.height) / h,
                                 width: line.box.width * r.width / w, height: line.box.height * r.height / h)
                let centre = h >= w ? box.midY * h : box.midX * w
                return tile.owned.contains(centre) ? CaptureTextLine(text: line.text, box: box) : nil
            }
        }
    }
}

/// The index on disk: one small JSON file per capture.
nonisolated struct CaptureTextIndexStore: Sendable {
    let directory: URL

    func loadAll() -> [String: CaptureTextEntry] {
        let files = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        let decoder = JSONDecoder()
        var entries: [String: CaptureTextEntry] = [:]
        for file in files where file.pathExtension == "json" {
            guard let data = try? Data(contentsOf: file),
                  let entry = try? decoder.decode(CaptureTextEntry.self, from: data) else { continue }
            entries[entry.id] = entry
        }
        return entries
    }

    func save(_ entry: CaptureTextEntry) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try JSONEncoder().encode(entry).write(to: url(for: entry.id), options: .atomic)
    }

    func remove(ids: [String]) {
        for id in ids { try? FileManager.default.removeItem(at: url(for: id)) }
    }

    /// Recording IDs hold file paths, so files are named by a hash of the ID.
    func url(for id: String) -> URL {
        let digest = SHA256.hash(data: Data(id.utf8)).prefix(16).map { String(format: "%02x", $0) }.joined()
        return directory.appendingPathComponent(digest).appendingPathExtension("json")
    }
}

/// Serializes per-ID saves against immediate purges so an older queued save
/// can never recreate a purged file after `purgeNow` removes it.
nonisolated final class CaptureTextIndexWriteFence: @unchecked Sendable {
    private let lock = NSLock()
    private var generations: [String: UInt64] = [:]
    private let purgeDerived: @Sendable ([String]) -> Void

    init(purgeDerived: @escaping @Sendable ([String]) -> Void = { _ in }) {
        self.purgeDerived = purgeDerived
    }

    func generation(for id: String) -> UInt64 {
        lock.withLock { generations[id, default: 0] }
    }

    func saveIfCurrent(_ entry: CaptureTextEntry, generation: UInt64, in store: CaptureTextIndexStore) throws {
        try lock.withLock {
            guard generations[entry.id, default: 0] == generation else { return }
            try store.save(entry)
        }
    }

    func purgeNow(ids: [String], in store: CaptureTextIndexStore) {
        lock.withLock {
            for id in ids { generations[id, default: 0] &+= 1 }
            store.remove(ids: ids)
            purgeDerived(ids)
        }
    }
}

/// Library search text. Plain words match the way the name and tags always
/// have, ignoring case and accents, so "cafe" finds "Café"; operators such as
/// `app:chrome` narrow by a field. Every part has to match.
nonisolated struct CaptureLibraryQuery: Equatable, Sendable {
    struct Term: Equatable, Sendable {
        let words: [String]
        let quoted: Bool

        func matches(_ field: [String]) -> Bool {
            field.indices.contains { start in
                field[start...].starts(with: words) { candidate, word in
                    quoted ? candidate.utf8.elementsEqual(word.utf8) : candidate.utf8.starts(with: word.utf8)
                }
            }
        }
    }

    enum DateFilter: Equatable, Sendable {
        case during(Range<Date>)
        case before(Date)
        case startingAt(Date)
        case since(Date, through: Date)

        func contains(_ date: Date) -> Bool {
            switch self {
            case .during(let range): range.contains(date)
            case .before(let end): date < end
            case .startingAt(let start): date >= start
            case .since(let start, let now): start <= date && date <= now
            }
        }
    }

    private enum RangeWord: String { case before, after, since }

    let terms: [Term]
    let apps: [String]
    let tags: [String]
    let dates: [DateFilter]

    init(_ raw: String, now: Date = .now, calendar: Calendar = .current) {
        let parsed = Self.parse(raw, now: now, calendar: calendar)
        terms = parsed.terms.compactMap { term in
            guard term.text.contains(where: { $0.isLetter || $0.isNumber }) else { return nil }
            let words = CaptureSearchTokenizer.shared.words(in: term.text)
            return words.isEmpty ? nil : Term(words: words, quoted: term.quoted)
        }
        apps = (parsed.operators["app"] ?? []).map(Self.fold)
        tags = (parsed.operators["tag"] ?? []).map(Self.fold)
        dates = parsed.dates
    }

    var isEmpty: Bool { terms.isEmpty && apps.isEmpty && tags.isEmpty && dates.isEmpty }

    static func fold(_ text: String) -> String {
        text.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive],
                     locale: Locale(identifier: "en_US_POSIX"))
    }

    private static let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.date.rawValue)
    private static let dateConnectors: Set<String> = ["on", "from", "since", "before", "after", "last", "this", "next"]
    private static let relativePeriods = try! NSRegularExpression(pattern: #"(?i)\b(last week|this week|past week|last month)\b"#)

    private static let isoDay = try! NSRegularExpression(pattern: #"(?<!\S)\d{4}-\d{2}-\d{2}(?=$|[\s.,;!?])"#)

    private static let weekdayAbbreviations: [String: String] = {
        let calendar = Calendar.current
        var names: [String: String] = [:]
        for (short, full) in zip(calendar.shortWeekdaySymbols, calendar.weekdaySymbols) {
            let shortName = short.lowercased().trimmingCharacters(in: .punctuationCharacters)
            if shortName != full.lowercased() { names[shortName] = full }
            switch full.lowercased() {
            case "tuesday": names["tues"] = full
            case "wednesday": names["weds"] = full
            case "thursday": names["thur"] = full; names["thurs"] = full
            default: break
            }
        }
        return names
    }()

    private static func detectedInterval(for words: String, date: Date, duration: TimeInterval, now: Date, calendar: Calendar) -> DateInterval? {
        if weekdayAbbreviations[words.trimmingCharacters(in: .punctuationCharacters)] != nil { return nil }
        // A bare clock time searches every capture's displayed time, across days.
        if words.range(of: #"^\d{1,2}:\d{2}$"#, options: .regularExpression) != nil { return nil }
        let hasTime = words.range(of: #"\d:\d|[ap]\.?m\.?\b|\bat \d"#, options: .regularExpression) != nil
        let today = calendar.startOfDay(for: now)
        let parts = Set(words.split { !$0.isLetter }.map(String.init))
        let qualifiers: Set<String> = ["on", "from", "last", "next", "this", "at", "am", "pm"]
        let weekdayNames = parts.subtracting(qualifiers)
        // NSDataDetector uses the system locale even when the caller supplies a frozen calendar.
        let namesCalendar = Calendar.current
        let weekday = zip(namesCalendar.weekdaySymbols, namesCalendar.shortWeekdaySymbols).enumerated().first { _, names in
            let spellings = [names.0, names.1].map { $0.lowercased().trimmingCharacters(in: .punctuationCharacters) }
            return weekdayNames.count == 1 && spellings.contains(where: weekdayNames.contains)
        }.map { $0.offset + 1 }
        var day = date
        if let relative = ["yesterday": -1, "today": 0, "tomorrow": 1].first(where: { parts.contains($0.key) }) {
            day = calendar.date(byAdding: .day, value: relative.value, to: today) ?? date
        } else if hasTime && words.range(of: #"^\d{1,2}(:\d{2})?\s*[ap]m$"#, options: .regularExpression) != nil {
            day = today
        } else if let weekday {
            let previous = (calendar.component(.weekday, from: today) - weekday + 7) % 7
            var offset = -previous
            if parts.contains("next") { offset += 7 }
            if previous == 0 && parts.contains("last") { offset = -7 }
            day = calendar.date(byAdding: .day, value: offset, to: today) ?? date
        } else if words.range(of: #"\b\d{4}\b|\d+[/.-]\d+[/.-]\d+"#, options: .regularExpression) == nil {
            var monthDay = calendar.dateComponents([.month, .day], from: date)
            // The detector normalizes a leap day to March 1 when the real clock is in a non-leap year.
            if monthDay.month == 3 && monthDay.day == 1 && words.range(of: #"\b29\b"#, options: .regularExpression) != nil {
                monthDay.month = 2
                monthDay.day = 29
            }
            guard let tomorrow = calendar.date(byAdding: .day, value: 1, to: today),
                  let latest = calendar.nextDate(after: tomorrow, matching: monthDay, matchingPolicy: .strict, direction: .backward) else { return nil }
            day = latest
        }
        if hasTime {
            let clock = calendar.dateComponents([.hour, .minute], from: date)
            day = calendar.date(bySettingHour: clock.hour ?? 0, minute: clock.minute ?? 0, second: 0, of: day) ?? day
            return duration > 0 ? DateInterval(start: day, duration: duration) : calendar.dateInterval(of: .hour, for: day)
        }
        // The detector's end is the last named day, and "from Nov 15" can carry a nominal one-hour duration.
        let extraDays = calendar.dateComponents([.day], from: calendar.startOfDay(for: date),
                                                to: calendar.startOfDay(for: date.addingTimeInterval(duration))).day ?? 0
        let start = calendar.startOfDay(for: day)
        return calendar.date(byAdding: .day, value: extraDays + 1, to: start).map { DateInterval(start: start, end: $0) }
    }

    private static func extractDates(from words: [Substring], now: Date, calendar: Calendar) -> (words: [String], dates: [DateFilter]) {
        guard let first = words.first else { return ([], []) }
        var rangeWord = RangeWord(rawValue: first.lowercased())
        // Feeding “before Friday” to NSDataDetector changes both the date and its duration.
        let text = (rangeWord == nil ? words[...] : words.dropFirst()).joined(separator: " ")
        var dates: [DateFilter] = [], phrases: [String] = []
        let range = NSRange(text.startIndex..., in: text)
        var hits: [(NSRange, DateInterval)] = []
        for match in relativePeriods.matches(in: text, range: range) {
            guard let span = Range(match.range, in: text) else { continue }
            let phrase = text[span].lowercased()
            let unit: Calendar.Component = phrase == "last month" ? .month : .weekOfYear
            if phrase == "past week", let start = calendar.date(byAdding: .day, value: -7, to: now) {
                hits.append((match.range, DateInterval(start: start, end: now)))
            } else if let anchor = calendar.date(byAdding: unit, value: phrase == "this week" ? 0 : -1, to: now),
                      let interval = calendar.dateInterval(of: unit, for: anchor) {
                hits.append((match.range, interval))
            }
        }
        var detected = detector?.matches(in: text, range: range) ?? []
        // In surrounding prose the detector can miss an ISO day it recognizes in isolation.
        for iso in isoDay.matches(in: text, range: range) where !detected.contains(where: { NSIntersectionRange($0.range, iso.range).length > 0 }) {
            detected += detector?.matches(in: text, range: iso.range) ?? []
        }
        for match in detected {
            guard let span = Range(match.range, in: text), let date = match.date,
                  span.lowerBound == text.startIndex || text[text.index(before: span.lowerBound)].isWhitespace,
                  span.upperBound == text.endIndex || text[span.upperBound].isWhitespace || ".,;!?".contains(text[span.upperBound]),
                  !hits.contains(where: { NSIntersectionRange($0.0, match.range).length > 0 }) else { continue }
            if let interval = detectedInterval(for: text[span].lowercased(), date: date, duration: match.duration, now: now, calendar: calendar) {
                hits.append((match.range, interval))
            }
        }

        let remaining = NSMutableString(string: text)
        for (range, interval) in hits.sorted(by: { $0.0.location > $1.0.location }) {
            let removal = includingDateConnector(range, in: text)
            switch removal.location == 0 ? rangeWord : nil {
            case .before: dates.append(.before(interval.start))
            case .after: dates.append(.startingAt(interval.end))
            case .since: dates.append(.since(interval.start, through: now))
            case nil: dates.append(.during(interval.start..<interval.end))
            }
            if removal.location == 0 { rangeWord = nil }
            remaining.replaceCharacters(in: removal, with: " ")
        }
        if rangeWord != nil { phrases.append(String(first)) }
        for token in (remaining as String).split(whereSeparator: \.isWhitespace) {
            var word = token
            if word.contains(where: \.isLetter) {
                while let last = word.last, ".,;:!?".contains(last) { word = word.dropLast() }
            }
            if !word.isEmpty && word.contains(where: { !".,;:!?".contains($0) }) { phrases.append(String(word)) }
        }
        return (phrases, dates)
    }

    private static func includingDateConnector(_ range: NSRange, in text: String) -> NSRange {
        guard let span = Range(range, in: text) else { return range }
        let prefix = text[..<span.lowerBound]
        guard prefix.last == " " else { return range }
        let beforeSpace = prefix.dropLast()
        let start = beforeSpace.lastIndex(of: " ").map { text.index(after: $0) } ?? text.startIndex
        guard dateConnectors.contains(beforeSpace[start...].lowercased()) else { return range }
        return NSRange(start..<span.upperBound, in: text)
    }

    static func parse(_ raw: String, now: Date = .now, calendar: Calendar = .current)
        -> (terms: [(text: String, quoted: Bool)], operators: [String: [String]], dates: [DateFilter]) {
        var terms: [(text: String, quoted: Bool)] = [], operators: [String: [String]] = [:], dates: [DateFilter] = []
        var plain: [Substring] = []
        func flush() {
            let parsed = extractDates(from: plain, now: now, calendar: calendar)
            plain.removeAll(keepingCapacity: true)
            dates.append(contentsOf: parsed.dates)
            terms.append(contentsOf: parsed.words.map { ($0, false) })
        }
        var rest = raw[...]
        while !rest.isEmpty {
            if rest.first!.isWhitespace { rest = rest.dropFirst(); continue }
            let op = ["app:", "tag:"].first { rest.prefix($0.count).lowercased() == $0 }
            if let op {
                flush()
                rest = rest.dropFirst(op.count)
                if rest.first == " " { rest = rest.dropFirst() }
            }
            let quoted = rest.first == "\""
            if quoted { flush(); rest = rest.dropFirst() }
            let value = rest.prefix { quoted ? $0 != "\"" : !$0.isWhitespace }
            rest = rest.dropFirst(value.count)
            if quoted && !rest.isEmpty { rest = rest.dropFirst() }
            guard !value.isEmpty else { continue }
            if let op { operators[String(op.dropLast()), default: []].append(String(value)) }
            else if quoted { terms.append((String(value), true)) }
            else if RangeWord(rawValue: value.lowercased()) != nil {
                flush()
                plain.append(value)
            } else if let qualifier = plain.last?.lowercased(), dateConnectors.contains(qualifier),
                    let name = weekdayAbbreviations[value.prefix(while: \.isLetter).lowercased()],
                    value.drop(while: \.isLetter).allSatisfy({ ".,;!?".contains($0) }) {
                // The detector misses “this mon” unless the weekday is spelled out.
                plain.append((name + value.drop(while: \.isLetter))[...])
            } else { plain.append(value) }
        }
        flush()
        return (terms, operators, dates)
    }

    func matchesMetadata(source: CaptureSource?, tags values: [String], createdAt: Date?) -> Bool {
        apps.allSatisfy { source?.matchesApp($0) == true }
            && tags.allSatisfy { tag in values.contains { Self.fold($0) == tag } }
            && (createdAt.map { date in dates.allSatisfy { $0.contains(date) } } ?? true)
    }

    func matches(fields: @autoclosure () -> [String], foldedText: String? = nil, source: CaptureSource? = nil,
                 tags: [String] = [], createdAt: Date? = nil) -> Bool {
        guard matchesMetadata(source: source, tags: tags, createdAt: createdAt) else { return false }
        guard !terms.isEmpty else { return true }
        let words = (fields() + [foldedText].compactMap { $0 }).map(CaptureSearchTokenizer.shared.words(in:))
        return terms.allSatisfy { term in words.contains(where: term.matches) }
    }
    /// Paragraphs that contain a phrase first, each group in its own order.
    func ordered(_ paragraphs: [String]) -> [String] {
        guard !terms.isEmpty else { return paragraphs }
        let hits = paragraphs.map { paragraph in
            let words = CaptureSearchTokenizer.shared.words(in: paragraph)
            return terms.contains { $0.matches(words) }
        }
        return zip(paragraphs, hits).filter(\.1).map(\.0) + zip(paragraphs, hits).filter { !$0.1 }.map(\.0)
    }
}

/// Turns Vision's lines into readable paragraphs. Vision reports each visual
/// line on its own, row by row, which interleaves columns and breaks prose
/// mid-sentence. A line joins the paragraph whose last line sits directly
/// above it, at the same left edge and text size, so wrapped prose reads as
/// one paragraph and a sidebar stays apart from the content beside it.
/// Stray fragments ("G", a lone line number) are left out.
/// Adapted from upstream Screendrop's CaptureReadableText (CC0).
nonisolated enum CaptureReadableText {
    static func paragraphs(from lines: [CaptureTextLine]) -> [String] {
        var paragraphs: [Paragraph] = []
        for line in lines where isMeaningful(line.text) {
            let isCode = looksLikeCode(line.text)
            if let index = paragraphs.lastIndex(where: { $0.continues(with: line.box, isCode: isCode) }) {
                paragraphs[index].lines.append(line.text)
                paragraphs[index].lastBox = line.box
                paragraphs[index].isCode = paragraphs[index].isCode || isCode
            } else {
                paragraphs.append(Paragraph(lines: [line.text], lastBox: line.box, minX: line.box.minX, isCode: isCode))
            }
        }
        return paragraphs.map { joined($0.lines) }
    }

    private struct Paragraph {
        var lines: [String]
        var lastBox: CGRect
        /// The first line's left edge.
        let minX: CGFloat
        var isCode: Bool

        /// `box` is the next line: directly below the last one, at its text
        /// size, and at its left edge. Code may also indent or outdent.
        func continues(with box: CGRect, isCode lineIsCode: Bool) -> Bool {
            let lineHeight = lastBox.height
            guard lineHeight > 0,
                  abs(box.height - lineHeight) < lineHeight * 0.35,
                  box.minY > lastBox.minY + lineHeight * 0.5,
                  box.minY - lastBox.maxY < lineHeight * 0.9 else { return false }
            if abs(box.minX - lastBox.minX) < 0.015 { return true }
            return (isCode || lineIsCode) && box.minX > minX - 0.015 && box.minX - minX < 0.15
        }
    }

    private static let codeSymbols = ["{", "}", "()", "=>", "->", ";", "//"]
    private static let codeKeywords = ["let ", "var ", "func ", "const ", "return ", "import ", "def "]

    /// A symbol anywhere, or a keyword where a statement starts with code
    /// after it: an assignment or subscript, or a call straight after one
    /// name. "let total = 2" and "def greet(name):" are code; "return the
    /// form (signed)" and "import duties: pay by Friday" aren't.
    private static func looksLikeCode(_ line: String) -> Bool {
        codeSymbols.contains { line.contains($0) }
            || codeKeywords.contains { line.hasPrefix($0) }
                && (line.contains { "=[".contains($0) } || line.range(of: #"^\w+ [A-Za-z_][\w.]*\("#, options: .regularExpression) != nil)
    }

    /// Prose rejoins into flowing text; code keeps its lines.
    private static func joined(_ lines: [String]) -> String {
        guard lines.count > 1 else { return lines.first ?? "" }
        if lines.filter(looksLikeCode).count * 3 >= lines.count { return lines.joined(separator: "\n") }
        return lines.dropFirst().reduce(lines[0]) { text, line in
            text.hasSuffix("-") ? String(text.dropLast()) + line : text + " " + line
        }
    }

    /// At least two letters or digits, and a letter unless it's a longer
    /// run such as a date or an amount.
    private static func isMeaningful(_ text: String) -> Bool {
        let alphanumerics = text.unicodeScalars.filter(CharacterSet.alphanumerics.contains)
        guard alphanumerics.count >= 2 else { return false }
        return alphanumerics.contains(where: CharacterSet.letters.contains) || text.count >= 5
            || text.unicodeScalars.contains { $0.properties.generalCategory == .currencySymbol }
    }
}

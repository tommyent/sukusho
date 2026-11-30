import CoreGraphics
import Foundation
import Testing

struct CaptureSourceSearchTests {
    private let chrome = CaptureSource(bundleIdentifier: "com.google.Chrome", appName: "Google Chrome",
                                       windowTitle: "Invoice 1042 – Stripe")
    private let code = CaptureSource(bundleIdentifier: "com.microsoft.VSCode", appName: "Visual Studio Code", windowTitle: nil)
    private let slack = CaptureSource(bundleIdentifier: "com.tinyspeck.slackmacgap", appName: "Slack", windowTitle: nil)

    // MARK: Parsing

    @Test func operatorsSplitFromWords() {
        #expect(CaptureLibraryQuery.parse("app:chrome").terms.isEmpty)
        #expect(CaptureLibraryQuery.parse("app:chrome").operators == ["app": ["chrome"]])
        let mixed = CaptureLibraryQuery.parse("login bug app:safari  stack trace")
        #expect(mixed.terms.map(\.text) == ["login", "bug", "stack", "trace"])
        #expect(mixed.operators == ["app": ["safari"]])
        // Operator names ignore case; several values all apply.
        #expect(CaptureLibraryQuery.parse("App:Chrome app:google").operators == ["app": ["Chrome", "google"]])
    }

    @Test func oneSpaceAfterTheColonIsFine() {
        #expect(CaptureLibraryQuery.parse("app: chrome").operators == ["app": ["chrome"]])
        #expect(CaptureLibraryQuery.parse("app: chrome").terms.isEmpty)
        let quoted = CaptureLibraryQuery.parse(#"bug app: "visual studio""#)
        #expect(quoted.terms.map(\.text) == ["bug"] && quoted.operators == ["app": ["visual studio"]])
        #expect(CaptureLibraryQuery("app: chrome").matches(fields: ["Chrome tips"], foldedText: nil, source: nil) == false)
        // Still half-typed: no value yet, so nothing narrows.
        #expect(CaptureLibraryQuery("report app: ").isEmpty == false)
        #expect(CaptureLibraryQuery.parse("report app: ").operators.isEmpty)
    }

    @Test func quotedValuesKeepTheirSpaces() {
        let parsed = CaptureLibraryQuery.parse(#"app:"visual studio" error"#)
        #expect(parsed.operators == ["app": ["visual studio"]])
        #expect(parsed.terms.map(\.text) == ["error"])
        // An unclosed quote runs to the end, as it does while typing.
        #expect(CaptureLibraryQuery.parse(#"app:"visual stu"#).operators == ["app": ["visual stu"]])
    }

    @Test func unknownOperatorsAndColonsStayWords() {
        #expect(CaptureLibraryQuery.parse("tag:work").operators == ["tag": ["work"]])
        #expect(CaptureLibraryQuery.parse("https://example.com/app:chrome").terms.map(\.text) == ["https://example.com/app:chrome"])
        #expect(CaptureLibraryQuery.parse("12:30 meeting").terms.map(\.text) == ["12:30", "meeting"])
        #expect(CaptureLibraryQuery.parse("snapp:chrome").terms.map(\.text) == ["snapp:chrome"])
        // Half-typed operators narrow nothing yet.
        let empty = CaptureLibraryQuery.parse("report app:")
        #expect(empty.terms.map(\.text) == ["report"] && empty.operators.isEmpty)
        #expect(CaptureLibraryQuery("app:").isEmpty)
        // Repeated whitespace separates the same words.
        #expect(CaptureLibraryQuery.parse("  two  spaces ").terms.map(\.text) == ["two", "spaces"])
    }

    @Test func tokensDatesAndFilters() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.firstWeekday = 2
        calendar.timeZone = .current
        func day(_ d: Int, _ h: Int = 0, month: Int = 11) -> Date {
            calendar.date(from: DateComponents(year: 2024, month: month, day: d, hour: h))!
        }
        func query(_ raw: String) -> CaptureLibraryQuery { .init(raw, now: day(29, 12), calendar: calendar) }
        #expect(query("Connecticut.").matches(fields: ["Connecticut"]))
        #expect(query("bug login").matches(fields: ["login", "bug"]))
        #expect(query(#""stack trace""#).matches(fields: ["See the stack trace"]))
        #expect(!query(#""stack trace""#).matches(fields: ["trace stack"]))
        #expect(query("tag:work tag:BLUE").matches(fields: [], tags: ["Work", "blue"]))
        #expect(!query("tag:work").matches(fields: ["work"], tags: ["home"]))
        let november = query("app:chrome Nov 15")
        #expect(november.dates == [.during(day(15)..<day(16))])
        #expect(november.matches(fields: ["Safari: Invoice"], source: chrome, createdAt: day(15, 22)))
        #expect(!november.matches(fields: ["Nov 15"], source: chrome, createdAt: day(21)))
        #expect(!november.matches(fields: [], source: slack, createdAt: day(15)))
        #expect(query("Nov 15").matches(fields: [], createdAt: nil))
        #expect(query(#""Nov 15""#).matches(fields: ["note from Nov 15"], createdAt: day(21)))
        #expect(query("last week").dates == [.during(day(18)..<day(25))])
        #expect(query("past week").dates == [.during(day(22, 12)..<day(29, 12))])
        #expect(query("this week").dates == [.during(day(25)..<day(2, month: 12))])
        #expect(query("last month").dates == [.during(day(1, month: 10)..<day(1))])
        #expect(query("yesterday").dates == [.during(day(28)..<day(29))])
        #expect(query("yesterday at 3").dates == [.during(day(28, 15)..<day(28, 16))])
        #expect(query("8:13").matches(fields: ["Nov 15, 8:13 AM"]))
        #expect(query("İstanbul 123").matches(fields: ["İstanbul １２３"]))
    }

    @Test func datesUseTheMostRecentDayAndIncludeTheEndOfWrittenRanges() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .current
        func day(_ year: Int, _ month: Int, _ day: Int) -> Date {
            calendar.date(from: DateComponents(year: year, month: month, day: day))!
        }
        // Tuesday in January, deliberately unrelated to the wall clock.
        let now = day(2027, 1, 5)
        func ranges(_ input: String) -> [CaptureLibraryQuery.DateFilter] {
            CaptureLibraryQuery(input, now: now, calendar: calendar).dates
        }
        #expect(ranges("Nov 15") == [.during(day(2026, 11, 15)..<day(2026, 11, 16))])
        #expect(ranges("12/31") == [.during(day(2026, 12, 31)..<day(2027, 1, 1))])
        #expect(ranges("Feb 29") == [.during(day(2024, 2, 29)..<day(2024, 3, 1))])
        #expect(ranges("Monday") == [.during(day(2027, 1, 4)..<day(2027, 1, 5))])
        #expect(ranges("Tuesday") == [.during(now..<day(2027, 1, 6))])
        #expect(ranges("last Tuesday") == [.during(day(2026, 12, 29)..<day(2026, 12, 30))])
        #expect(ranges("next Tuesday") == [.during(day(2027, 1, 12)..<day(2027, 1, 13))])
        #expect(ranges("report from Nov 15") == [.during(day(2026, 11, 15)..<day(2026, 11, 16))])
        #expect(ranges("Nov 15-17") == [.during(day(2026, 11, 15)..<day(2026, 11, 18))])
        #expect(ranges("invoice 2024-11-15") == [.during(day(2024, 11, 15)..<day(2024, 11, 16))])
    }

    @Test func shortWeekdaysNeedAQualifierToFilterByDate() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .gmt
        func day(_ number: Int) -> Date {
            calendar.date(from: DateComponents(year: 2027, month: 1, day: number))!
        }
        func query(_ raw: String) -> CaptureLibraryQuery { .init(raw, now: day(8), calendar: calendar) } // Friday
        for word in ["sun", "mon", "tue", "wed", "thu", "fri", "sat", "thurs"] {
            let bare = query(word)
            #expect(bare.dates.isEmpty)
            #expect(bare.terms.map(\.words) == [[word]])
        }
        #expect(query("fri").matches(fields: ["Fridge"], createdAt: day(5)))
        for (input, date) in [("last fri", 1), ("on thu", 7), ("this mon", 4), ("Friday", 8)] {
            let filtered = query(input)
            #expect(filtered.dates == [.during(day(date)..<day(date + 1))])
            #expect(filtered.terms.isEmpty)
        }
        let mixed = query("receipt on Thu.")
        #expect(mixed.matches(fields: ["Receipt"], createdAt: day(7)))
        #expect(!mixed.matches(fields: ["Receipt"], createdAt: day(8)))
    }

    @Test func connectorsBelongToTheDateTheyIntroduce() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .gmt
        func day(_ number: Int) -> Date {
            calendar.date(from: DateComponents(year: 2027, month: 1, day: number))!
        }
        func query(_ raw: String) -> CaptureLibraryQuery { .init(raw, now: day(8), calendar: calendar) }

        let notes = query("notes on thursday")
        #expect(notes.terms.map(\.words) == [["notes"]])
        #expect(notes.dates == [.during(day(7)..<day(8))])
        #expect(notes.matches(fields: ["Notes"], createdAt: day(7)))
        let from = query("from fri")
        #expect(from.terms.isEmpty && from.dates == [.during(day(8)..<day(9))])

        for connector in ["ON", "from", "since", "before", "after", "last", "this", "next"] {
            let qualified = query("notes \(connector) thursday")
            #expect(qualified.terms.map(\.words) == [["notes"]] && qualified.dates.count == 1)
        }
        #expect(query("notes from last week").terms.map(\.words) == [["notes"]])
        #expect(query("notes on call").terms.map(\.words) == [["notes"], ["on"], ["call"]])
        #expect(query("notes on 8:13").terms.contains { $0.words == ["on"] })
        let quoted = query(#""on thursday""#)
        #expect(quoted.dates.isEmpty)
        #expect(quoted.terms == [.init(words: ["on", "thursday"], quoted: true)])
    }

    // MARK: Filtering

    @Test func onlyWordSearchesNeedTheDisplayFields() {
        var reads = 0
        func fields() -> [String] { reads += 1; return ["invoice", "total"] }
        func matches(_ raw: String) -> Bool {
            CaptureLibraryQuery(raw).matches(fields: fields(), foldedText: nil, source: chrome)
        }
        for raw in ["", "app:", "app:chrome"] {
            #expect(matches(raw))
        }
        #expect(!matches("app:safari total"))
        #expect(reads == 0)
        #expect(matches("invoice app:chrome total"))
        #expect(reads == 1)
    }

    @Test func appMatchesNameOrBundleLastPart() {
        #expect(CaptureLibraryQuery("app:chrome").matches(fields: [], foldedText: nil, source: chrome))
        #expect(CaptureLibraryQuery("app:CHROME").matches(fields: [], foldedText: nil, source: chrome))
        #expect(!CaptureLibraryQuery("app:safari").matches(fields: [], foldedText: nil, source: chrome))
        #expect(CaptureLibraryQuery(#"app:"visual studio""#).matches(fields: [], foldedText: nil, source: code))
        #expect(CaptureLibraryQuery("app:vscode").matches(fields: [], foldedText: nil, source: code))
        #expect(CaptureLibraryQuery("app:slackmac").matches(fields: [], foldedText: nil, source: slack))
        // Only the bundle ID's last part counts, not its vendor.
        #expect(!CaptureLibraryQuery("app:tinyspeck").matches(fields: [], foldedText: nil, source: slack))
        // Captures with no known source never match an app.
        #expect(!CaptureLibraryQuery("app:chrome").matches(fields: ["Google Chrome screenshot"], foldedText: nil, source: nil))
    }

    @Test func appCombinesWithWordsAndOtherApps() {
        let text = CaptureLibraryQuery.fold("Payment received")
        #expect(CaptureLibraryQuery("app:chrome payment").matches(fields: [], foldedText: text, source: chrome))
        #expect(!CaptureLibraryQuery("app:chrome refund").matches(fields: [], foldedText: text, source: chrome))
        #expect(!CaptureLibraryQuery("app:slack payment").matches(fields: [], foldedText: text, source: chrome))
        #expect(CaptureLibraryQuery("app:google app:chrome").matches(fields: [], foldedText: nil, source: chrome))
        #expect(!CaptureLibraryQuery("app:chrome app:safari").matches(fields: [], foldedText: nil, source: chrome))
        // Plain words match the app name and window title, which the Library passes as fields.
        let fields = ["Oct 23", chrome.appName, chrome.windowTitle!]
        #expect(CaptureLibraryQuery("stripe").matches(fields: fields, foldedText: nil, source: chrome))
        #expect(CaptureLibraryQuery("google chrome").matches(fields: fields, foldedText: nil, source: chrome))
    }

    @Test func matchingParagraphsComeFirstForEveryPhrase() {
        let query = CaptureLibraryQuery("refund app:chrome total")
        #expect(query.ordered(["Header", "Total due", "Refund issued"]) == ["Total due", "Refund issued", "Header"])
        #expect(CaptureLibraryQuery("app:chrome").ordered(["b", "a"]) == ["b", "a"])
    }

    // MARK: Which window a capture shows

    @Test func anAreaIsTheWindowUnderItNotTheFrontmostApp() {
        // Front to back: Chrome (frontmost) on the left half, Terminal on the right, Notes behind both.
        let chromeWindow = CaptureSourceProbe.Window(pid: 1, ownerName: "Google Chrome", title: "Docs", bounds: CGRect(x: 0, y: 25, width: 800, height: 875))
        let terminal = CaptureSourceProbe.Window(pid: 2, ownerName: "Terminal", title: "zsh", bounds: CGRect(x: 800, y: 25, width: 800, height: 875))
        let notes = CaptureSourceProbe.Window(pid: 3, ownerName: "Notes", title: nil, bounds: CGRect(x: 100, y: 100, width: 1200, height: 600))
        let windows = [chromeWindow, terminal, notes]
        func covering(_ covered: CaptureSourceProbe.Covered, frontmost: pid_t? = 1) -> String? {
            CaptureSourceProbe.window(covering: covered, in: windows, frontmostPID: frontmost)?.ownerName
        }
        // The review's case: an area of Terminal while Chrome is frontmost.
        #expect(covering(.area(CGRect(x: 900, y: 200, width: 400, height: 300))) == "Terminal")
        // Its middle decides when it spans both; else the window it overlaps most.
        #expect(covering(.area(CGRect(x: 600, y: 200, width: 300, height: 300))) == "Google Chrome")
        // Middle over the menu bar strip, above every window: Terminal's share is larger.
        #expect(covering(.area(CGRect(x: 600, y: 0, width: 500, height: 30))) == "Terminal")
        #expect(covering(.area(CGRect(x: 2000, y: 0, width: 100, height: 100))) == nil)
        // A whole display is the frontmost app's, else the top window on it.
        #expect(covering(.display(CGRect(x: 0, y: 0, width: 1600, height: 900))) == "Google Chrome")
        #expect(covering(.display(CGRect(x: 0, y: 0, width: 1600, height: 900)), frontmost: 3) == "Notes")
        #expect(covering(.display(CGRect(x: 0, y: 0, width: 1600, height: 900)), frontmost: nil) == "Google Chrome")
        #expect(covering(.display(CGRect(x: 1700, y: 0, width: 1920, height: 1080))) == nil)
        // A point is the top window under it.
        #expect(covering(.point(CGPoint(x: 1000, y: 400))) == "Terminal")
    }

    @Test func anAreaDrawnPastAWindowsEdgeIsStillThatWindow() {
        // The 2026-10-24 4:58 capture: Vitals frontmost over a full-screen Rex,
        // and an area whose right edge ran 2 pt past Vitals onto Rex.
        let vitals = CaptureSourceProbe.Window(pid: 1, ownerName: "Vitals", title: "Vitals", bounds: CGRect(x: 57, y: 34, width: 1399, height: 1023))
        let rex = CaptureSourceProbe.Window(pid: 2, ownerName: "Rex Beta", title: "sukusho-lead", bounds: CGRect(x: 0, y: 34, width: 1710, height: 1073))
        let area = CGRect(x: 16, y: 0, width: 1442, height: 912)
        #expect(CaptureSourceProbe.window(covering: .area(area), in: [vitals, rex], frontmostPID: 1)?.ownerName == "Vitals")
        // The drag's end corner, which the pointer track fell back to, is on Rex.
        #expect(CaptureSourceProbe.window(covering: .point(CGPoint(x: area.maxX, y: area.maxY)), in: [vitals, rex], frontmostPID: 1)?.ownerName == "Rex Beta")
    }

    @Test func thisAppsWindowsAreNamedForWhatTheyShow() {
        func name(_ identifier: String?, autosave: String = "") -> String? {
            CaptureSourceProbe.ownWindowName(identifier: identifier, autosaveName: autosave)
        }
        #expect(name("CAPTURE_LIBRARY") == "Library")
        #expect(name("CAPTURE_LIBRARY-AppWindow-1") == "Library")
        #expect(name("ANNOTATION_EDITOR-AppWindow-3") == "Editor")
        #expect(name("VIDEO_EDITOR-AppWindow-1") == "Studio")
        #expect(name(nil, autosave: "SettingsWindow") == "Settings")
        // Any other window keeps its title.
        #expect(name("CAPTURE_LIBRARY_OLD") == nil)
        #expect(name("com_apple_SwiftUI_Settings_window") == nil)
        #expect(name(nil) == nil)
    }

    @Test func screencaptureRecordsTheAreaOnItsFile() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("capture-rect-\(UUID().uuidString).png")
        try Data().write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        #expect(CaptureSourceProbe.capturedRect(of: url) == nil)

        func setRect(_ value: Any) throws {
            let data = try PropertyListSerialization.data(fromPropertyList: value, format: .binary, options: 0)
            let result = data.withUnsafeBytes {
                setxattr(url.path, "com.apple.metadata:kMDItemScreenCaptureGlobalRect", $0.baseAddress, data.count, 0, 0)
            }
            try #require(result == 0)
        }
        // As screencapture writes it: x, y, width, height in global points.
        try setRect([16, 0, 1442, 912])
        #expect(CaptureSourceProbe.capturedRect(of: url) == CGRect(x: 16, y: 0, width: 1442, height: 912))
        try setRect([0.5, 3, 1710, 573.5])
        #expect(CaptureSourceProbe.capturedRect(of: url) == CGRect(x: 0.5, y: 3, width: 1710, height: 573.5))
        // Anything else falls back to the pointer track.
        try setRect([16, 0, 1442])
        #expect(CaptureSourceProbe.capturedRect(of: url) == nil)
        try setRect([16, 0, 0, 912])
        #expect(CaptureSourceProbe.capturedRect(of: url) == nil)
        try setRect("selection")
        #expect(CaptureSourceProbe.capturedRect(of: url) == nil)
        #expect(CaptureSourceProbe.capturedRect(of: url.appendingPathExtension("missing")) == nil)
    }

    // MARK: Stored data

    @Test func projectsWithoutASourceStillDecode() throws {
        let old = Data(#"{"version":1,"displayName":"Demo","tags":["client"]}"#.utf8)
        let decoded = try JSONDecoder().decode(RecordingProjectMetadata.self, from: old)
        #expect(decoded.displayName == "Demo" && decoded.tags == ["client"] && decoded.source == nil)

        var metadata = RecordingProjectMetadata(displayName: "Demo")
        metadata.source = code
        let roundTrip = try JSONDecoder().decode(RecordingProjectMetadata.self, from: JSONEncoder().encode(metadata))
        #expect(roundTrip.source == code)
        // A source without a window title or bundle ID decodes too.
        let bare = Data(#"{"source":{"appName":"Preview"}}"#.utf8)
        #expect(try JSONDecoder().decode(RecordingProjectMetadata.self, from: bare).source
            == CaptureSource(bundleIdentifier: nil, appName: "Preview", windowTitle: nil))
    }
}

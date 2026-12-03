import Foundation
import Testing

struct CaptureInsightTests {
    private let insight = CaptureInsight(title: "Stripe payout settings", keywords: ["stripe", "payouts", "Bank Account"],
                                         category: "Settings")

    // MARK: Titles

    @Test func theUsersNameBeatsTheModelsTitleWhichBeatsTheDate() {
        let date = "Oct 23, 9:41 AM"
        #expect(CaptureInsightRules.title(customName: "Q3 payouts", modelTitle: "Stripe payout settings", dateTitle: date) == "Q3 payouts")
        #expect(CaptureInsightRules.title(customName: nil, modelTitle: "Stripe payout settings", dateTitle: date) == "Stripe payout settings")
        // Clearing a rename brings back the model's title, else the date.
        #expect(CaptureInsightRules.title(customName: nil, modelTitle: nil, dateTitle: date) == date)
    }

    /// Without a model's title (macOS 26), the app and window come before the date (Fable #2).
    @Test func theAppAndWindowComeBeforeTheDate() {
        let date = "Nov 16, 11:05 PM"
        let source = CaptureInsightRules.sourceTitle(appName: "Safari", windowTitle: "Screenshot - Wikipedia")
        #expect(source == "Safari: Screenshot - Wikipedia")
        #expect(CaptureInsightRules.title(customName: nil, modelTitle: nil, sourceTitle: source, dateTitle: date) == "Safari: Screenshot - Wikipedia")
        #expect(CaptureInsightRules.title(customName: nil, modelTitle: "Wikipedia article", sourceTitle: source, dateTitle: date) == "Wikipedia article")
        // No window title: the date says more than the app alone. A window named as its app isn't said twice.
        #expect(CaptureInsightRules.sourceTitle(appName: "Finder", windowTitle: nil) == nil)
        #expect(CaptureInsightRules.sourceTitle(appName: "Finder", windowTitle: "  ") == nil)
        #expect(CaptureInsightRules.sourceTitle(appName: "Notes", windowTitle: "Notes") == "Notes")
    }

    /// A multi-selection lists its names, not "N captures selected": all up to five, else four and "and N more" (sd-b8gx).
    @Test func aSelectionListsItsNamesThenHowManyMore() {
        let names = (1...8).map { "Capture \($0)" }
        #expect(CaptureInsightRules.selectionNames(Array(names.prefix(2))) == ["Capture 1", "Capture 2"])
        #expect(CaptureInsightRules.selectionNames(Array(names.prefix(5))) == Array(names.prefix(5)), "five fit; no 'and 1 more'")
        #expect(CaptureInsightRules.selectionNames(Array(names.prefix(6))) == ["Capture 1", "Capture 2", "Capture 3", "Capture 4", "and 2 more"])
        #expect(CaptureInsightRules.selectionNames(names) == ["Capture 1", "Capture 2", "Capture 3", "Capture 4", "and 4 more"])
    }

    @Test func modelTitlesAreTwoToSixPlainWords() {
        #expect(CaptureInsightRules.cleanTitle("  \"Swift build error in Xcode.\" ") == "Swift build error in Xcode")
        #expect(CaptureInsightRules.cleanTitle("Invoice  1042 (Stripe)") == "Invoice 1042 (Stripe)")
        #expect(CaptureInsightRules.cleanTitle("release planning") == "Release planning")
        #expect(CaptureInsightRules.cleanTitle("iPhone setup") == "iPhone setup")
        #expect(CaptureInsightRules.cleanTitle("Invoice") == nil)
        #expect(CaptureInsightRules.cleanTitle("A very long title that goes on and on") == nil)
        #expect(CaptureInsightRules.cleanTitle("") == nil)
    }

    @Test func overlongTitlesLoseTheirTrailingPhrase() {
        #expect(CaptureInsightRules.cleanTitle("Sharpening a chef's knife with a whetstone") == "Sharpening a chef's knife")
        #expect(CaptureInsightRules.cleanTitle("Fix race in upload retry queue by mkuznets · Pull Request #482 · acme/uploader")
                == "Fix race in upload retry queue")
        // A heading read together with the text under it: cut where that text starts.
        #expect(CaptureInsightRules.cleanTitle("Quarterly roadmap review Q4 goals: ship Library search, model titles and tag suggestions")
                == "Quarterly roadmap review")
        #expect(CaptureInsightRules.cleanTitle("Product roadmap 2027 Launch timeline and pricing tiers") == "Product roadmap 2027")
        // Title Case and all caps have no such seam: not cut to two words, so the date shows.
        #expect(CaptureInsightRules.cleanTitle("Quarterly Product Roadmap Launch Timeline And Pricing") == nil)
        #expect(CaptureInsightRules.cleanTitle("Fix The Upload Retry Queue Before The Release") == nil)
        #expect(CaptureInsightRules.cleanTitle("THIS IS A VERY LONG TITLE INDEED HERE") == nil)
        // A connecting word still cuts them.
        #expect(CaptureInsightRules.cleanTitle("How To Sharpen A Chef's Knife With A Whetstone") == "How To Sharpen A Chef's Knife")
        // No connecting or capitalized word where a 2–6 word title would remain: dropped, the date shows.
        #expect(CaptureInsightRules.cleanTitle("Notes about the quarterly offsite agenda and travel") == nil)
        #expect(CaptureInsightRules.cleanTitle("Six words stay exactly as they are") == nil)
        #expect(CaptureInsightRules.cleanTitle("Six words stay as they are") == "Six words stay as they are")
    }

    @Test func aLoneWordGetsWhatItBelongsTo() {
        #expect(CaptureInsightRules.cleanTitle("Payouts", windowTitle: "Payouts – Stripe Dashboard", appName: "Google Chrome")
                == "Payouts · Stripe Dashboard")
        // The window title is just the word: the app instead.
        #expect(CaptureInsightRules.cleanTitle("Battery", windowTitle: "Battery", appName: "System Settings") == "Battery · System Settings")
        #expect(CaptureInsightRules.cleanTitle("battery", windowTitle: nil, appName: "System Settings") == "Battery · System Settings")
        // A long window title part is skipped for the app; nothing to add leaves no title.
        #expect(CaptureInsightRules.cleanTitle("Inbox", windowTitle: "Inbox (1,204 messages, 36 unread) and more", appName: "Mail") == "Inbox · Mail")
        #expect(CaptureInsightRules.cleanTitle("Inbox", windowTitle: nil, appName: nil) == nil)
        #expect(CaptureInsightRules.cleanTitle("Mail", windowTitle: "Mail", appName: "Mail") == nil)
    }

    @Test func lowercasedNamesTakeTheCapturesSpelling() {
        let lines = ["From: TAP Air Portugal", "Subject: Your flight itinerary to Lisbon", "Payouts – Stripe Dashboard",
                     "Payout schedule: Automatic", "error: cannot find 'x' in scope"]
        #expect(CaptureInsightRules.spelling(of: "tap air portugal", in: lines) == "TAP Air Portugal")
        #expect(CaptureInsightRules.spelling(of: "lisbon", in: lines) == "Lisbon")
        #expect(CaptureInsightRules.spelling(of: "stripe", in: lines) == "Stripe")
        // Capitalized only where a line starts, or not at all: the model's case stands.
        #expect(CaptureInsightRules.spelling(of: "payouts", in: lines) == "payouts")
        #expect(CaptureInsightRules.spelling(of: "schedule", in: lines) == "schedule")
        #expect(CaptureInsightRules.spelling(of: "error", in: lines) == "error")
        // Whole words only: "ai" isn't the start of "Air".
        #expect(CaptureInsightRules.spelling(of: "ai", in: lines) == "ai")
        // A spelling the model chose itself is kept.
        #expect(CaptureInsightRules.spelling(of: "Lisboa", in: lines) == "Lisboa")
        #expect(CaptureInsightRules.spelling(of: "boston", in: []) == "boston")
    }

    // MARK: Suggestions

    @Test func suggestionsSkipTagsTheCaptureHasAndUseTheLibrarysSpelling() {
        let suggested = CaptureInsightRules.suggestions(
            appName: "Google Chrome", insight: insight, tags: ["Payouts"], libraryTags: ["Payouts", "STRIPE", "settings"], dismissed: [])
        // "payouts" is on the capture already as "Payouts"; "stripe" and "Settings" take the Library's spelling.
        #expect(suggested == ["Google Chrome", "settings", "STRIPE", "Bank Account"])
    }

    @Test func dismissedSuggestionsStayGone() {
        let dismissed = ["google chrome", "stripe"].map(CaptureInsightRules.fold)
        let suggested = CaptureInsightRules.suggestions(appName: "Google Chrome", insight: insight, tags: [], libraryTags: [],
                                                        dismissed: dismissed)
        #expect(suggested == ["Settings", "payouts", "Bank Account"])
        #expect(CaptureInsightRules.fold("  Stripe ") == "stripe")
    }

    @Test func theAppNameNeedsNoModel() {
        #expect(CaptureInsightRules.suggestions(appName: "Xcode", insight: nil, tags: [], libraryTags: [], dismissed: []) == ["Xcode"])
        #expect(CaptureInsightRules.suggestions(appName: "Xcode", insight: nil, tags: ["xcode"], libraryTags: [], dismissed: []).isEmpty)
        #expect(CaptureInsightRules.suggestions(appName: nil, insight: nil, tags: [], libraryTags: [], dismissed: []).isEmpty)
    }

    @Test func suggestionsOfferEachTagOnceAndAtMostFiveKeywords() {
        let many = CaptureInsight(title: nil, keywords: ["xcode", "swift", "build", "error", "linker", "ld", "arm64"], category: "Error")
        let suggested = CaptureInsightRules.suggestions(appName: "Xcode", insight: many, tags: [], libraryTags: [], dismissed: [])
        // The app and the category first; "xcode" and "error" repeat them; only the first five keywords count.
        #expect(suggested == ["Xcode", "Error", "swift", "build", "linker"])
    }

    // MARK: Availability gate

    @Test func storedOutputOutlivesTheModelButNotTheSwitch() {
        let entry = CaptureTextEntry(id: "a", fingerprint: "a:1", paragraphs: ["Payouts"], insight: insight)
        // A fake provider says the model is gone (removed to free disk space):
        // nothing new runs, and what was stored still shows while the switch is on.
        #expect(!CaptureInsightRules.runs(modelAvailable: false, enabled: true, readsText: true))
        #expect(CaptureInsightRules.visible(entry.insight, enabled: true) == insight)
        #expect(CaptureInsightRules.suggestions(appName: "Safari", insight: insight, tags: [], libraryTags: [], dismissed: [])
                == ["Safari", "Settings", "stripe", "payouts", "Bank Account"])
        // The switch off hides it, model or not, and keeps it.
        #expect(CaptureInsightRules.visible(entry.insight, enabled: false) == nil)
        #expect(CaptureInsightRules.suggestions(appName: "Safari", insight: nil, tags: [], libraryTags: [], dismissed: []) == ["Safari"])
        #expect(entry.insight == insight)
        // It runs only with the model there, the switch on and text being read.
        #expect(CaptureInsightRules.runs(modelAvailable: true, enabled: true, readsText: true))
        #expect(!CaptureInsightRules.runs(modelAvailable: true, enabled: false, readsText: true))
        #expect(!CaptureInsightRules.runs(modelAvailable: true, enabled: true, readsText: false))
        // A refusal never shows.
        #expect(CaptureInsightRules.visible(CaptureInsight(declined: true), enabled: true) == nil)
    }

    // MARK: Storage

    @Test func entriesWrittenBeforeInsightsStillDecode() throws {
        let old = #"{"id":"a","version":1,"fingerprint":"/History/a.png:100.0","paragraphs":["Hello"]}"#
        let entry = try JSONDecoder().decode(CaptureTextEntry.self, from: Data(old.utf8))
        #expect(entry.paragraphs == ["Hello"] && entry.insight == nil && entry.dismissedSuggestions == nil)
        #expect(!entry.isCurrent(fingerprint: "/History/a.png:100.0"))
        var current = entry
        current.insight = insight
        current.dismissedSuggestions = ["safari"]
        #expect(try JSONDecoder().decode(CaptureTextEntry.self, from: JSONEncoder().encode(current)) == current)
    }

    // MARK: Planning

    @Test func optingInDuringAnHourCooldownAllowsAnImmediateAttemptAndRestartsBackoff() {
        var cooldown = InsightModelCooldown()
        var now = Date(timeIntervalSince1970: 0)
        for delay: TimeInterval in [300, 600, 1200, 2400, 3600] {
            cooldown.recordFailure(at: now, retryDelay: 300)
            now.addTimeInterval(delay)
            #expect(cooldown.retryAt == now)
            if delay < 3600 { cooldown.expire(at: now) }
        }
        now.addTimeInterval(-1800)
        cooldown.reset()
        #expect(cooldown.retryAt == nil)
        cooldown.recordFailure(at: now, retryDelay: 300)
        #expect(cooldown.retryAt == now.addingTimeInterval(300))
    }

    @Test func newCapturesAreDueNewestFirstAndOlderOnesWaitForTheUser() {
        let since = Date()
        let captures: [CaptureTextIndexPlan.Capture] = [
            .init(id: "older", fingerprint: "older:1", createdAt: since.addingTimeInterval(-100)),
            .init(id: "new", fingerprint: "new:1", createdAt: since.addingTimeInterval(10)),
            .init(id: "newer", fingerprint: "newer:1", createdAt: since.addingTimeInterval(20)),
            .init(id: "unread", fingerprint: "unread:1", createdAt: since.addingTimeInterval(30)),
            .init(id: "edited", fingerprint: "edited:2", createdAt: since.addingTimeInterval(40)),
            .init(id: "titled", fingerprint: "titled:1", createdAt: since.addingTimeInterval(50)),
            .init(id: "declined", fingerprint: "declined:1", createdAt: since.addingTimeInterval(60)),
            .init(id: "busy", fingerprint: "busy:1", createdAt: since.addingTimeInterval(70)),
        ]
        var entries = Dictionary(uniqueKeysWithValues: ["older", "new", "newer", "busy"].map {
            ($0, CaptureTextEntry(id: $0, fingerprint: "\($0):1", paragraphs: []))
        })
        entries["edited"] = CaptureTextEntry(id: "edited", fingerprint: "edited:1", paragraphs: [])
        entries["titled"] = CaptureTextEntry(id: "titled", fingerprint: "titled:1", paragraphs: [], insight: insight)
        entries["declined"] = CaptureTextEntry(id: "declined", fingerprint: "declined:1", paragraphs: [], insight: CaptureInsight(declined: true))
        // Text not read yet, or read before an edit, waits for the read; a refusal isn't asked again.
        let plan = CaptureTextIndexPlan.dueForInsight(captures, entries: entries, since: since, includesExisting: false, lastFailure: ["busy": since])
        #expect(plan.due.map(\.id) == ["newer", "new", "busy"])
        #expect(plan.older == 1)
        let all = CaptureTextIndexPlan.dueForInsight(captures, entries: entries, since: since, includesExisting: true)
        #expect(all.due.map(\.id) == ["busy", "newer", "new", "older"] && all.older == 0)
        // An older prompt version is asked again.
        var stale = insight
        stale.version = CaptureInsight.currentVersion - 1
        entries["titled"]?.insight = stale
        #expect(CaptureTextIndexPlan.dueForInsight(captures, entries: entries, since: since, includesExisting: false,
                                                   lastFailure: ["busy": since]).due.first?.id == "titled")
    }
}

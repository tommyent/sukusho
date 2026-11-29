import Foundation
import SQLite3
import SwiftUI
import Testing

struct CaptureSearchDatabaseTests {
    private let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    private var database: CaptureSearchDatabase { .init(url: directory.appendingPathComponent("search.sqlite")) }

    @Test func rankedLiteralWordsAndSnippets() throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        var tight = CaptureSearchDocument(id: "older", created: .distantPast)
        tight.title = "Connecticut"
        tight.annotations = "İstanbul stack trace"
        tight.transcript = "café １２３"
        var weak = CaptureSearchDocument(id: "newer", created: .now)
        weak.paragraphs = "Connecticut " + String(repeating: "shoreline ", count: 70)
        // The same hit with a later date wins the tie.
        let twin = CaptureSearchDocument(id: "twin", created: .now, title: tight.title,
                                     transcript: tight.transcript, annotations: tight.annotations)
        try database.update([weak, tight, twin], complete: true)
        let hits = try database.search(.init("Connecticut."))
        #expect(hits.map(\.id) == ["twin", "older", "newer"])
        #expect(hits.first?.runs.filter(\.marked).map(\.text) == ["Connecticut"])
        #expect(try database.search(.init("123 cafe istanbul")).count == 2)
        #expect(try database.search(.init(#""stack trace""#)).count == 2)
        #expect(try database.search(.init(#""trace stack""#)).isEmpty)
        #expect(CaptureSearchDatabase.expression([#"odd"quote"#, "OR", "*", "-cat"]) == #""odd""quote" AND "OR" AND "*" AND "-cat""#)
        #expect(CaptureLibraryQuery("*").isEmpty)
        for input in ["NOT", #"a" OR *"#, "(test)", "-cat", "name:other"] {
            #expect(try database.search(.init(input)).isEmpty)
        }
        // Reopening uses the same rows. Removing a document prunes its FTS posting too.
        try database.update([weak], complete: true)
        #expect(try database.search(.init("Istanbul")).isEmpty)
    }

    @Test func punctuationDoesNotHideHitsAndCompactSnippetsStartWithAMarkedWord() throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        try database.update([.init(id: "note", created: .now, paragraphs: "Cafe receipt\nTom & Jerry\nConnecticut shoreline")], complete: true)
        for input in ["Tom & Jerry - receipt", "Tom 🙂 Jerry", #"Tom "&" Jerry"#] {
            let query = CaptureLibraryQuery(input)
            #expect(query.matches(fields: ["Jerry receipt Tom"]))
            #expect(try database.search(query).map(\.id) == ["note"])
        }
        #expect(CaptureLibraryQuery("- 🙂 &").isEmpty)
        let hit = try #require(database.search(.init("Connecticut")).first)
        #expect(hit.compact.runs.first(where: \.marked)?.text == "Connecticut")
        #expect(hit.compact.snippet.hasPrefix("…" + String(CaptureSearchHit.start)) || hit.compact.snippet.first == CaptureSearchHit.start)
        let containsNewline = hit.compact.snippet.contains(where: \.isNewline)
        #expect(!containsNewline)
    }

    @Test func creationDateWinsOverAnOCRDateAndClockTextStaysSearchable() throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let calendar = Calendar.current
        let firstDay = try #require(calendar.date(from: DateComponents(year: 2024, month: 11, day: 15, hour: 8)))
        let later = try #require(calendar.date(byAdding: .day, value: 6, to: firstDay))
        let rows = [CaptureSearchDocument(id: "invoice", created: firstDay, title: "Safari: Invoice", dateTitle: "Nov 15, 8:13 AM"),
                    CaptureSearchDocument(id: "note", created: later, title: "Desk", paragraphs: "Nov 15")]
        try database.update(rows, complete: true)
        for raw in ["Nov 15", "15 Nov", "2024-11-15", "invoice 2024-11-15", "11/15", "Nov 15 invoice", "8:13"] {
            let query = CaptureLibraryQuery(raw, now: later, calendar: calendar)
            #expect(try database.search(query).map(\.id) == ["invoice"])
        }
    }

    @Test func schemaVersionChangeRebuildsFromTheSnapshot() throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        try database.update([.init(id: "previous", created: .now, title: "old")], complete: true)
        var handle: OpaquePointer?
        try #require(sqlite3_open(database.url.path, &handle) == SQLITE_OK)
        let code = sqlite3_exec(handle, "PRAGMA user_version=72", nil, nil, nil)
        sqlite3_close(handle)
        try #require(code == SQLITE_OK)
        try database.update([.init(id: "current", created: .now, title: "replacement")], complete: true)
        #expect(try database.search(.init("old")).isEmpty)
        #expect(try database.search(.init("replacement")).map(\.id) == ["current"])
    }

    @Test func purgeWinsAgainstQueuedSearchUpdateAndStaleJSONSave() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = CaptureTextIndexStore(directory: directory)
        let index = CaptureSearchIndex(url: database.url)
        let fence = CaptureTextIndexWriteFence(purgeDerived: index.purge)
        let entry = CaptureTextEntry(id: "before", fingerprint: "old", paragraphs: ["disappears"])
        let generation = fence.generation(for: entry.id)
        let doc = CaptureSearchDocument(id: entry.id, created: .now, paragraphs: entry.paragraphs[0])
        try fence.saveIfCurrent(entry, generation: generation, in: store)
        index.update(complete: true) { [doc] }
        #expect(await index.search(.init("disappears")).count == 1)
        index.update(complete: false) { [doc] }
        fence.purgeNow(ids: [entry.id], in: store)
        try fence.saveIfCurrent(entry, generation: generation, in: store)
        #expect(store.loadAll().isEmpty)
        #expect(await index.search(.init("disappears")).isEmpty)
    }

    @Test func switchingOffReadingRemovesStoredTextFromSearch() throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let entry = CaptureTextEntry(id: "card", fingerprint: "v2", paragraphs: ["needle"])
        for readsText in [true, false, true] {
            var doc = CaptureSearchDocument(id: entry.id, created: .distantPast, name: "invoice")
            doc.includeStoredText(entry, readsText: readsText, insight: nil)
            try database.update([doc], complete: true)
            #expect(try database.search(.init("needle")).count == (readsText ? 1 : 0))
            #expect(try database.search(.init("invoice")).count == 1)
        }
    }

    @Test func recordingSourcesAndMasks() {
        let words = [RecordingTranscriptWord(text: " hidden", start: 0, end: 1), .init(text: " found", start: 2, end: 3)]
        let masks = [RecordingRedaction(start: 0, end: 1)]
        #expect(CaptureRecordingSearchText.transcript(cues: nil, words: words, masks: masks) == "found")
        #expect(CaptureRecordingSearchText.transcript(cues: [], words: words, masks: []) == "")
        #expect(CaptureRecordingSearchText.transcript(cues: [.init(start: 2, end: 3, text: "corrected")], words: words, masks: []) == "corrected")
        let keys = [RecordingKeystrokeEvent(time: 0, key: "hidden"), .init(time: 2, modifiers: ["⌘"], key: "K")]
        #expect(CaptureRecordingSearchText.shortcuts(keys, masks: masks) == "⌘K")
    }

    @Test func annotationStringsAndSmallAmounts() throws {
        let url = directory.appendingPathExtension("sukusho")
        defer { try? FileManager.default.removeItem(at: url) }
        let shapes = #"{"kind":{"text":{"_0":{"text":"label"}}}},{"kind":{"arrow":{"_0":{"label":"length"}}}}"#
        try Data(#"{"version":3,"shapes":[\#(shapes)]}"#.utf8).write(to: url)
        #expect(CaptureAnnotationSearchText.read(url) == "label\nlength")
        try Data(#"{"version":3,"shapes":[\#(shapes),{"kind":{"redaction":{"_0":{}}}}]}"#.utf8).write(to: url)
        #expect(CaptureAnnotationSearchText.read(url) == nil)
        #expect(CaptureReadableText.paragraphs(from: [.init(text: "$40", box: CGRect(x: 0, y: 0, width: 1, height: 1))]) == ["$40"])
        let old = try JSONDecoder().decode(CaptureTextEntry.self, from: Data(#"{"version":1,"id":"a","fingerprint":"a","paragraphs":[]}"#.utf8))
        #expect(!old.isCurrent(fingerprint: "a"))
    }

    @Test @MainActor func clearResetsTheFieldsBinding() {
        var query = "Connecticut"
        let binding = Binding(get: { query }, set: { query = $0 })
        LibrarySearchField.Coordinator.clear(binding)
        #expect(query.isEmpty)
        let coordinator = LibrarySearchField.Coordinator(text: binding, focusRequest: 0)
        let field = NSSearchField(), editor = NSTextView()
        query = "new search"
        editor.string = query
        field.stringValue = query
        let consumed = coordinator.control(field, textView: editor, doCommandBy: #selector(NSResponder.cancelOperation(_:)))
        #expect(consumed && query.isEmpty && field.stringValue.isEmpty && editor.string.isEmpty)
    }

    @Test @MainActor func syntheticMainActorRoundTrips() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let index = CaptureSearchIndex(url: database.url)
        let subjects = ["invoice", "roadmap", "Connecticut shoreline", "café receipt", "stack trace", "deploy notes"]
        for count in [5_000, 20_000] {
            index.update(complete: true) {
                (0..<count).map { i in
                    let body = "Synthetic capture \(i) about \(subjects[i % subjects.count]). "
                        + String(repeating: "lorem ipsum dolor sit amet \(i % 97). ", count: 40)
                    return CaptureSearchDocument(id: "capture-\(i)", created: Date(timeIntervalSince1970: Double(i)), title: "Note \(i)", paragraphs: body)
                }
            }
            let query = CaptureLibraryQuery("Connecticut.")
            let expected = (count + 3) / 6
            let warm = await index.search(query)
            try #require(warm.count == expected)
            var samples: [Double] = []
            for _ in 0..<10 {
                let start = ContinuousClock.now
                let hits = await index.search(query)
                let elapsed = start.duration(to: .now).components
                samples.append(Double(elapsed.seconds) * 1_000 + Double(elapsed.attoseconds) / 1e15)
                #expect(hits.count == expected)
            }
            samples.sort()
            print("Search main-actor round trip: \(count) captures, \(expected) hits, 10 warm queries, median \((samples[4] + samples[5]) / 2) ms, max \(samples[9]) ms")
        }
    }
}

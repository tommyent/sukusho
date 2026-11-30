import Foundation
import SQLite3
import SwiftUI
import Testing

struct CaptureSearchDatabaseTests {
    private let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    private var database: CaptureSearchDatabase { .init(url: directory.appendingPathComponent("search.sqlite")) }

    @Test func rankedLiteralWordsAndSnippets() async throws {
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
        let index = CaptureSearchIndex(url: database.url)
        let initial = [weak, tight, twin]
        index.update(complete: true) { initial }
        #expect(await index.search(.init("Connecticut")).count == 3)
        let hits = try database.search(.init("Connecticut."))
        #expect(hits.map(\.id) == ["twin", "older", "newer"])
        #expect(hits.first?.runs.filter(\.marked).map(\.text) == ["Connecticut"])
        #expect(try database.search(.init("123 cafe istanbul")).count == 2)
        #expect(try database.search(.init(#""stack trace""#)).count == 2)
        #expect(try database.search(.init(#""trace stack""#)).isEmpty)
        let expression = CaptureSearchDatabase.expression([.init(words: [#"odd"quote"#], quoted: false), .init(words: ["or"], quoted: true)])
        #expect(expression == #""odd""quote"* AND "or""#)
        #expect(CaptureLibraryQuery("*").isEmpty)
        for input in ["NOT", #"a" OR *"#, "(test)", "-cat", "name:other"] {
            #expect(try database.search(.init(input)).isEmpty)
        }
        // Reopening uses the same rows. Removing a document prunes its FTS posting too.
        let remaining = [weak]
        index.update(complete: true) { remaining }
        #expect(await index.search(.init("Istanbul")).isEmpty)
        #expect(try database.search(.init("Connecticut")).map(\.id) == ["newer"])
    }

    @Test func beforeAfterAndSinceUseTheDateOperandInBothMatchers() throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .gmt
        func day(_ year: Int, _ month: Int, _ day: Int, _ hour: Int = 0) -> Date {
            calendar.date(from: DateComponents(year: year, month: month, day: day, hour: hour))!
        }
        let now = day(2027, 1, 3, 12) // Sunday
        let dates = [Date.distantPast, day(2026, 12, 28), day(2026, 12, 31), day(2026, 12, 31, 23),
                     day(2027, 1, 1), day(2027, 1, 1, 23), day(2027, 1, 2), day(2027, 1, 2, 23),
                     day(2027, 1, 3), now, now.addingTimeInterval(1), .distantFuture]
        let rows = dates.enumerated().map { CaptureSearchDocument(id: String($0.offset), created: $0.element, title: "Notes") }
        _ = try database.ids()
        try database.upsert(rows)
        func check(_ raw: String, expected: (Date) -> Bool) throws {
            let query = CaptureLibraryQuery(raw, now: now, calendar: calendar)
            let ids = Set(rows.filter { expected($0.created) }.map(\.id))
            let memory = rows.filter { query.matches(fields: $0.columns, createdAt: $0.created) }
            #expect(Set(memory.map(\.id)) == ids, "\(raw)")
            #expect(try Set(database.search(query).map(\.id)) == ids, "\(raw)")
        }
        for (operand, start, end) in [("friday", day(2027, 1, 1), day(2027, 1, 2)),
                                      ("Dec 31", day(2026, 12, 31), day(2027, 1, 1)),
                                      ("yesterday", day(2027, 1, 2), day(2027, 1, 3))] {
            try check("notes before \(operand)") { $0 < start }
            try check("after \(operand) notes") { $0 >= end }
            try check("since \(operand)") { start <= $0 && $0 <= now }
        }
        try check("SINCE mon") { day(2026, 12, 28) <= $0 && $0 <= now }
        try check("after Dec 31 before yesterday") { day(2027, 1, 1) <= $0 && $0 < day(2027, 1, 2) }
        try check("since tomorrow") { _ in false }

        let quoted = CaptureLibraryQuery(#""before friday""#, now: now, calendar: calendar)
        #expect(quoted.dates.isEmpty && quoted.terms == [.init(words: ["before", "friday"], quoted: true)])
        let literal = CaptureLibraryQuery("after launch friday", now: now, calendar: calendar)
        #expect(literal.terms.map(\.words) == [["after"], ["launch"]])
        #expect(literal.dates == [.during(day(2027, 1, 1)..<day(2027, 1, 2))])
    }

    @Test func everyUnquotedWordMatchesAPrefixInBothMatchers() throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        _ = try database.ids()
        let rows = [
            CaptureSearchDocument(id: "coast", created: .now, title: "Connecticut shoreline"),
            CaptureSearchDocument(id: "split", created: .now, name: "Shortlist", paragraphs: "connected"),
            CaptureSearchDocument(id: "inside", created: .now, title: "Disconnected offshore")
        ]
        try database.upsert(rows)
        let cases: [(String, Set<String>)] = [
            ("con sho", ["coast", "split"]), ("sho con", ["coast", "split"]),
            ("connecticut sho", ["coast"]), ("con shoreline", ["coast"]),
            ("con-sho", ["coast"]), (#""con sho""#, []), (#""con" sho"#, []),
            (#""Connecticut shoreline""#, ["coast"]), (#""shoreline" con"#, ["coast"])
        ]
        for (raw, expected) in cases {
            let query = CaptureLibraryQuery(raw)
            let memory = rows.filter { query.matches(fields: $0.columns) }
            #expect(Set(memory.map(\.id)) == expected, "\(raw)")
            #expect(try Set(database.search(query).map(\.id)) == expected, "\(raw)")
        }
        let result = try #require(database.search(.init("con sho")).first { $0.id == "coast" })
        #expect(result.runs.filter(\.marked).map(\.text) == ["Connecticut", "shoreline"])
        #expect(CaptureLibraryQuery("con sho").ordered(["Offshore", "Shoreline notes"]) == ["Shoreline notes", "Offshore"])
    }

    @Test func punctuationDoesNotHideHitsAndCompactSnippetsStartWithAMarkedWord() throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        _ = try database.ids()
        try database.upsert([.init(id: "note", created: .now, paragraphs: "Cafe receipt\nTom & Jerry\nConnecticut shoreline")])
        for input in ["Tom & Jerry - receipt", "Tom 🙂 Jerry", #"Tom "&" Jerry"#] {
            let query = CaptureLibraryQuery(input)
            #expect(query.matches(fields: ["Jerry receipt Tom"]))
            #expect(try database.search(query).map(\.id) == ["note"])
        }
        for raw in ["&", "-", "- 🙂 &"] {
            let query = CaptureLibraryQuery(raw)
            #expect(query.isEmpty)
            #expect(query.matches(fields: ["unrelated"]))
            #expect(try database.search(query).map(\.id) == ["note"])
        }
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
        _ = try database.ids()
        try database.upsert(rows)
        for raw in ["Nov 15", "15 Nov", "2024-11-15", "invoice 2024-11-15", "11/15", "Nov 15 invoice", "8:13"] {
            let query = CaptureLibraryQuery(raw, now: later, calendar: calendar)
            #expect(try database.search(query).map(\.id) == ["invoice"])
        }
    }

    @Test func schemaVersionChangeRebuildsFromTheSnapshot() throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        _ = try database.ids()
        try database.upsert([.init(id: "previous", created: .now, title: "old")])
        var handle: OpaquePointer?
        try #require(sqlite3_open(database.url.path, &handle) == SQLITE_OK)
        let code = sqlite3_exec(handle, "PRAGMA user_version=72", nil, nil, nil)
        sqlite3_close(handle)
        try #require(code == SQLITE_OK)
        #expect(try database.ids().isEmpty)
        try database.upsert([.init(id: "current", created: .now, title: "replacement")])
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

    @Test func damagedDatabaseRebuildsFromTheCurrentSnapshot() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let corrupt = Data(repeating: 0x78, count: 4096)
        try corrupt.write(to: database.url)
        let index = CaptureSearchIndex(url: database.url)
        let keep = CaptureSearchDocument(id: "keep", created: .now, title: "original")
        let edit = CaptureSearchDocument(id: "edit", created: .now, title: "obsolete")
        index.update(complete: true) { [keep, edit] }
        #expect(await index.search(.init("original")).map(\.id) == ["keep"])

        try corrupt.write(to: database.url)
        index.update(complete: false) { [.init(id: "edit", created: .now, title: "revised")] }
        #expect(await index.search(.init("original")).map(\.id) == ["keep"])
        #expect(try database.search(.init("revised")).map(\.id) == ["edit"])
        try FileManager.default.removeItem(at: database.url)
        #expect(await index.search(.init("revised")).map(\.id) == ["edit"])
        #expect(try database.search(.init("obsolete")).isEmpty)

        var db: OpaquePointer?
        try #require(sqlite3_open(database.url.path, &db) == SQLITE_OK)
        let code = sqlite3_exec(db, "DROP TABLE docs", nil, nil, nil)
        sqlite3_close(db)
        try #require(code == SQLITE_OK)
        #expect(await index.search(.init("original")).map(\.id) == ["keep"])
        #expect(try database.search(.init("revised")).map(\.id) == ["edit"])
    }

    @Test func unavailableStorageUsesFTSInMemoryAndReturnsToDiskOnRefresh() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        // Occupy the parent with a regular file, which also works when the test runs as an administrator.
        try Data("keep this file".utf8).write(to: directory)
        let index = CaptureSearchIndex(url: database.url)
        let row = CaptureSearchDocument(id: "note", created: .now, title: "fallback needle")
        index.update(complete: true) { [row] }
        let hits = await index.search(.init("needle"))
        #expect(hits.first?.runs.first(where: \.marked)?.text == "needle")
        index.purge([row.id])
        #expect(await index.search(.init("needle")).isEmpty)
        #expect(try String(contentsOf: directory, encoding: .utf8) == "keep this file")
        try FileManager.default.removeItem(at: directory)
        index.update(complete: true) { [row] }
        #expect(await index.search(.init("needle")).map(\.id) == [row.id])
        #expect(try database.search(.init("needle")).map(\.id) == [row.id])
    }

    @Test @MainActor func purgeDoesNotWaitForAnOlderSnapshotOrLetItRestoreText() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let index = CaptureSearchIndex(url: database.url)
        let old = CaptureSearchDocument(id: "redacted", created: .now, title: "covered")
        let keep = CaptureSearchDocument(id: "keep", created: .now, title: "survives")
        index.update(complete: true) { [old] }
        #expect(await index.search(.init("covered")).count == 1)

        let resume = DispatchSemaphore(value: 0)
        await withCheckedContinuation { started in
            index.update(complete: true) {
                started.resume()
                #expect(resume.wait(timeout: .now() + 5) == .success)
                return [old, keep]
            }
        }
        index.purge([old.id])
        #expect(try database.search(.init("covered")).isEmpty)
        resume.signal()
        #expect(await index.search(.init("covered")).isEmpty)
        #expect(try database.search(.init("survives")).count == 1)
        index.update(complete: false) { [.init(id: old.id, created: .now, title: "safe")] }
        #expect(await index.search(.init("safe")).count == 1)
    }

    @Test func switchingOffReadingRemovesStoredTextFromSearch() throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let entry = CaptureTextEntry(id: "card", fingerprint: "v2", paragraphs: ["needle"])
        _ = try database.ids()
        for readsText in [true, false, true] {
            var doc = CaptureSearchDocument(id: entry.id, created: .distantPast, name: "invoice")
            doc.includeStoredText(entry, readsText: readsText, insight: nil)
            try database.upsert([doc])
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
            let secret = CaptureSearchDocument(id: "redacted", created: .now, title: "purgeproof")
            index.update(complete: true) { [secret] }
            try #require(await index.search(.init("purgeproof")).count == 1)
            let firstBatch = CaptureSearchDocument(id: "progress", created: .now, title: "progress\(count)")
            let buildStart = ContinuousClock.now
            index.update(complete: true) {
                let rows = (0..<count).map { i in
                    let body = "Synthetic capture \(i) about \(subjects[i % subjects.count]). "
                        + String(repeating: "lorem ipsum dolor sit amet \(i % 97). ", count: 40)
                    return CaptureSearchDocument(id: "capture-\(i)", created: Date(timeIntervalSince1970: Double(i)), title: "Note \(i)", paragraphs: body)
                }
                // The stale copy is in the final batch. Observe the first committed batch on another connection.
                return [firstBatch] + rows + [secret]
            }
            let progress = CaptureLibraryQuery(firstBatch.title)
            let deadline = ContinuousClock.now + .seconds(90)
            while try database.search(progress).isEmpty && ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(10))
            }
            try #require(try database.search(progress).count == 1)
            let purgeStart = ContinuousClock.now
            index.purge([secret.id])
            let purgeTime = purgeStart.duration(to: .now)
            #expect(try database.search(.init("purgeproof")).isEmpty)
            let query = CaptureLibraryQuery("Connecticut.")
            let expected = (count + 3) / 6
            let warm = await index.search(query)
            try #require(warm.count == expected)
            #expect(await index.search(.init("purgeproof")).isEmpty)
            print("Search rebuild with \(count) synthetic captures and two probes: main-actor purge \(purgeTime), build and first query \(buildStart.duration(to: .now))")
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

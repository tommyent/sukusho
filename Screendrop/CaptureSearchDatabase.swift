import CryptoKit
import Foundation
import SQLite3

/// Clipboard and cloud rows stay in memory. Use the index's own tokenizer for their words and phrases.
nonisolated final class CaptureSearchTokenizer: @unchecked Sendable {
    static let shared = CaptureSearchTokenizer()
    private let lock = NSLock()
    private var functions = fts5_tokenizer()
    private var tokenizer: OpaquePointer?
    private var db: OpaquePointer?

    private init() {
        guard sqlite3_open(":memory:", &db) == SQLITE_OK else { return }
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, "SELECT fts5(?)", -1, &statement, nil) == SQLITE_OK else { return }
        defer { sqlite3_finalize(statement) }
        var api: UnsafeMutablePointer<fts5_api>?
        withUnsafeMutablePointer(to: &api) { address in
            "fts5_api_ptr".withCString { type in
                sqlite3_bind_pointer(statement, 1, address, type, nil)
                _ = sqlite3_step(statement)
            }
        }
        var context: UnsafeMutableRawPointer?
        guard let api, api.pointee.xFindTokenizer(api, "unicode61", &context, &functions) == SQLITE_OK else { return }
        "remove_diacritics".withCString { option in
            "2".withCString { value in
                var arguments: [UnsafePointer<CChar>?] = [option, value]
                _ = functions.xCreate(context, &arguments, 2, &tokenizer)
            }
        }
    }

    deinit {
        if let tokenizer { functions.xDelete(tokenizer) }
        sqlite3_close(db)
    }

    func words(in text: String) -> [String] {
        guard let tokenizer else { return [] }
        let normalized = text.folding(options: .widthInsensitive, locale: nil)
        return lock.withLock {
            var words: [String] = []
            let status = withUnsafeMutablePointer(to: &words) { output in
                normalized.withCString { bytes in
                    functions.xTokenize(tokenizer, output, FTS5_TOKENIZE_AUX, bytes, Int32(clamping: normalized.utf8.count)) {
                        context, _, token, count, _, _ in
                        guard let context, let token else { return SQLITE_ERROR }
                        let bytes = UnsafeRawBufferPointer(start: token, count: Int(count))
                        context.assumingMemoryBound(to: [String].self).pointee.append(String(decoding: bytes, as: UTF8.self))
                        return SQLITE_OK
                    }
                }
            }
            return status == SQLITE_OK ? words : []
        }
    }
}

/// A disposable mirror of Library metadata and the private JSON index.
nonisolated struct CaptureSearchDocument: Sendable {
    let id: String
    let created: Date
    var name = "", title = "", dateTitle = "", app = "", window = "", tags = "", filename = ""
    var paragraphs = "", transcript = "", annotations = "", keywords = "", keystrokes = ""

    var columns: [String] {
        [name, title, dateTitle, app, window, tags, filename, paragraphs, transcript, annotations, keywords, keystrokes]
    }

    mutating func includeStoredText(_ entry: CaptureTextEntry?, readsText: Bool, insight: CaptureInsight?) {
        guard readsText, let entry else { return }
        paragraphs = entry.paragraphs.joined(separator: "\n")
        transcript = entry.transcript ?? ""
        annotations = entry.annotationText ?? ""
        keystrokes = entry.keystrokeText ?? ""
        keywords = ((insight?.keywords ?? []) + [insight?.category].compactMap { $0 }).joined(separator: " ")
    }

    var signature: String {
        // Length prefixes keep field boundaries unambiguous.
        var hash = SHA256()
        for value in [String(created.timeIntervalSince1970)] + columns {
            withUnsafeBytes(of: UInt64(value.utf8.count).bigEndian) { hash.update(bufferPointer: $0) }
            hash.update(data: Data(value.utf8))
        }
        return Data(hash.finalize()).base64EncodedString()
    }
}

nonisolated struct CaptureSearchHit: Sendable, Equatable {
    let id: String
    let snippet: String

    static let start: Character = "\u{E000}", end: Character = "\u{E001}"

    /// A narrow card may truncate any context before a match, even on the same line.
    var compact: Self {
        guard let mark = snippet.firstIndex(of: Self.start) else { return self }
        let line = snippet[mark...].split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return Self(id: id, snippet: (mark == snippet.startIndex ? "" : "…") + line)
    }

    var runs: [(text: String, marked: Bool)] {
        var runs: [(String, Bool)] = [], part = "", marked = false
        for character in snippet {
            if character == Self.start || character == Self.end {
                if !part.isEmpty { runs.append((part, marked)); part = "" }
                marked = character == Self.start
            } else { part.append(character) }
        }
        if !part.isEmpty { runs.append((part, marked)) }
        return runs
    }
}

nonisolated struct CaptureSearchDatabase: Sendable {
    let url: URL
    private let memory: MemoryConnection?

    init(url: URL) { self.url = url; memory = nil }
    private init(url: URL, memory: MemoryConnection) { self.url = url; self.memory = memory }

    /// Only the index uses a retained connection, under its database gate, when disk storage is unavailable.
    private final class MemoryConnection: @unchecked Sendable {
        let handle: OpaquePointer
        init() throws {
            var connection: OpaquePointer?
            let code = sqlite3_open(":memory:", &connection)
            guard code == SQLITE_OK, let connection else {
                sqlite3_close(connection)
                throw Failure(code: code)
            }
            handle = connection
        }

        deinit { sqlite3_close(handle) }
    }

    func memoryCopy() throws -> Self { try Self(url: url, memory: MemoryConnection()) }

    struct Failure: Error {
        let code: Int32
        var needsRebuild: Bool { [SQLITE_CORRUPT, SQLITE_NOTADB, SQLITE_SCHEMA, SQLITE_ERROR].contains(code & 0xff) }
    }
    private static let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    private func execute(_ db: OpaquePointer, _ sql: String) throws {
        let code = sqlite3_exec(db, sql, nil, nil, nil)
        guard code == SQLITE_OK else { throw Failure(code: code) }
    }

    private func statement<T>(_ db: OpaquePointer, _ sql: String, _ values: [String] = [],
                              _ body: (OpaquePointer) throws -> T) throws -> T {
        var result: OpaquePointer?
        let code = sqlite3_prepare_v2(db, sql, -1, &result, nil)
        guard code == SQLITE_OK, let result else { throw Failure(code: code) }
        defer { sqlite3_finalize(result) }
        for (index, value) in values.enumerated() {
            let code = sqlite3_bind_text(result, Int32(index + 1), value, -1, Self.transient)
            guard code == SQLITE_OK else { throw Failure(code: code) }
        }
        return try body(result)
    }

    private func finish(_ stmt: OpaquePointer) throws {
        let code = sqlite3_step(stmt)
        guard code == SQLITE_DONE else { throw Failure(code: code) }
    }

    private func connected<T>(createSchema: Bool = false, _ body: (OpaquePointer) throws -> T) throws -> T {
        var handle = memory?.handle
        if memory == nil {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            let code = sqlite3_open(url.path, &handle)
            guard code == SQLITE_OK else { sqlite3_close(handle); throw Failure(code: code) }
        }
        guard let db = handle else { throw Failure(code: SQLITE_CANTOPEN) }
        defer {
            if memory == nil { sqlite3_close(db) }
            else if sqlite3_get_autocommit(db) == 0 { sqlite3_exec(db, "ROLLBACK", nil, nil, nil) }
        }
        sqlite3_busy_timeout(db, 5000)
        try execute(db, "PRAGMA secure_delete=ON")
        let version = try statement(db, "PRAGMA user_version") { stmt in
            guard sqlite3_step(stmt) == SQLITE_ROW else { throw Failure(code: sqlite3_errcode(db)) }
            return sqlite3_column_int(stmt, 0)
        }
        if version != 1 {
            guard createSchema else { throw Failure(code: SQLITE_SCHEMA) }
            try execute(db, """
                BEGIN IMMEDIATE;
                DROP TABLE IF EXISTS docs;
                DROP TABLE IF EXISTS captures;
                CREATE TABLE captures(id TEXT UNIQUE NOT NULL, created REAL NOT NULL, signature TEXT NOT NULL);
                CREATE VIRTUAL TABLE docs USING fts5(name,title,dateTitle,app,window,tags,filename,paragraphs,transcript,
                    annotations,keywords,keystrokes,tokenize='unicode61 remove_diacritics 2');
                INSERT INTO docs(docs,rank) VALUES('secure-delete',1);
                CREATE TRIGGER forget AFTER DELETE ON captures BEGIN DELETE FROM docs WHERE rowid=old.rowid; END;
                PRAGMA user_version=1;
                COMMIT;
                """)
        }
        return try body(db)
    }

    func ids() throws -> Set<String> {
        try connected(createSchema: true) { db in
            try statement(db, "SELECT id FROM captures") { stmt in
                var ids: Set<String> = []
                var code = sqlite3_step(stmt)
                while code == SQLITE_ROW {
                    ids.insert(String(cString: sqlite3_column_text(stmt, 0)))
                    code = sqlite3_step(stmt)
                }
                guard code == SQLITE_DONE else { throw Failure(code: code) }
                return ids
            }
        }
    }

    func upsert(_ documents: [CaptureSearchDocument]) throws {
        try connected { db in
            try execute(db, "BEGIN IMMEDIATE")
            for doc in documents {
                try Task.checkCancellation()
                let signature = doc.signature
                let unchanged = try statement(db, "SELECT 1 FROM captures WHERE id=? AND signature=?", [doc.id, signature]) {
                    sqlite3_step($0) == SQLITE_ROW
                }
                if unchanged { continue }
                try statement(db, "DELETE FROM captures WHERE id=?", [doc.id], finish)
                try statement(db, "INSERT INTO captures VALUES(?,?,?)", [doc.id, String(doc.created.timeIntervalSince1970), signature], finish)
                let values = doc.columns.map {
                    $0.folding(options: .widthInsensitive, locale: nil)
                        .replacingOccurrences(of: String(CaptureSearchHit.start), with: " ")
                        .replacingOccurrences(of: String(CaptureSearchHit.end), with: " ")
                        .replacingOccurrences(of: "\0", with: " ")
                }
                try statement(db, "INSERT INTO docs(rowid,name,title,dateTitle,app,window,tags,filename,paragraphs,transcript,annotations,keywords,keystrokes) VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?)",
                              [String(sqlite3_last_insert_rowid(db))] + values, finish)
            }
            try execute(db, "COMMIT")
        }
    }

    func purge(_ ids: [String]) throws {
        guard memory != nil || FileManager.default.fileExists(atPath: url.path) else { return }
        try connected { db in
            try execute(db, "BEGIN IMMEDIATE")
            for id in ids { try statement(db, "DELETE FROM captures WHERE id=?", [id], finish) }
            try execute(db, "COMMIT")
        }
    }

    func discard() throws {
        // Only remove the private SQLite files. A directory at this path is a storage error.
        let manager = FileManager.default
        for suffix in ["-journal", "-wal", "-shm", ""] {
            let path = url.path + suffix
            guard manager.fileExists(atPath: path) else { continue }
            let attributes = try manager.attributesOfItem(atPath: path)
            guard attributes[.type] as? FileAttributeType == .typeRegular else { throw CocoaError(.fileWriteNoPermission) }
            try manager.removeItem(atPath: path)
        }
    }

    static func expression(_ terms: [CaptureLibraryQuery.Term]) -> String {
        terms.map { term in
            term.words.map { word in
                let literal = "\"" + word.replacingOccurrences(of: "\"", with: "\"\"") + "\""
                return term.quoted ? literal : literal + "*"
            }.joined(separator: " + ")
        }.joined(separator: " AND ")
    }

    func search(_ query: CaptureLibraryQuery) throws -> [CaptureSearchHit] {
        try connected { db in
            let lexical = !query.terms.isEmpty
            var predicates: [String] = [], values: [String] = []
            if lexical { predicates.append("docs MATCH ?"); values.append(Self.expression(query.terms)) }
            for date in query.dates {
                switch date {
                case .during(let range):
                    predicates.append("created >= ? AND created < ?")
                    values += [String(range.lowerBound.timeIntervalSince1970), String(range.upperBound.timeIntervalSince1970)]
                case .before(let end):
                    predicates.append("created < ?")
                    values.append(String(end.timeIntervalSince1970))
                case .startingAt(let start):
                    predicates.append("created >= ?")
                    values.append(String(start.timeIntervalSince1970))
                case .since(let start, let now):
                    predicates.append("created BETWEEN ? AND ?")
                    values += [String(start.timeIntervalSince1970), String(now.timeIntervalSince1970)]
                }
            }
            let snippet = lexical ? "snippet(docs,-1,'\(CaptureSearchHit.start)','\(CaptureSearchHit.end)','…',12)" : "''"
            var sql = "SELECT id, \(snippet) FROM captures"
            if lexical { sql += " JOIN docs ON docs.rowid=captures.rowid" }
            if !predicates.isEmpty { sql += " WHERE " + predicates.joined(separator: " AND ") }
            sql += lexical ? " ORDER BY bm25(docs,6,5,1,2,2,3,1,1,1,1,1,1), created DESC,id" : " ORDER BY created DESC,id"
            return try statement(db, sql, values) { stmt in
                var hits: [CaptureSearchHit] = []
                var code = sqlite3_step(stmt)
                while code == SQLITE_ROW {
                    try Task.checkCancellation()
                    hits.append(.init(id: String(cString: sqlite3_column_text(stmt, 0)), snippet: String(cString: sqlite3_column_text(stmt, 1))))
                    code = sqlite3_step(stmt)
                }
                guard code == SQLITE_DONE else { throw Failure(code: code) }
                return hits
            }
        }
    }
}

/// The queue owns the document snapshot. The database queue admits one batch at a time, in FIFO order.
/// A purge can delete its row between write batches or while a snapshot is being prepared.
nonisolated final class CaptureSearchIndex: @unchecked Sendable {
    private let queue = DispatchQueue(label: "Sukusho.LibrarySearch", qos: .userInitiated)
    private let database: CaptureSearchDatabase
    private let databaseQueue = DispatchQueue(label: "Sukusho.LibrarySearch.Database", qos: .userInitiated)
    private let order = NSLock()
    private var generation: UInt64 = 0
    private var purgedAt: [String: UInt64] = [:]
    private var snapshot: [String: CaptureSearchDocument] = [:]
    private var hasSnapshot = false
    private var ready = false
    private var fallback: CaptureSearchDatabase?
    private let batchSize = 32

    init(url: URL) { database = CaptureSearchDatabase(url: url) }

    func update(complete: Bool, documents: @escaping @Sendable () -> [CaptureSearchDocument]) {
        order.withLock {
            let version = generation
            queue.async { [self] in
                let rows = documents()
                if complete {
                    snapshot.removeAll(keepingCapacity: true)
                    hasSnapshot = true
                }
                for row in rows { snapshot[row.id] = row }
                guard hasSnapshot else { return }
                do {
                    let target = databaseQueue.sync { complete ? database : fallback ?? database }
                    try synchronize(ready ? rows : Array(snapshot.values), in: target, complete: complete || !ready, version: version)
                    if complete { databaseQueue.sync { fallback = nil } }
                    ready = true
                } catch { recover(error, version: version) }
            }
        }
    }

    private func synchronize(_ rows: [CaptureSearchDocument], in database: CaptureSearchDatabase, complete: Bool, version: UInt64) throws {
        if complete {
            let existing = try databaseQueue.sync { try database.ids() }
            let missing = Array(existing.subtracting(snapshot.keys))
            for start in stride(from: 0, to: missing.count, by: batchSize) {
                let batch = Array(missing[start..<min(start + batchSize, missing.count)])
                try databaseQueue.sync { try database.purge(batch) }
            }
        }
        for start in stride(from: 0, to: rows.count, by: batchSize) {
            let batch = rows[start..<min(start + batchSize, rows.count)]
            try databaseQueue.sync {
                let valid = order.withLock { batch.filter { (purgedAt[$0.id] ?? 0) <= version } }
                if !valid.isEmpty { try database.upsert(valid) }
            }
        }
    }

    private func recover(_ error: Error, version: UInt64) {
        let rows = Array(snapshot.values)
        if let failure = error as? CaptureSearchDatabase.Failure, failure.needsRebuild {
            do {
                try databaseQueue.sync { try database.discard() }
                try synchronize(rows, in: database, complete: true, version: version)
                databaseQueue.sync { fallback = nil }
                ready = true
                return
            } catch { /* Use the same FTS schema in memory until the next full refresh. */ }
        }
        do {
            let memory = try database.memoryCopy()
            databaseQueue.sync { fallback = memory }
            try synchronize(rows, in: memory, complete: true, version: version)
            ready = true
        } catch { ready = false }
    }

    func purge(_ ids: [String]) {
        databaseQueue.sync {
            order.withLock {
                generation &+= 1
                let version = generation
                for id in ids { purgedAt[id] = version }
                queue.async { [self] in
                    for id in ids { snapshot[id] = nil }
                    order.withLock {
                        for id in ids where purgedAt[id] == version { purgedAt[id] = nil }
                    }
                }
            }
            do { try database.purge(ids) }
            catch {
                try? database.discard()
                queue.async { [self] in ready = false }
            }
            do { try fallback?.purge(ids) }
            catch { fallback = nil; queue.async { [self] in ready = false } }
        }
    }

    private func hits(for query: CaptureLibraryQuery, version: UInt64) -> [CaptureSearchHit] {
        guard hasSnapshot else { return [] }
        do {
            let target = databaseQueue.sync { fallback ?? database }
            if !ready {
                try synchronize(Array(snapshot.values), in: target, complete: true, version: version)
                ready = true
            }
            return try databaseQueue.sync { try target.search(query) }
        } catch {
            recover(error, version: version)
            return ready ? (try? databaseQueue.sync { try (fallback ?? database).search(query) }) ?? [] : []
        }
    }

    func search(_ query: CaptureLibraryQuery) async -> [CaptureSearchHit] {
        await withCheckedContinuation { continuation in
            order.withLock {
                let version = generation
                queue.async { [self] in
                    let results = hits(for: query, version: version)
                    let visible = order.withLock {
                        version == generation ? results : results.filter { (purgedAt[$0.id] ?? 0) <= version }
                    }
                    continuation.resume(returning: visible)
                }
            }
        }
    }
}

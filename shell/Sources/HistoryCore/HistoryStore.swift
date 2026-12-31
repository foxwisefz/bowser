import Foundation
import SQLite3
import Accelerate

/// Used by the repository actor and serial helper, each with its own connection.
/// No database work runs on the browser UI thread.
public final class HistoryStore {
    public static let budget: Int64 = 128 * 1024 * 1024
    public static let recordLimit = 10_000
    private var db: OpaquePointer?
    public let path: URL
    private let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
    public init(directory: URL, profile: String) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        path = directory.appendingPathComponent(HistoryRecord.digest(profile) + ".sqlite")
        guard sqlite3_open_v2(path.path, &db, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX, nil) == SQLITE_OK else { throw Failure.database }
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: path.path)
        sqlite3_busy_timeout(db, 1500)
        try execute("PRAGMA journal_mode=DELETE; PRAGMA secure_delete=ON; PRAGMA cache_size=-2048; PRAGMA auto_vacuum=FULL; PRAGMA max_page_count=65536;")
        try execute("""
        CREATE TABLE IF NOT EXISTS records (
          id TEXT NOT NULL UNIQUE, url TEXT NOT NULL, title TEXT NOT NULL, text TEXT NOT NULL,
          appearance TEXT NOT NULL, seen REAL NOT NULL, image BLOB, embedding BLOB, image_embedding BLOB, model TEXT);
        CREATE INDEX IF NOT EXISTS recent ON records(seen);
        CREATE INDEX IF NOT EXISTS record_urls ON records(url,seen DESC);
        CREATE INDEX IF NOT EXISTS record_models ON records(model);
        CREATE TABLE IF NOT EXISTS encounters (
          id TEXT NOT NULL, seen REAL NOT NULL, PRIMARY KEY(id,seen)) WITHOUT ROWID;
        CREATE INDEX IF NOT EXISTS encounters_recent ON encounters(seen);
        CREATE TRIGGER IF NOT EXISTS post_first AFTER INSERT ON records WHEN new.id LIKE 'post:%' BEGIN
          INSERT OR IGNORE INTO encounters VALUES(new.id,new.seen);
        END;
        CREATE TRIGGER IF NOT EXISTS post_seen AFTER UPDATE OF seen ON records
          WHEN new.id LIKE 'post:%' AND new.seen>old.seen BEGIN
          DELETE FROM encounters WHERE id=new.id AND seen>new.seen-60;
          INSERT OR IGNORE INTO encounters VALUES(new.id,new.seen);
          DELETE FROM encounters WHERE id=new.id AND seen < (
            SELECT seen FROM encounters WHERE id=new.id ORDER BY seen DESC LIMIT 1 OFFSET 11);
        END;
        CREATE TRIGGER IF NOT EXISTS post_deleted AFTER DELETE ON records WHEN old.id LIKE 'post:%' BEGIN
          DELETE FROM encounters WHERE id=old.id;
        END;
        CREATE TABLE IF NOT EXISTS visits (id TEXT PRIMARY KEY, url TEXT NOT NULL, title TEXT NOT NULL, host TEXT NOT NULL, seen REAL NOT NULL, preview BLOB);
        CREATE INDEX IF NOT EXISTS visits_recent ON visits(seen DESC);
        CREATE INDEX IF NOT EXISTS visits_urls ON visits(url);
        CREATE TABLE IF NOT EXISTS capacity_cleanup (
          id INTEGER PRIMARY KEY CHECK(id=1), removed INTEGER NOT NULL, last_removed REAL NOT NULL);
        CREATE VIRTUAL TABLE IF NOT EXISTS words USING fts5(title, text, appearance, url, content='records', content_rowid='rowid');
        CREATE TRIGGER IF NOT EXISTS records_ai AFTER INSERT ON records BEGIN
          INSERT INTO words(rowid,title,text,appearance,url) VALUES(new.rowid,new.title,new.text,new.appearance,new.url); END;
        CREATE TRIGGER IF NOT EXISTS records_ad AFTER DELETE ON records BEGIN
          INSERT INTO words(words,rowid,title,text,appearance,url) VALUES('delete',old.rowid,old.title,old.text,old.appearance,old.url); END;
        """)
        // Populate the normalized host once for content saved before visit logging.
        try transaction {
            let visitColumns = try statement("PRAGMA table_info(visits)")
            var hasTypedHost = false
            while sqlite3_step(visitColumns) == SQLITE_ROW { if string(visitColumns, 1) == "typed_host" { hasTypedHost = true } }
            sqlite3_finalize(visitColumns)
            if !hasTypedHost { try execute("ALTER TABLE visits ADD COLUMN typed_host TEXT") }
            let columns = try statement("PRAGMA table_info(records)")
            var hasHost = false
            while sqlite3_step(columns) == SQLITE_ROW { if string(columns, 1) == "host" { hasHost = true } }
            sqlite3_finalize(columns)
            if !hasHost {
                try execute("ALTER TABLE records ADD COLUMN host TEXT NOT NULL DEFAULT ''")
                let rows = try statement("SELECT id,url FROM records")
                var hosts: [(String, String)] = []
                while sqlite3_step(rows) == SQLITE_ROW { hosts.append((string(rows, 0), URL(string: string(rows, 1))?.host?.lowercased() ?? "")) }
                sqlite3_finalize(rows)
                let update = try statement("UPDATE records SET host=? WHERE id=?")
                defer { sqlite3_finalize(update) }
                for (id, host) in hosts { sqlite3_reset(update); bind(host, 1, update); bind(id, 2, update); try step(update) }
            }
        }
    }
    deinit { sqlite3_close(db) }
    public enum Failure: Error { case database, invalidRecord, invalidEmbedding }
    private func execute(_ sql: String) throws {
        guard sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else { throw Failure.database }
    }
    private func statement(_ sql: String) throws -> OpaquePointer {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { throw Failure.database }
        return stmt
    }
    private func bind(_ text: String, _ index: Int32, _ stmt: OpaquePointer) { sqlite3_bind_text(stmt, index, text, -1, transient) }
    private func bind(_ data: Data?, _ index: Int32, _ stmt: OpaquePointer) {
        guard let data else { sqlite3_bind_null(stmt, index); return }
        _ = data.withUnsafeBytes { sqlite3_bind_blob(stmt, index, $0.baseAddress, Int32($0.count), transient) }
    }
    private func string(_ stmt: OpaquePointer, _ index: Int32) -> String { sqlite3_column_text(stmt, index).map { String(cString: $0) } ?? "" }
    private func data(_ stmt: OpaquePointer, _ index: Int32) -> Data? {
        guard let ptr = sqlite3_column_blob(stmt, index) else { return nil }
        return Data(bytes: ptr, count: Int(sqlite3_column_bytes(stmt, index)))
    }
    private func step(_ stmt: OpaquePointer) throws { guard sqlite3_step(stmt) == SQLITE_DONE else { throw Failure.database } }
    private func transaction(_ work: () throws -> Void) throws {
        try execute("BEGIN IMMEDIATE")
        do { try work(); try execute("COMMIT") }
        catch { try? execute("ROLLBACK"); throw error }
    }
    private func recordCleanup(_ removed: Int, now: Date) throws {
        guard removed > 0 else { return }
        let stmt = try statement("INSERT INTO capacity_cleanup(id,removed,last_removed) VALUES(1,?,?) ON CONFLICT(id) DO UPDATE SET removed=removed+excluded.removed,last_removed=excluded.last_removed")
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_int64(stmt, 1, Int64(removed)); sqlite3_bind_double(stmt, 2, now.timeIntervalSince1970); try step(stmt)
    }

    public func ingest(_ raw: HistoryRecord) throws {
        guard let record = raw.validated() else { throw Failure.invalidRecord }
        let stmt = try statement("INSERT INTO records(id,url,title,text,appearance,seen,image,host) VALUES(?,?,?,?,?,?,?,?) ON CONFLICT(id) DO UPDATE SET seen=MAX(seen,excluded.seen),image=COALESCE(records.image,excluded.image),model=CASE WHEN records.image IS NULL AND excluded.image IS NOT NULL THEN NULL ELSE records.model END")
        defer { sqlite3_finalize(stmt) }
        bind(record.key, 1, stmt); bind(record.url, 2, stmt); bind(record.title, 3, stmt)
        bind(record.text, 4, stmt); bind(record.appearance, 5, stmt)
        sqlite3_bind_double(stmt, 6, record.seen.timeIntervalSince1970); bind(record.image, 7, stmt)
        bind(URL(string: record.url)?.host?.lowercased() ?? "", 8, stmt)
        try step(stmt)
    }
    public func prune(days: Int, now: Date = Date(), budget: Int64 = HistoryStore.budget, limit: Int = HistoryStore.recordLimit) throws {
        let expiration = now.addingTimeInterval(-Double(max(1, min(days, 365))) * 86400).timeIntervalSince1970
        try transaction {
            let observations = try statement("DELETE FROM encounters WHERE seen < ?")
            defer { sqlite3_finalize(observations) }
            sqlite3_bind_double(observations, 1, expiration); try step(observations)
            let expired = try statement("DELETE FROM records WHERE seen < ?")
            defer { sqlite3_finalize(expired) }
            sqlite3_bind_double(expired, 1, expiration); try step(expired)
            let expiredVisits = try statement("DELETE FROM visits WHERE seen < ?")
            defer { sqlite3_finalize(expiredVisits) }
            sqlite3_bind_double(expiredVisits, 1, expiration); try step(expiredVisits)
            // Expiration is a retention policy, not evidence that capacity was reached.
            let capacity = max(1, limit)
            let count = try statement("SELECT (SELECT COUNT(*) FROM records) + (SELECT COUNT(*) FROM visits)")
            defer { sqlite3_finalize(count) }
            guard sqlite3_step(count) == SQLITE_ROW else { throw Failure.database }
            if sqlite3_column_int64(count, 0) > capacity {
                try recordCleanup(removeOldest(keeping: capacity), now: now)
            }
        }
        // Include the FTS index and SQLite overhead in the physical cap; keep headroom
        // below max_page_count for the rollback journal and the next bounded insert.
        while try fileSize() > budget {
            var removed = 0
            try transaction {
                removed = try removeOldest(keeping: nil)
                try execute("INSERT INTO words(words) VALUES('optimize')")
                try recordCleanup(removed, now: now)
            }
            // Commit each batch so auto-vacuum can shrink the file before measuring it.
            if removed == 0 { break }
        }
    }
    private func removeOldest(keeping: Int?) throws -> Int {
        let order = keeping == nil ? "ORDER BY seen ASC LIMIT 128" : "ORDER BY seen DESC LIMIT -1 OFFSET ?"
        let rows = try statement("SELECT kind,rowid FROM (SELECT 0 AS kind,rowid,seen FROM records UNION ALL SELECT 1,rowid,seen FROM visits) \(order)")
        defer { sqlite3_finalize(rows) }
        if let keeping { sqlite3_bind_int64(rows, 1, Int64(keeping)) }
        var keys: [(Int32, Int64)] = []
        var result = sqlite3_step(rows)
        while result == SQLITE_ROW {
            keys.append((sqlite3_column_int(rows, 0), sqlite3_column_int64(rows, 1)))
            result = sqlite3_step(rows)
        }
        guard result == SQLITE_DONE else { throw Failure.database }
        let records = try statement("DELETE FROM records WHERE rowid=?"), visits = try statement("DELETE FROM visits WHERE rowid=?")
        defer { sqlite3_finalize(records); sqlite3_finalize(visits) }
        for (kind, id) in keys {
            let stmt = kind == 0 ? records : visits
            sqlite3_reset(stmt); sqlite3_bind_int64(stmt, 1, id); try step(stmt)
        }
        return keys.count
    }
    // URL.resourceValues caches file sizes. Recheck after each committed
    // auto-vacuum batch, without reading search-index or visit statistics.
    private func fileSize() throws -> Int64 {
        (try FileManager.default.attributesOfItem(atPath: path.path)[.size] as? NSNumber)?.int64Value ?? 0
    }

    public func stats() throws -> HistoryStats {
        let stmt = try statement("SELECT COUNT(*), SUM(CASE WHEN model IS NULL OR model != ? THEN 1 ELSE 0 END) FROM records")
        defer { sqlite3_finalize(stmt) }; bind(HistoryModel.version, 1, stmt)
        guard sqlite3_step(stmt) == SQLITE_ROW else { throw Failure.database }
        let cleanup = try statement("SELECT removed,last_removed FROM capacity_cleanup WHERE id=1")
        defer { sqlite3_finalize(cleanup) }
        let cleanupStep = sqlite3_step(cleanup)
        guard cleanupStep == SQLITE_ROW || cleanupStep == SQLITE_DONE else { throw Failure.database }
        let notice = cleanupStep == SQLITE_ROW ? HistoryCapacityCleanup(removedCount: Int(sqlite3_column_int64(cleanup, 0)), lastRemovedAt: Date(timeIntervalSince1970: sqlite3_column_double(cleanup, 1))) : nil
        let bytes = try fileSize()
        let visits = try statement("SELECT (SELECT COUNT(*) FROM visits), (SELECT MAX(seen) FROM visits), (SELECT MAX(seen) FROM encounters)")
        defer { sqlite3_finalize(visits) }
        guard sqlite3_step(visits) == SQLITE_ROW else { throw Failure.database }
        let last = sqlite3_column_type(visits, 1) == SQLITE_NULL ? nil : Date(timeIntervalSince1970: sqlite3_column_double(visits, 1))
        let encounter = sqlite3_column_type(visits, 2) == SQLITE_NULL ? nil : Date(timeIntervalSince1970: sqlite3_column_double(visits, 2))
        return HistoryStats(records: Int(sqlite3_column_int(stmt, 0)), bytes: bytes, pending: Int(sqlite3_column_int(stmt, 1)), capacityCleanup: notice, visits: Int(sqlite3_column_int(visits, 0)), lastVisit: last, lastEncounter: encounter)
    }
    public func nextUnindexed() throws -> HistoryRecord? {
        let stmt = try statement("SELECT url,title,text,appearance,seen,image FROM records WHERE model IS NULL OR model != ? ORDER BY seen DESC LIMIT 1")
        defer { sqlite3_finalize(stmt) }; bind(HistoryModel.version, 1, stmt)
        return sqlite3_step(stmt) == SQLITE_ROW ? record(stmt) : nil
    }
    private func record(_ stmt: OpaquePointer) -> HistoryRecord {
        HistoryRecord(url: string(stmt, 0), title: string(stmt, 1), text: string(stmt, 2), appearance: string(stmt, 3), image: data(stmt, 5), seen: Date(timeIntervalSince1970: sqlite3_column_double(stmt, 4)))
    }
    public static func normalized(_ values: [Float]) throws -> [Float] {
        guard values.count == HistoryModel.dimensions, values.allSatisfy(\.isFinite) else { throw Failure.invalidEmbedding }
        let norm = sqrt(values.reduce(Float(0)) { $0 + $1 * $1 })
        guard norm > 0.0001 else { throw Failure.invalidEmbedding }
        return values.map { $0 / norm }
    }
    private static func vectorData(_ values: [Float]?) throws -> Data? {
        guard let values else { return nil }
        return try normalized(values).withUnsafeBytes { Data($0) }
    }
    public func setEmbedding(for record: HistoryRecord, text: [Float], image: [Float]?) throws {
        let textData = try Self.vectorData(text), imageData = try Self.vectorData(image)
        let stmt = try statement("UPDATE records SET embedding=?,image_embedding=?,model=? WHERE id=?")
        defer { sqlite3_finalize(stmt) }
        bind(textData, 1, stmt); bind(imageData, 2, stmt); bind(HistoryModel.version, 3, stmt); bind(record.key, 4, stmt); try step(stmt)
    }
    public func delete(key: String? = nil, host: String? = nil) throws {
        if host == nil, let key { return try delete(visits: [], records: [key]) }
        try transaction {
            if let host {
                let domain = host.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                guard !domain.isEmpty else { return }
                let predicate = " WHERE host=? OR host LIKE ? ESCAPE '\\'"
                let aliases = try statement("UPDATE visits SET typed_host=NULL WHERE typed_host=? OR typed_host LIKE ? ESCAPE '\\'")
                defer { sqlite3_finalize(aliases) }
                bind(domain, 1, aliases); bind("%." + Self.likeLiteral(domain), 2, aliases); try step(aliases)
                for table in ["records", "visits"] {
                    let stmt = try statement("DELETE FROM " + table + predicate)
                    defer { sqlite3_finalize(stmt) }
                    bind(domain, 1, stmt); bind("%." + Self.likeLiteral(domain), 2, stmt)
                    try step(stmt)
                }
            } else {
                try execute("DELETE FROM records; DELETE FROM capacity_cleanup; DELETE FROM visits;")
            }
            try execute("INSERT INTO words(words) VALUES('optimize')")
        }
    }
    public func search(_ query: String, embedding: [Float]?, limit: Int = 20,
                       collection: String? = nil, offset: Int = 0, saved: Bool = false) throws -> [HistoryHit] {
        guard offset >= 0, limit > 0, offset <= Int(Int32.max), limit <= Int(Int32.max) else { throw Failure.invalidRecord }
        // A growing shortlist changes reciprocal ranks as you scroll. Merge all
        // Saved matches by ID first, then load text only for the requested page.
        let candidateLimit = saved && embedding != nil ? Int.max : max(80, offset + limit)
        let scope = collection == nil ? "" : " AND instr(r.appearance, ?2) > 0"
        let query = String(query.prefix(512)).trimmingCharacters(in: .whitespacesAndNewlines)
        if query.isEmpty {
            if saved { try prepareSaved() }
            // SQLite sorts NULL first. Recent imports (including pre-pagination
            // libraries) precede the numbered tail in each collection.
            let tail = saved ? "(SELECT position FROM saved_tail WHERE url=r.url AND collection=COALESCE(?2,'')) ASC, " : ""
            let stmt = try statement("SELECT url,title,text,appearance,seen,image,id FROM records r WHERE 1" + scope + " ORDER BY " + tail + "seen DESC, rowid DESC LIMIT ?1 OFFSET ?3")
            defer { sqlite3_finalize(stmt) }
            sqlite3_bind_int(stmt, 1, Int32(limit))
            if let collection { bind(collection, 2, stmt) }
            sqlite3_bind_int(stmt, 3, Int32(offset))
            var hits: [HistoryHit] = []
            while sqlite3_step(stmt) == SQLITE_ROW { hits.append(HistoryHit(id: string(stmt, 6), record: record(stmt), score: 0)) }
            return hits
        }
        var candidates: [String: (score: Double, seen: Double)] = [:]
        let stops: Set<String> = ["the", "that", "this", "a", "an", "i", "was", "website", "page", "with", "about", "find", "me", "it", "of", "and", "to"]
        let terms = query.lowercased().components(separatedBy: CharacterSet.alphanumerics.inverted).filter { !$0.isEmpty && !stops.contains($0) }.prefix(20)
        if !terms.isEmpty {
            let match = terms.map { "\"" + $0 + "\"" }.joined(separator: " OR ")
            let stmt = try statement("SELECT r.id,r.seen FROM words JOIN records r ON r.rowid=words.rowid WHERE words MATCH ?1" + scope + " ORDER BY bm25(words), r.seen DESC, r.rowid DESC LIMIT ?3")
            defer { sqlite3_finalize(stmt) }; bind(match, 1, stmt)
            if let collection { bind(collection, 2, stmt) }
            sqlite3_bind_int64(stmt, 3, Int64(candidateLimit))
            var rank = 0
            while sqlite3_step(stmt) == SQLITE_ROW {
                rank += 1
                candidates[string(stmt, 0)] = (1 / Double(40 + rank), sqlite3_column_double(stmt, 1))
            }
        }
        if let embedding {
            let queryVector = try Self.normalized(embedding)
            let stmt = try statement("SELECT id,embedding,image_embedding,seen FROM records r WHERE model=?1" + scope)
            defer { sqlite3_finalize(stmt) }; bind(HistoryModel.version, 1, stmt)
            if let collection { bind(collection, 2, stmt) }
            var top: [(id: String, score: Float, seen: Double)] = []
            while sqlite3_step(stmt) == SQLITE_ROW {
                var score: Float = -1
                for column: Int32 in [1, 2] {
                    guard let blob = data(stmt, column), blob.count == HistoryModel.dimensions * MemoryLayout<Float>.size else { continue }
                    var values = [Float](repeating: 0, count: HistoryModel.dimensions)
                    _ = values.withUnsafeMutableBytes { blob.copyBytes(to: $0) }
                    var dot: Float = 0
                    vDSP_dotpr(queryVector, 1, values, 1, &dot, vDSP_Length(values.count))
                    score = max(score, dot)
                }
                if score >= 0.3 { top.append((string(stmt, 0), score, sqlite3_column_double(stmt, 3))) }
            }
            top.sort { $0.score == $1.score ? $0.id < $1.id : $0.score > $1.score }
            for (rank, item) in top.prefix(candidateLimit).enumerated() {
                let contribution = 1.2 / Double(41 + rank)
                candidates[item.id] = (contribution + (candidates[item.id]?.score ?? 0), item.seen)
            }
        }
        let ranked = candidates.sorted {
            if $0.value.score != $1.value.score { return $0.value.score > $1.value.score }
            if $0.value.seen != $1.value.seen { return $0.value.seen > $1.value.seen }
            return $0.key < $1.key
        }
        let row = try statement("SELECT url,title,text,appearance,seen,image FROM records WHERE id=?")
        defer { sqlite3_finalize(row) }
        var urls = Set<String>()
        var hits = [HistoryHit]()
        // Saved already merges identical URLs on import. History can have
        // multiple snapshots, so its offset counts distinct URLs.
        for (id, match) in ranked.dropFirst(saved ? offset : 0) {
            sqlite3_reset(row)
            bind(id, 1, row)
            guard sqlite3_step(row) == SQLITE_ROW else { throw Failure.database }
            if !saved && (!urls.insert(string(row, 0)).inserted || urls.count <= offset) { continue }
            hits.append(HistoryHit(id: id, record: record(row), score: match.score))
            if hits.count == limit { break }
        }
        return hits
    }

    /// A navigation identity is independent of the URL/content hash. Repeated visits
    /// survive deduplication of the much larger captured-content records.
    public func visit(id: String, record: HistoryRecord, typedHost: String? = nil) throws {
        guard UUID(uuidString: id) != nil, let value = record.validated(requireContent: false), value.seen.timeIntervalSince1970.isFinite else { throw Failure.invalidRecord }
        let stmt = try statement("INSERT INTO visits(id,url,title,host,seen,typed_host) VALUES(?,?,?,?,?,?) ON CONFLICT(id) DO UPDATE SET title=excluded.title WHERE visits.url=excluded.url")
        defer { sqlite3_finalize(stmt) }
        bind(id, 1, stmt); bind(value.url, 2, stmt); bind(value.title, 3, stmt)
        bind(URL(string: value.url)?.host?.lowercased() ?? "", 4, stmt)
        sqlite3_bind_double(stmt, 5, value.seen.timeIntervalSince1970)
        if let typedHost { bind(typedHost, 6, stmt) }
        try step(stmt)
    }

    /// Only complete origins. Reopening the most recent URL could replay an
    /// OAuth callback, an old search, or an individual message from an inbox.
    public func sites(matching input: String, days: Int, exclusions: [String]) throws -> [HistoryRecord] {
        let query = input.lowercased()
        guard (2...253).contains(query.count), query.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "-" || $0 == "." }) else { return [] }
        let stmt = try statement("""
            SELECT host, typed_host, count(*), max(seen) FROM visits
            WHERE seen >= ? AND (url = 'https://' || host OR url LIKE 'https://' || host || '/%' OR typed_host IS NOT NULL)
            GROUP BY host, typed_host
            """)
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_double(stmt, 1, Date().addingTimeInterval(-Double(max(1, min(days, 365))) * 86400).timeIntervalSince1970)
        struct Site {
            var host: String
            var visits = 0
            var typed = 0
            var seen = 0.0
        }
        var sites: [String: Site] = [:]
        while sqlite3_step(stmt) == SQLITE_ROW {
            let final = string(stmt, 0), typed = string(stmt, 1)
            guard HistoryPolicy.permits("https://" + final, exclusions: exclusions) else { continue }
            for host in Set([final, typed]) where !host.isEmpty {
                guard HistoryPolicy.permits("https://" + host, exclusions: exclusions) else { continue }
                var site = sites[host] ?? Site(host: host)
                let count = Int(sqlite3_column_int(stmt, 2))
                site.visits += count
                if typed == host { site.typed += count }
                site.seen = max(site.seen, sqlite3_column_double(stmt, 3))
                sites[host] = site
            }
        }
        var matches: [(site: Site, score: Int)] = []
        for site in sites.values {
            let host = site.host.hasPrefix("www.") ? String(site.host.dropFirst(4)) : site.host
            let labels = host.split(separator: ".")
            let score: Int
            if host == query || host.hasPrefix(query + ".") { score = 4 }
            else if host.hasPrefix(query) || site.host.hasPrefix(query) { score = 3 }
            // A recurring service subdomain can be known by its parent initial
            // plus its name, e.g. mail.example.com → email.
            else if labels.count == 3, site.visits >= 2, query.count >= 3,
                    let initial = labels[1].first, (String(initial) + labels[0]).hasPrefix(query) { score = 2 }
            else { continue }
            matches.append((site, score))
        }
        return matches.sorted {
            let a = $0.site, b = $1.site
            if $0.score != $1.score { return $0.score > $1.score }
            if a.typed != b.typed { return a.typed > b.typed }
            if a.visits != b.visits { return a.visits > b.visits }
            if a.seen != b.seen { return a.seen > b.seen }
            return a.host < b.host
        }.prefix(3).map {
            HistoryRecord(url: "https://" + $0.site.host + "/", title: $0.site.host, text: "",
                          seen: Date(timeIntervalSince1970: $0.site.seen))
        }
    }

    public func preview(id: String, data: Data) throws {
        guard data.count <= 64_000 else { throw Failure.invalidRecord }
        let stmt = try statement("UPDATE visits SET preview=? WHERE id=?")
        defer { sqlite3_finalize(stmt) }; bind(data, 1, stmt); bind(id, 2, stmt); try step(stmt)
    }

    public func deleteVisit(id: String) throws {
        try delete(visits: [id], records: [])
    }

    public func delete(visits: [String], records: [String]) throws {
        guard !visits.isEmpty || !records.isEmpty else { return }
        try transaction {
            // Remove associated content only when this was the last recorded visit.
            if !visits.isEmpty {
                let content = try statement("DELETE FROM records WHERE url=(SELECT url FROM visits WHERE id=?1) AND NOT EXISTS(SELECT 1 FROM visits v WHERE v.url=records.url AND v.id!=?1)")
                defer { sqlite3_finalize(content) }
                let visit = try statement("DELETE FROM visits WHERE id=?")
                defer { sqlite3_finalize(visit) }
                for id in visits {
                    sqlite3_reset(content); bind(id, 1, content); try step(content)
                    sqlite3_reset(visit); bind(id, 1, visit); try step(visit)
                }
            }
            if !records.isEmpty {
                // Historic feed cards can have many layout variants for one post.
                let record = try statement("""
                    DELETE FROM records WHERE id=?1 OR url IN (
                      SELECT url FROM records WHERE id=?1 AND
                        (id LIKE 'post:%' OR (host IN ('x.com','www.x.com') AND url GLOB 'https://*/status/[0-9]*'))
                    )
                    """)
                defer { sqlite3_finalize(record) }
                for id in records {
                    sqlite3_reset(record); bind(id, 1, record); try step(record)
                }
                try execute("INSERT INTO words(words) VALUES('optimize')")
            }
        }
    }

    private static func likeLiteral(_ value: String) -> String {
        value.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "%", with: "\\%").replacingOccurrences(of: "_", with: "\\_")
    }

    /// Search individual permalinks independently of visits, including older
    /// X article fragments that predate structured capture. Fetch blobs only
    /// after ranking so a busy feed cannot load its entire image cache.
    public func recall(_ query: RecallQuery, textVector: [Float]? = nil, imageVector: [Float]? = nil,
                       after: Date? = nil, before: Date? = nil, host: String = "", limit: Int = 60) throws -> [HistoryHit] {
        let text = try textVector.map(Self.normalized)
        let visual = try imageVector.map(Self.normalized)
        let terms = query.terms
        let columns = text == nil && visual == nil ? "NULL,NULL" : "embedding,image_embedding"
        let statementSQL = """
        SELECT id,url,title,text,
          CASE WHEN seen < ?2 THEN seen ELSE (SELECT max(e.seen) FROM encounters e WHERE e.id=records.id AND e.seen < ?2) END AS encountered,
          appearance,\(columns),model FROM records
        WHERE (appearance IN ('X post','Feed post','Gmail thread') OR
               (host IN ('x.com','www.x.com') AND url GLOB 'https://*/status/[0-9]*'))
          AND encountered >= ?1 AND (?3='' OR host=?3 OR host LIKE ?4 ESCAPE '\\')
        ORDER BY encountered DESC
        """
        let stmt = try statement(statementSQL)
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_double(stmt, 1, after?.timeIntervalSince1970 ?? -Double.greatestFiniteMagnitude)
        sqlite3_bind_double(stmt, 2, before?.timeIntervalSince1970 ?? Double.greatestFiniteMagnitude)
        bind(host.lowercased(), 3, stmt)
        bind("%." + Self.likeLiteral(host.lowercased()), 4, stmt)
        func similarity(_ vector: [Float]?, column: Int32) -> Double {
            guard let vector, let bytes = data(stmt, column), bytes.count == HistoryModel.dimensions * 4 else { return 0 }
            var values = [Float](repeating: 0, count: HistoryModel.dimensions)
            _ = values.withUnsafeMutableBytes { bytes.copyBytes(to: $0) }
            var score: Float = 0
            vDSP_dotpr(vector, 1, values, 1, &score, vDSP_Length(values.count))
            return Double(score)
        }
        var best = [String: (id: String, score: Double, seen: Double)]()
        var status = sqlite3_step(stmt)
        while status == SQLITE_ROW {
            defer { status = sqlite3_step(stmt) }
            let url = string(stmt, 1)
            let structured = ["X post","Feed post","Gmail thread"].contains(string(stmt, 5))
            let seen = sqlite3_column_double(stmt, 4)
            var score = 0.0
            if !query.isEmpty {
                let haystack = (string(stmt, 2) + " " + string(stmt, 3) + " " + url).lowercased()
                let matches = terms.filter { haystack.contains($0) }.count
                let indexed = string(stmt, 8) == HistoryModel.version
                let concept = indexed ? similarity(text, column: 6) : 0
                let image = indexed ? similarity(visual ?? text, column: 7) : 0
                guard matches > 0 || concept >= 0.30 || image >= 0.30 else { continue }
                score = Double(matches) / Double(max(1, terms.count)) + max(0, concept) + max(0, image) * (visual == nil ? 0.5 : 1.5)
            }
            if structured && !query.isEmpty { score += 0.04 }
            if let previous = best[url], previous.score >= score { continue }
            best[url] = (string(stmt, 0), score, seen)
        }
        guard status == SQLITE_DONE else { throw Failure.database }
        let row = try statement("SELECT url,title,text,appearance,seen,image FROM records WHERE id=?")
        defer { sqlite3_finalize(row) }
        let dates = try statement("SELECT seen FROM encounters WHERE id=? ORDER BY seen DESC LIMIT 12")
        defer { sqlite3_finalize(dates) }
        let ranked = best.values.sorted { $0.score == $1.score ? $0.seen > $1.seen : $0.score > $1.score }
        var hits = [HistoryHit]()
        for hit in ranked.prefix(max(1, min(limit, Self.recordLimit))) {
            sqlite3_reset(row); bind(hit.id, 1, row)
            if sqlite3_step(row) == SQLITE_ROW {
                var post = record(row)
                post.seen = Date(timeIntervalSince1970: hit.seen)
                var result = HistoryHit(id: hit.id, record: post, score: hit.score)
                if post.isPost {
                    sqlite3_reset(dates); bind(hit.id, 1, dates)
                    var encounters = [Date]()
                    while sqlite3_step(dates) == SQLITE_ROW {
                        encounters.append(Date(timeIntervalSince1970: sqlite3_column_double(dates, 0)))
                    }
                    result.encounters = encounters
                }
                hits.append(result)
            }
        }
        return hits
    }

    /// No model is loaded for browsing, date/site filtering, or ordinary text search.
    /// Content captured before visit logging is explicitly returned as saved content.
    public func browse(query: String = "", after: Date? = nil, before: Date? = nil, host: String = "", limit: Int = 60) throws -> [HistoryHit] {
        if let recall = RecallQuery(query) {
            return try self.recall(recall, after: after, before: before, host: host, limit: limit)
        }
        let query = String(query.prefix(512)).trimmingCharacters(in: .whitespacesAndNewlines)
        let terms = query.components(separatedBy: CharacterSet.alphanumerics.inverted).filter { !$0.isEmpty }.prefix(20)
        let match = terms.isEmpty ? "\"\"" : terms.map { "\"\($0)\"*" }.joined(separator: " AND ")
        let stmt = try statement("""
        WITH matches AS MATERIALIZED (
          SELECT r.url, r.seen, snippet(words, 1, '', '', '…', 18) AS passage
          FROM words JOIN records r ON r.rowid=words.rowid WHERE words MATCH ?1
        ),
        matching_urls AS (SELECT url FROM matches),
        items AS (
          SELECT v.id,v.url,v.title,COALESCE((SELECT r.text || char(10) || r.appearance FROM records r WHERE r.url=v.url ORDER BY r.seen DESC LIMIT 1),'') AS text,
            '' AS appearance,v.seen,v.preview AS image,1 AS is_visit,v.host
          FROM visits v
          WHERE ?2='' OR instr(lower(v.title || ' ' || v.url),lower(?2))>0 OR v.url IN matching_urls
          UNION ALL
          SELECT r.id,r.url,r.title,r.text,r.appearance,r.seen,r.image,0,r.host FROM records r
          WHERE NOT EXISTS(SELECT 1 FROM visits v WHERE v.url=r.url)
            AND r.rowid=(SELECT r2.rowid FROM records r2 WHERE r2.url=r.url ORDER BY r2.seen DESC LIMIT 1)
            AND (?2='' OR r.url IN matching_urls OR instr(lower(r.title || ' ' || r.url),lower(?2))>0)
        )
        SELECT url,title,CASE WHEN ?2='' THEN text ELSE COALESCE(
          (SELECT NULLIF(passage,'') FROM matches WHERE matches.url=items.url ORDER BY seen DESC LIMIT 1),text)
          END,appearance,seen,image,id,is_visit FROM items
        WHERE seen>=?3 AND seen<?4
          AND (?5='' OR host=?5 OR host LIKE ?6 ESCAPE '\\')
        ORDER BY seen DESC,id LIMIT ?7
        """)
        defer { sqlite3_finalize(stmt) }
        let host = host.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        bind(match, 1, stmt); bind(query, 2, stmt)
        sqlite3_bind_double(stmt, 3, after?.timeIntervalSince1970 ?? -Double.greatestFiniteMagnitude)
        sqlite3_bind_double(stmt, 4, before?.timeIntervalSince1970 ?? Double.greatestFiniteMagnitude)
        bind(host, 5, stmt); bind("%." + Self.likeLiteral(host), 6, stmt)
        sqlite3_bind_int(stmt, 7, Int32(max(1, min(limit, Self.recordLimit))))
        var values: [HistoryHit] = []
        var result = sqlite3_step(stmt)
        while result == SQLITE_ROW {
            values.append(HistoryHit(id: string(stmt, 6), record: record(stmt), score: 0, isVisit: sqlite3_column_int(stmt, 7) == 1))
            result = sqlite3_step(stmt)
        }
        guard result == SQLITE_DONE else { throw Failure.database }
        return values
    }
}

extension HistoryStore {
    // Only the Saved worker creates these tables, in its separate database.
    // Keep backfill order distinct from the displayed date of first import.
    private func prepareSaved() throws {
        try execute("""
        CREATE TABLE IF NOT EXISTS forgotten (digest TEXT PRIMARY KEY) WITHOUT ROWID;
        CREATE TABLE IF NOT EXISTS saved_tail (
            position INTEGER PRIMARY KEY, url TEXT NOT NULL, collection TEXT NOT NULL, UNIQUE(url,collection));
        """)
    }

    @discardableResult public func archive(_ items: [HistoryRecord], older: Bool = false,
                                          collection: String? = nil) throws -> Int {
        guard items.count <= 160 else { throw Failure.invalidRecord }
        var added = 0
        try transaction {
            try prepareSaved()
            let ignored = try statement("SELECT 1 FROM forgotten WHERE digest=?")
            defer { sqlite3_finalize(ignored) }
            let lookup = try statement("SELECT url,title,text,appearance,seen,image,id FROM records WHERE url=? LIMIT 1")
            defer { sqlite3_finalize(lookup) }
            let remove = try statement("DELETE FROM records WHERE id=?")
            defer { sqlite3_finalize(remove) }
            let append = try statement("INSERT OR IGNORE INTO saved_tail(url,collection) VALUES(?,?)")
            defer { sqlite3_finalize(append) }
            func appendToTail(_ url: String, _ scope: String) throws {
                sqlite3_reset(append)
                bind(url, 1, append)
                bind(scope, 2, append)
                try step(append)
            }
            // Regular sync is newest first per source. Once it overlaps the
            // archive, unseen rows below that point fill an older gap.
            var overlaps = Set<String>()
            for item in items {
                guard item.validated() != nil, item.seen.timeIntervalSince1970.isFinite else { throw Failure.invalidRecord }
                sqlite3_reset(ignored)
                bind(HistoryRecord.digest(item.url), 1, ignored)
                switch sqlite3_step(ignored) {
                case SQLITE_ROW: continue
                case SQLITE_DONE: break
                default: throw Failure.database
                }
                var merged = item
                sqlite3_reset(lookup)
                bind(item.url, 1, lookup)
                switch sqlite3_step(lookup) {
                case SQLITE_ROW:
                    let old = record(lookup)
                    let previous = Set(old.appearance.components(separatedBy: " · "))
                    let labels = previous.union(item.appearance.components(separatedBy: " · "))
                    let known = previous == labels
                    if known { overlaps.insert(item.appearance) }
                    merged.appearance = labels.sorted().joined(separator: " · ")
                    if !known && (older || overlaps.contains(item.appearance)) {
                        // A known like can be a newly discovered bookmark, or vice versa.
                        try appendToTail(item.url, item.appearance)
                        if collection == item.appearance { added += 1 }
                    }
                    merged.seen = old.seen
                    if merged.text.isEmpty { merged.text = old.text }
                    if old == merged { continue }
                    let id = string(lookup, 6)
                    sqlite3_reset(lookup)
                    sqlite3_reset(remove)
                    bind(id, 1, remove)
                    try step(remove)
                case SQLITE_DONE:
                    added += 1
                    if older || overlaps.contains(item.appearance) {
                        try appendToTail(item.url, "")
                        try appendToTail(item.url, item.appearance)
                    }
                default: throw Failure.database
                }
                try ingest(merged)
            }
        }
        return added
    }

    public func forgetSaved(url: String) throws {
        try transaction {
            try prepareSaved()
            let insert = try statement("INSERT OR IGNORE INTO forgotten VALUES(?)")
            defer { sqlite3_finalize(insert) }
            bind(HistoryRecord.digest(url), 1, insert)
            try step(insert)
            let remove = try statement("DELETE FROM records WHERE url=?")
            defer { sqlite3_finalize(remove) }
            bind(url, 1, remove)
            try step(remove)
            let tail = try statement("DELETE FROM saved_tail WHERE url=?")
            defer { sqlite3_finalize(tail) }
            bind(url, 1, tail)
            try step(tail)
        }
    }

    public func eraseSaved() throws {
        try transaction {
            try execute("DELETE FROM records; DROP TABLE IF EXISTS forgotten; DROP TABLE IF EXISTS saved_tail; INSERT INTO words(words) VALUES('rebuild')")
        }
    }
}

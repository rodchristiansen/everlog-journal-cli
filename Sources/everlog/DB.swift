// SQLite reader for the Hummingbird (Everlog) database.
//
// All operations are read-only. The live DB is copied to /tmp/ before
// querying to avoid WAL/lock conflicts with the running Everlog.app.
// We bind the system sqlite3 (linked in Package.swift) — no dependency.

import Foundation
import SQLite3

// SQLite expects these C bind destructors at non-static memory addresses.
let SQLITE_TRANSIENT = unsafeBitCast(OpaquePointer(bitPattern: -1), to: sqlite3_destructor_type.self)

enum DBError: Error, CustomStringConvertible {
    case databaseMissing(URL)
    case openFailed(String)
    case prepareFailed(String)

    var description: String {
        switch self {
        case .databaseMissing(let url):
            return """
            Everlog database not found at \(url.path).
            Is Everlog installed and has it synced at least once on this Mac?
            """
        case .openFailed(let msg): return "Could not open SQLite: \(msg)"
        case .prepareFailed(let msg): return "SQLite prepare failed: \(msg)"
        }
    }
}

// Foundation's Date(timeIntervalSinceReferenceDate:) already uses the Cocoa
// epoch (2001-01-01) — same units as Hummingbird's ZDATE columns. No offset
// needed, unlike the Python port.

enum DB {
    static var groupContainer: URL {
        if let override = ProcessInfo.processInfo.environment["EVERLOG_GROUP_CONTAINER"] {
            return URL(fileURLWithPath: override)
        }
        return FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Group Containers/group.hummingbird", isDirectory: true)
    }

    static var snapshotPath: URL {
        if let override = ProcessInfo.processInfo.environment["EVERLOG_DB"] {
            return URL(fileURLWithPath: override)
        }
        return URL(fileURLWithPath: "/tmp/everlog-ro.sqlite")
    }

    /// Copy the live SQLite (and WAL/SHM sidecars) to a /tmp/ working file,
    /// then open it read-only.
    static func open() throws -> OpaquePointer {
        let src = groupContainer.appendingPathComponent("Hummingbird.sqlite")
        guard FileManager.default.fileExists(atPath: src.path) else {
            throw DBError.databaseMissing(src)
        }

        let dst = snapshotPath
        let fm = FileManager.default
        try? fm.removeItem(at: dst)
        try fm.copyItem(at: src, to: dst)
        for ext in ["-wal", "-shm"] {
            let s = URL(fileURLWithPath: src.path + ext)
            let d = URL(fileURLWithPath: dst.path + ext)
            if fm.fileExists(atPath: s.path) {
                try? fm.removeItem(at: d)
                try? fm.copyItem(at: s, to: d)
            }
        }
        // Entries can be sensitive — tighten perms on the copy
        try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: dst.path)

        var db: OpaquePointer?
        let flags = SQLITE_OPEN_READONLY
        guard sqlite3_open_v2(dst.path, &db, flags, nil) == SQLITE_OK, let handle = db else {
            let msg = db.flatMap { String(cString: sqlite3_errmsg($0)) } ?? "unknown"
            sqlite3_close(db)
            throw DBError.openFailed(msg)
        }
        return handle
    }

    static func close(_ db: OpaquePointer) {
        sqlite3_close(db)
    }

    /// Open the live database directly (no snapshot copy). Used by `everlog watch`
    /// for low-overhead polling. SQLite WAL mode lets us read concurrently while
    /// Everlog writes — each query starts a fresh read transaction.
    static func openLive() throws -> OpaquePointer {
        let src = groupContainer.appendingPathComponent("Hummingbird.sqlite")
        guard FileManager.default.fileExists(atPath: src.path) else {
            throw DBError.databaseMissing(src)
        }
        var db: OpaquePointer?
        let flags = SQLITE_OPEN_READONLY
        guard sqlite3_open_v2(src.path, &db, flags, nil) == SQLITE_OK, let handle = db else {
            let msg = db.flatMap { String(cString: sqlite3_errmsg($0)) } ?? "unknown"
            sqlite3_close(db)
            throw DBError.openFailed(msg)
        }
        return handle
    }
}

// MARK: - Statement helper

final class Statement {
    private var stmt: OpaquePointer?
    private let db: OpaquePointer

    init(_ db: OpaquePointer, _ sql: String) throws {
        self.db = db
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw DBError.prepareFailed(String(cString: sqlite3_errmsg(db)))
        }
    }

    deinit {
        sqlite3_finalize(stmt)
    }

    @discardableResult
    func bind(_ index: Int32, _ value: String) -> Self {
        sqlite3_bind_text(stmt, index, value, -1, SQLITE_TRANSIENT)
        return self
    }

    @discardableResult
    func bind(_ index: Int32, _ value: Int) -> Self {
        sqlite3_bind_int64(stmt, index, Int64(value))
        return self
    }

    @discardableResult
    func bind(_ index: Int32, _ value: Double) -> Self {
        sqlite3_bind_double(stmt, index, value)
        return self
    }

    func step() -> Bool {
        sqlite3_step(stmt) == SQLITE_ROW
    }

    func text(_ col: Int32) -> String? {
        guard let cstr = sqlite3_column_text(stmt, col) else { return nil }
        return String(cString: cstr)
    }

    func int(_ col: Int32) -> Int64 {
        sqlite3_column_int64(stmt, col)
    }

    func double(_ col: Int32) -> Double {
        sqlite3_column_double(stmt, col)
    }

    func isNull(_ col: Int32) -> Bool {
        sqlite3_column_type(stmt, col) == SQLITE_NULL
    }
}

// MARK: - Queries

extension DB {
    static func listJournals(_ db: OpaquePointer) throws -> [Journal] {
        let sql = """
        SELECT j.ZNAME, COUNT(e.Z_PK)
        FROM ZJOURNAL j
        LEFT JOIN ZENTRY e ON e.ZJOURNAL = j.Z_PK AND e.ZISTRASHED = 0
        WHERE j.ZISHIDDEN = 0
        GROUP BY j.ZNAME
        ORDER BY 2 DESC
        """
        let stmt = try Statement(db, sql)
        var out: [Journal] = []
        while stmt.step() {
            out.append(Journal(name: stmt.text(0) ?? "", count: Int(stmt.int(1))))
        }
        return out
    }

    // MARK: - Entry ↔ tag join table

    /// Core Data names the many-to-many table and its columns after entity numbers
    /// (`Z_17TAGS`, `Z_17ENTRIES1`, `Z_22TAGS`), and those numbers shift whenever an
    /// Everlog update adds an entity. Hardcoding them broke every tag query the day
    /// Tag moved from 22 to 25, so read them from the store each time instead.
    struct TagJoin {
        let table: String
        let entry: String
        let tag: String
    }

    static func tagJoin(_ db: OpaquePointer) throws -> TagJoin {
        func ent(_ name: String) throws -> Int64 {
            let stmt = try Statement(db, "SELECT Z_ENT FROM Z_PRIMARYKEY WHERE Z_NAME = ?1").bind(1, name)
            guard stmt.step() else { throw DBError.prepareFailed("no \(name) entity in Z_PRIMARYKEY") }
            return stmt.int(0)
        }
        let entry = try ent("Entry")
        let tag = try ent("Tag")
        let table = "Z_\(entry)TAGS"
        let cols = try Statement(db, "SELECT name FROM pragma_table_info(?1)").bind(1, table)
        var entryCol: String?
        var tagCol: String?
        while cols.step() {
            guard let name = cols.text(0) else { continue }
            if name.hasPrefix("Z_\(entry)ENTRIES") { entryCol = name }
            if name == "Z_\(tag)TAGS" { tagCol = name }
        }
        guard let e = entryCol, let t = tagCol else {
            throw DBError.prepareFailed("unexpected columns in \(table)")
        }
        return TagJoin(table: table, entry: e, tag: t)
    }

    static func listTags(_ db: OpaquePointer) throws -> [Tag] {
        let tj = try tagJoin(db)
        let sql = """
        SELECT t.ZTITLE, COUNT(j.\(tj.entry))
        FROM ZTAG t
        LEFT JOIN \(tj.table) j ON j.\(tj.tag) = t.Z_PK
        GROUP BY t.ZTITLE
        ORDER BY 2 DESC
        """
        let stmt = try Statement(db, sql)
        var out: [Tag] = []
        while stmt.step() {
            out.append(Tag(name: stmt.text(0) ?? "", count: Int(stmt.int(1))))
        }
        return out
    }

    static func showJournal(
        _ db: OpaquePointer,
        journal: String,
        limit: Int,
        from: Double? = nil,
        to: Double? = nil
    ) throws -> [Entry] {
        var sql = """
        SELECT e.ZIDENTIFIER, e.ZDATE, j.ZNAME, e.ZWORDCOUNT, substr(e.ZTEXT, 1, 200)
        FROM ZENTRY e
        JOIN ZJOURNAL j ON j.Z_PK = e.ZJOURNAL
        WHERE j.ZNAME = ?1 AND e.ZISTRASHED = 0
        """
        var idx: Int32 = 2
        var fromIdx: Int32 = 0
        var toIdx: Int32 = 0
        if from != nil { sql += " AND e.ZDATE >= ?\(idx)"; fromIdx = idx; idx += 1 }
        if to != nil { sql += " AND e.ZDATE <= ?\(idx)"; toIdx = idx; idx += 1 }
        sql += " ORDER BY e.ZDATE DESC LIMIT ?\(idx)"
        let limitIdx = idx
        let stmt = try Statement(db, sql).bind(1, journal)
        if let f = from { stmt.bind(fromIdx, f) }
        if let t = to { stmt.bind(toIdx, t) }
        stmt.bind(limitIdx, limit)
        return try withTags(db, collectEntries(stmt))
    }

    static func search(
        _ db: OpaquePointer,
        query: String,
        journal: String?,
        tag: String?,
        limit: Int,
        from: Double? = nil,
        to: Double? = nil
    ) throws -> [Entry] {
        var sql = """
        SELECT DISTINCT e.ZIDENTIFIER, e.ZDATE, j.ZNAME, e.ZWORDCOUNT, substr(e.ZTEXT, 1, 200)
        FROM ZENTRY e
        JOIN ZJOURNAL j ON j.Z_PK = e.ZJOURNAL
        """
        var bindIdx: Int32 = 1
        var tagBind: Int32 = 0
        var queryBind: Int32 = 0
        var journalBind: Int32 = 0
        if tag != nil {
            let tj = try tagJoin(db)
            sql += " JOIN \(tj.table) jt ON jt.\(tj.entry) = e.Z_PK"
            sql += " JOIN ZTAG t ON t.Z_PK = jt.\(tj.tag) AND t.ZTITLE = ?\(bindIdx)"
            tagBind = bindIdx
            bindIdx += 1
        }
        sql += " WHERE e.ZISTRASHED = 0 AND e.ZTEXT LIKE ?\(bindIdx)"
        queryBind = bindIdx
        bindIdx += 1
        if journal != nil {
            sql += " AND j.ZNAME = ?\(bindIdx)"
            journalBind = bindIdx
            bindIdx += 1
        }
        var fromBind: Int32 = 0
        var toBind: Int32 = 0
        if from != nil { sql += " AND e.ZDATE >= ?\(bindIdx)"; fromBind = bindIdx; bindIdx += 1 }
        if to != nil { sql += " AND e.ZDATE <= ?\(bindIdx)"; toBind = bindIdx; bindIdx += 1 }
        sql += " ORDER BY e.ZDATE DESC LIMIT ?\(bindIdx)"
        let limitBind = bindIdx

        let stmt = try Statement(db, sql)
        if let t = tag { stmt.bind(tagBind, t) }
        stmt.bind(queryBind, "%\(query)%")
        if let j = journal { stmt.bind(journalBind, j) }
        if let f = from { stmt.bind(fromBind, f) }
        if let t = to { stmt.bind(toBind, t) }
        stmt.bind(limitBind, limit)
        return try withTags(db, collectEntries(stmt))
    }

    static func readEntry(_ db: OpaquePointer, identifierPrefix: String) throws -> Entry? {
        // Allow short prefix matching, like git short SHA
        let sql = """
        SELECT e.ZIDENTIFIER, e.ZDATE, j.ZNAME, e.ZWORDCOUNT, e.ZTEXT,
               e.ZLATITUDE, e.ZLONGITUDE, e.ZISBOOKMARKED
        FROM ZENTRY e
        JOIN ZJOURNAL j ON j.Z_PK = e.ZJOURNAL
        WHERE e.ZIDENTIFIER LIKE ?1 AND e.ZISTRASHED = 0
        LIMIT 1
        """
        let stmt = try Statement(db, sql).bind(1, "\(identifierPrefix)%")
        guard stmt.step() else { return nil }
        let ident = stmt.text(0) ?? ""
        let date = stmt.double(1)
        let journal = stmt.text(2) ?? ""
        let wc = Int(stmt.int(3))
        let text = stmt.text(4) ?? ""
        let lat = stmt.isNull(5) ? nil : stmt.double(5)
        let lng = stmt.isNull(6) ? nil : stmt.double(6)
        let bookmarked = stmt.int(7) == 1

        // Load tags
        let tj = try tagJoin(db)
        let tagSql = """
        SELECT t.ZTITLE
        FROM \(tj.table) j
        JOIN ZTAG t ON t.Z_PK = j.\(tj.tag)
        JOIN ZENTRY e ON e.Z_PK = j.\(tj.entry)
        WHERE e.ZIDENTIFIER = ?1
        """
        let tagStmt = try Statement(db, tagSql).bind(1, ident)
        var tags: [String] = []
        while tagStmt.step() {
            if let t = tagStmt.text(0) { tags.append(t) }
        }

        let location: Entry.Location? = (lat != nil && lng != nil)
            ? .init(lat: lat!, lng: lng!) : nil

        return Entry(
            identifier: ident,
            date: cocoaToISO(date),
            journal: journal,
            wordcount: wc,
            preview: nil,
            text: text,
            tags: tags,
            location: location,
            bookmarked: bookmarked
        )
    }

    static func onThisDay(_ db: OpaquePointer) throws -> [Entry] {
        // Match month-day in the user's local timezone
        let formatter = DateFormatter()
        formatter.dateFormat = "MM-dd"
        formatter.timeZone = .current
        let today = formatter.string(from: Date())

        // ZDATE is Cocoa-epoch seconds (matches Date.timeIntervalSinceReferenceDate).
        // Convert to Unix via +978307200 inside SQLite for the date() formatter.
        let sql = """
        SELECT e.ZIDENTIFIER, e.ZDATE, j.ZNAME, e.ZWORDCOUNT, substr(e.ZTEXT, 1, 200)
        FROM ZENTRY e
        JOIN ZJOURNAL j ON j.Z_PK = e.ZJOURNAL
        WHERE e.ZISTRASHED = 0
          AND strftime('%m-%d', datetime(e.ZDATE + 978307200, 'unixepoch')) = ?1
        ORDER BY e.ZDATE DESC
        """
        let stmt = try Statement(db, sql).bind(1, today)
        return try withTags(db, collectEntries(stmt))
    }

    static func allEntries(
        _ db: OpaquePointer,
        journal: String? = nil,
        includingTrashed: Bool = false,
        from: Double? = nil,
        to: Double? = nil
    ) throws -> [Entry] {
        var sql = """
        SELECT e.ZIDENTIFIER, e.ZDATE, j.ZNAME, e.ZWORDCOUNT, e.ZTEXT,
               e.ZLATITUDE, e.ZLONGITUDE, e.ZISBOOKMARKED, e.Z_PK
        FROM ZENTRY e
        JOIN ZJOURNAL j ON j.Z_PK = e.ZJOURNAL
        """
        var conds: [String] = []
        var binds: [(Int32, Any)] = []
        var idx: Int32 = 1
        if !includingTrashed { conds.append("e.ZISTRASHED = 0") }
        if let j = journal {
            conds.append("j.ZNAME = ?\(idx)")
            binds.append((idx, j)); idx += 1
        }
        if let f = from {
            conds.append("e.ZDATE >= ?\(idx)")
            binds.append((idx, f)); idx += 1
        }
        if let t = to {
            conds.append("e.ZDATE <= ?\(idx)")
            binds.append((idx, t)); idx += 1
        }
        if !conds.isEmpty { sql += " WHERE " + conds.joined(separator: " AND ") }
        sql += " ORDER BY e.ZDATE ASC"

        let stmt = try Statement(db, sql)
        for (i, v) in binds {
            if let s = v as? String { stmt.bind(i, s) }
            else if let d = v as? Double { stmt.bind(i, d) }
        }

        var entries: [Entry] = []
        var pks: [String: Int64] = [:]
        while stmt.step() {
            let ident = stmt.text(0) ?? ""
            let lat = stmt.isNull(5) ? nil : stmt.double(5)
            let lng = stmt.isNull(6) ? nil : stmt.double(6)
            let loc: Entry.Location? = (lat != nil && lng != nil) ? .init(lat: lat!, lng: lng!) : nil
            entries.append(Entry(
                identifier: ident,
                date: cocoaToISO(stmt.double(1)),
                journal: stmt.text(2) ?? "",
                wordcount: Int(stmt.int(3)),
                preview: nil,
                text: stmt.text(4),
                tags: [],
                location: loc,
                bookmarked: stmt.int(7) == 1
            ))
            pks[ident] = stmt.int(8)
        }

        // Bulk-load tags per entry (one query, then group)
        let tj = try tagJoin(db)
        let tagSql = """
        SELECT e.ZIDENTIFIER, t.ZTITLE
        FROM \(tj.table) j
        JOIN ZTAG t ON t.Z_PK = j.\(tj.tag)
        JOIN ZENTRY e ON e.Z_PK = j.\(tj.entry)
        """
        let tagStmt = try Statement(db, tagSql)
        var tagsByEntry: [String: [String]] = [:]
        while tagStmt.step() {
            guard let id = tagStmt.text(0), let tag = tagStmt.text(1) else { continue }
            tagsByEntry[id, default: []].append(tag)
        }

        // Re-emit with tags filled in (Entry is a struct, so build new array)
        return entries.map { e in
            Entry(
                identifier: e.identifier,
                date: e.date,
                journal: e.journal,
                wordcount: e.wordcount,
                preview: e.preview,
                text: e.text,
                tags: (tagsByEntry[e.identifier] ?? []).sorted(),
                location: e.location,
                bookmarked: e.bookmarked
            )
        }
    }

    static func randomEntry(_ db: OpaquePointer, journal: String?) throws -> Entry? {
        var sql = """
        SELECT e.ZIDENTIFIER, e.ZDATE, j.ZNAME, e.ZWORDCOUNT, substr(e.ZTEXT, 1, 400)
        FROM ZENTRY e
        JOIN ZJOURNAL j ON j.Z_PK = e.ZJOURNAL
        WHERE e.ZISTRASHED = 0 AND e.ZTEXT IS NOT NULL AND length(e.ZTEXT) > 50
        """
        if journal != nil {
            sql += " AND j.ZNAME = ?1"
        }
        sql += " ORDER BY RANDOM() LIMIT 1"
        let stmt = try Statement(db, sql)
        if let j = journal { stmt.bind(1, j) }
        guard stmt.step() else { return nil }
        let entry = Entry(
            identifier: stmt.text(0) ?? "",
            date: cocoaToISO(stmt.double(1)),
            journal: stmt.text(2) ?? "",
            wordcount: Int(stmt.int(3)),
            preview: stmt.text(4),
            text: nil,
            tags: [],
            location: nil,
            bookmarked: false
        )
        return try withTags(db, [entry]).first
    }

    // MARK: - helpers

    private static func collectEntries(_ stmt: Statement) -> [Entry] {
        var out: [Entry] = []
        while stmt.step() {
            out.append(Entry(
                identifier: stmt.text(0) ?? "",
                date: cocoaToISO(stmt.double(1)),
                journal: stmt.text(2) ?? "",
                wordcount: Int(stmt.int(3)),
                preview: stmt.text(4),
                text: nil,
                tags: [],
                location: nil,
                bookmarked: false
            ))
        }
        return out
    }

    /// The same entries with their tags filled in, sorted by title. The list queries select
    /// only the entry's own columns, so without this every listed entry reports no tags.
    static func withTags(_ db: OpaquePointer, _ entries: [Entry]) throws -> [Entry] {
        let ids = entries.map(\.identifier).filter { !$0.isEmpty }
        guard !ids.isEmpty else { return entries }
        let tj = try tagJoin(db)
        var tagsByEntry: [String: [String]] = [:]
        // SQLite caps the variables in one statement, so ask in batches.
        for start in stride(from: 0, to: ids.count, by: 400) {
            let batch = Array(ids[start..<min(start + 400, ids.count)])
            let marks = (1...batch.count).map { "?\($0)" }.joined(separator: ", ")
            let stmt = try Statement(db, """
            SELECT e.ZIDENTIFIER, t.ZTITLE
            FROM \(tj.table) j
            JOIN ZTAG t ON t.Z_PK = j.\(tj.tag)
            JOIN ZENTRY e ON e.Z_PK = j.\(tj.entry)
            WHERE e.ZIDENTIFIER IN (\(marks))
            """)
            for (i, id) in batch.enumerated() { stmt.bind(Int32(i + 1), id) }
            while stmt.step() {
                guard let id = stmt.text(0), let tag = stmt.text(1) else { continue }
                tagsByEntry[id, default: []].append(tag)
            }
        }
        return entries.map { e in
            Entry(
                identifier: e.identifier,
                date: e.date,
                journal: e.journal,
                wordcount: e.wordcount,
                preview: e.preview,
                text: e.text,
                tags: (tagsByEntry[e.identifier] ?? []).sorted(),
                location: e.location,
                bookmarked: e.bookmarked
            )
        }
    }

    // MARK: - Watch support

    static func maxEntryPK(_ db: OpaquePointer) throws -> Int64 {
        let stmt = try Statement(db, "SELECT COALESCE(MAX(Z_PK), 0) FROM ZENTRY WHERE ZISTRASHED = 0")
        guard stmt.step() else { return 0 }
        return stmt.int(0)
    }

    /// Returns entries with `Z_PK > pk`, oldest-first, suitable for tailing. Each tuple
    /// pairs the user-facing Entry with its internal Z_PK so the caller can advance
    /// `lastSeen` across polls.
    static func entriesAfterWithPKs(
        _ db: OpaquePointer,
        pk: Int64,
        journal: String? = nil
    ) throws -> [(Entry, Int64)] {
        var sql = """
        SELECT e.ZIDENTIFIER, e.ZDATE, j.ZNAME, e.ZWORDCOUNT, e.ZTEXT,
               e.ZLATITUDE, e.ZLONGITUDE, e.ZISBOOKMARKED, e.Z_PK
        FROM ZENTRY e
        JOIN ZJOURNAL j ON j.Z_PK = e.ZJOURNAL
        WHERE e.ZISTRASHED = 0 AND e.Z_PK > ?1
        """
        if journal != nil { sql += " AND j.ZNAME = ?2" }
        sql += " ORDER BY e.Z_PK ASC"

        let stmt = try Statement(db, sql).bind(1, Int(pk))
        if let j = journal { stmt.bind(2, j) }

        var out: [(Entry, Int64)] = []
        while stmt.step() {
            let ident = stmt.text(0) ?? ""
            let lat = stmt.isNull(5) ? nil : stmt.double(5)
            let lng = stmt.isNull(6) ? nil : stmt.double(6)
            let loc: Entry.Location? = (lat != nil && lng != nil) ? .init(lat: lat!, lng: lng!) : nil
            let entry = Entry(
                identifier: ident,
                date: cocoaToISO(stmt.double(1)),
                journal: stmt.text(2) ?? "",
                wordcount: Int(stmt.int(3)),
                preview: nil,
                text: stmt.text(4),
                tags: [],
                location: loc,
                bookmarked: stmt.int(7) == 1
            )
            out.append((entry, stmt.int(8)))
        }
        return out
    }

    static func cocoaToISO(_ cocoaTimestamp: Double) -> String {
        let date = Date(timeIntervalSinceReferenceDate: cocoaTimestamp)
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.string(from: date)
    }

    // MARK: - Stats

    /// Aggregate stats: counts, wordsum, distinct days, and current/longest streak.
    /// Streaks are computed in Swift from the distinct list of local-date strings.
    static func stats(
        _ db: OpaquePointer,
        journal: String?,
        tag: String?,
        from: Double?,
        to: Double?
    ) throws -> StatsResult {
        // Base SQL fragment shared by aggregate + distinct-days queries.
        var join = "FROM ZENTRY e JOIN ZJOURNAL j ON j.Z_PK = e.ZJOURNAL"
        if tag != nil {
            let tj = try tagJoin(db)
            join += " JOIN \(tj.table) jt ON jt.\(tj.entry) = e.Z_PK"
            join += " JOIN ZTAG t ON t.Z_PK = jt.\(tj.tag)"
        }
        var conds = ["e.ZISTRASHED = 0"]
        var bindOrder: [(String, Any)] = []
        if let j = journal { conds.append("j.ZNAME = ?"); bindOrder.append(("j", j)) }
        if let t = tag { conds.append("t.ZTITLE = ?"); bindOrder.append(("t", t)) }
        if let f = from { conds.append("e.ZDATE >= ?"); bindOrder.append(("f", f)) }
        if let t = to { conds.append("e.ZDATE <= ?"); bindOrder.append(("to", t)) }
        let whereSQL = " WHERE " + conds.joined(separator: " AND ")

        // Aggregate query
        let aggSQL = "SELECT COUNT(*), COALESCE(SUM(e.ZWORDCOUNT), 0) " + join + whereSQL
        let agg = try Statement(db, indexedPlaceholders(aggSQL))
        bindAll(agg, bindOrder)
        var totalEntries = 0
        var totalWords = 0
        if agg.step() {
            totalEntries = Int(agg.int(0))
            totalWords = Int(agg.int(1))
        }

        // Distinct local-date days
        let daysSQL = "SELECT DISTINCT date(e.ZDATE + 978307200, 'unixepoch', 'localtime') " + join + whereSQL + " ORDER BY 1"
        let daysStmt = try Statement(db, indexedPlaceholders(daysSQL))
        bindAll(daysStmt, bindOrder)
        var days: [String] = []
        while daysStmt.step() {
            if let d = daysStmt.text(0) { days.append(d) }
        }

        let streaks = computeStreaks(days: days)

        return StatsResult(
            totalEntries: totalEntries,
            totalWords: totalWords,
            daysWritten: days.count,
            currentStreak: streaks.current,
            longestStreak: streaks.longest,
            longestStreakStart: streaks.longestStart,
            longestStreakEnd: streaks.longestEnd,
            firstEntryDate: days.first,
            lastEntryDate: days.last,
            filter: StatsFilter(
                journal: journal,
                tag: tag,
                from: from.map(localDay),
                to: to.map(localDay)
            )
        )
    }

    private static func localDay(_ cocoa: Double) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.calendar = Calendar(identifier: .gregorian)
        f.dateFormat = "yyyy-MM-dd"
        return f.string(from: Date(timeIntervalSinceReferenceDate: cocoa))
    }

    // Rewrite "?" placeholders to "?1", "?2", … so each binds to its positional argument.
    private static func indexedPlaceholders(_ sql: String) -> String {
        var out = ""
        var idx = 1
        for ch in sql {
            if ch == "?" { out += "?\(idx)"; idx += 1 } else { out.append(ch) }
        }
        return out
    }

    private static func bindAll(_ stmt: Statement, _ binds: [(String, Any)]) {
        for (i, pair) in binds.enumerated() {
            let pos = Int32(i + 1)
            if let s = pair.1 as? String { stmt.bind(pos, s) }
            else if let d = pair.1 as? Double { stmt.bind(pos, d) }
        }
    }

    private static func computeStreaks(days: [String]) -> (current: Int, longest: Int, longestStart: String?, longestEnd: String?) {
        guard !days.isEmpty else { return (0, 0, nil, nil) }
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd"
        f.timeZone = .current
        f.locale = Locale(identifier: "en_US_POSIX")
        let parsed: [Date] = days.compactMap { f.date(from: $0) }
        guard !parsed.isEmpty else { return (0, 0, nil, nil) }

        let cal = Calendar(identifier: .gregorian)
        var longest = 1
        var longestStartIdx = 0
        var longestEndIdx = 0
        var runStart = 0
        var runLen = 1
        for i in 1..<parsed.count {
            let prev = parsed[i - 1]
            let cur = parsed[i]
            let comps = cal.dateComponents([.day], from: prev, to: cur)
            if comps.day == 1 {
                runLen += 1
            } else {
                runLen = 1
                runStart = i
            }
            if runLen > longest {
                longest = runLen
                longestStartIdx = runStart
                longestEndIdx = i
            }
        }

        // Current streak: count back from today (or most recent day if older than today).
        let today = cal.startOfDay(for: Date())
        var current = 0
        let last = parsed[parsed.count - 1]
        let daysSinceLast = cal.dateComponents([.day], from: cal.startOfDay(for: last), to: today).day ?? 0
        if daysSinceLast <= 1 {
            current = 1
            var i = parsed.count - 1
            while i > 0 {
                let prev = parsed[i - 1]
                if cal.dateComponents([.day], from: prev, to: parsed[i]).day == 1 {
                    current += 1
                    i -= 1
                } else { break }
            }
        }

        return (current, longest, days[longestStartIdx], days[longestEndIdx])
    }
}

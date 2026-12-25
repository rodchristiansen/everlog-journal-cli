import XCTest
@testable import everlog

final class DBTests: XCTestCase {
    /// Smoke-test the DB layer against the real Hummingbird SQLite.
    /// Skips silently if Everlog isn't installed on the host (e.g. CI).
    func testListJournalsSmoke() throws {
        let db: OpaquePointer
        do {
            db = try DB.open()
        } catch DBError.databaseMissing {
            throw XCTSkip("Hummingbird DB not present on this machine.")
        }
        defer { DB.close(db) }

        let rows = try DB.listJournals(db)
        // We just check the call succeeds and returns coherent shape.
        if !rows.isEmpty {
            XCTAssertFalse(rows[0].name.isEmpty)
            XCTAssertGreaterThanOrEqual(rows[0].count, 0)
        }
    }

    /// A listed entry carries the same tags as the full read of that entry.
    /// Skips if Everlog isn't installed, or if no listed entry has a tag.
    func testListedEntriesCarryTheirTags() throws {
        let db: OpaquePointer
        do {
            db = try DB.open()
        } catch DBError.databaseMissing {
            throw XCTSkip("Hummingbird DB not present on this machine.")
        }
        defer { DB.close(db) }

        var checked = 0
        for journal in try DB.listJournals(db) {
            for listed in try DB.showJournal(db, journal: journal.name, limit: 20) {
                guard let full = try DB.readEntry(db, identifierPrefix: listed.identifier) else { continue }
                XCTAssertEqual(listed.tags, full.tags.sorted(), "tags differ for \(listed.identifier)")
                if !full.tags.isEmpty { checked += 1 }
            }
        }
        if checked == 0 { throw XCTSkip("No tagged entry among the newest of each journal.") }
    }

    func testWithTagsLeavesAnEmptyListAlone() throws {
        let db: OpaquePointer
        do {
            db = try DB.open()
        } catch DBError.databaseMissing {
            throw XCTSkip("Hummingbird DB not present on this machine.")
        }
        defer { DB.close(db) }
        XCTAssertTrue(try DB.withTags(db, []).isEmpty)
    }

    func testCocoaToISOIsAtEpoch() {
        // Cocoa epoch is 2001-01-01 UTC
        let iso = DB.cocoaToISO(0)
        XCTAssertTrue(iso.hasPrefix("2001-01-01"), "got \(iso)")
    }
}

import SQLite3
import XCTest
@testable import everlog

/// Statistics and date filters, on a small database made up for the test.
final class StatsTests: XCTestCase {
    private var db: OpaquePointer!

    private func seconds(_ text: String) -> Double {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd HH:mm"
        return f.date(from: text)!.timeIntervalSinceReferenceDate
    }

    private func execute(_ sql: String) {
        XCTAssertEqual(sqlite3_exec(db, sql, nil, nil, nil), SQLITE_OK, String(cString: sqlite3_errmsg(db)))
    }

    override func setUp() {
        XCTAssertEqual(sqlite3_open(":memory:", &db), SQLITE_OK)
        execute("CREATE TABLE ZJOURNAL (Z_PK INTEGER PRIMARY KEY, ZNAME TEXT)")
        execute("""
            CREATE TABLE ZENTRY (Z_PK INTEGER PRIMARY KEY, ZIDENTIFIER TEXT, ZDATE REAL, ZJOURNAL INTEGER, \
            ZWORDCOUNT INTEGER, ZTEXT TEXT, ZISTRASHED INTEGER)
            """)
        execute("CREATE TABLE ZTAG (Z_PK INTEGER PRIMARY KEY, ZTITLE TEXT)")
        execute("CREATE TABLE Z_PRIMARYKEY (Z_ENT INTEGER, Z_NAME TEXT)")
        execute("INSERT INTO Z_PRIMARYKEY VALUES (18, 'Entry'), (23, 'Tag')")
        execute("CREATE TABLE Z_18TAGS (Z_18ENTRIES1 INTEGER, Z_23TAGS INTEGER)")
        execute("INSERT INTO ZJOURNAL VALUES (1, 'One'), (2, 'Two')")
        execute("INSERT INTO ZTAG VALUES (1, 'walk')")
        let entries: [(String, Int, Int, Int)] = [
            ("2023-12-31 23:30", 1, 10, 0),
            ("2024-01-01 00:15", 1, 20, 0),
            ("2024-01-02 09:00", 2, 30, 0),
            ("2024-01-02 21:00", 1, 40, 0),
            ("2024-12-31 23:45", 1, 50, 0),
            ("2024-06-01 12:00", 1, 99, 1),
        ]
        for (i, e) in entries.enumerated() {
            execute("INSERT INTO ZENTRY VALUES (\(i + 1), 'E\(i + 1)', \(seconds(e.0)), \(e.1), \(e.2), 'text', \(e.3))")
        }
        execute("INSERT INTO Z_18TAGS VALUES (3, 1)")
    }

    override func tearDown() {
        sqlite3_close(db)
    }

    private func stats(_ arguments: [String] = [], journal: String? = nil, tag: String? = nil) throws -> StatsResult {
        let (from, to) = try DateFilter.parse(arguments).cocoaRange()
        return try DB.stats(db, journal: journal, tag: tag, from: from, to: to)
    }

    func testCountsAndStreaksUseLocalDays() throws {
        let all = try stats()
        XCTAssertEqual(all.totalEntries, 5)
        XCTAssertEqual(all.totalWords, 150)
        XCTAssertEqual(all.daysWritten, 4)
        XCTAssertEqual(all.longestStreak, 3)
        XCTAssertEqual(all.longestStreakStart, "2023-12-31")
        XCTAssertEqual(all.longestStreakEnd, "2024-01-02")
        XCTAssertEqual(all.firstEntryDate, "2023-12-31")
        XCTAssertEqual(all.lastEntryDate, "2024-12-31")
        XCTAssertEqual(all.currentStreak, 0)
    }

    func testYearIsTheLocalYear() throws {
        let year = try stats(["--year", "2024"])
        XCTAssertEqual(year.totalEntries, 4)
        XCTAssertEqual(year.firstEntryDate, "2024-01-01")
        XCTAssertEqual(year.lastEntryDate, "2024-12-31")
        XCTAssertEqual(year.filter.from, "2024-01-01")
        XCTAssertEqual(year.filter.to, "2024-12-31")
    }

    func testToIncludesTheWholeDay() throws {
        XCTAssertEqual(try stats(["--from", "2024-01-02", "--to", "2024-01-02"]).totalEntries, 2)
    }

    func testJournalAndTag() throws {
        XCTAssertEqual(try stats(journal: "Two").totalEntries, 1)
        let tagged = try stats(tag: "walk")
        XCTAssertEqual(tagged.totalWords, 30)
        XCTAssertEqual(tagged.longestStreak, 1)
    }

    func testNothingMatches() throws {
        let none = try stats(["--year", "2099"])
        XCTAssertEqual(none.totalEntries, 0)
        XCTAssertNil(none.firstEntryDate)
        XCTAssertNil(none.longestStreakStart)
    }

    func testShowFollowsTheDates() throws {
        let (from, to) = try DateFilter.parse(["--year", "2024"]).cocoaRange()
        let rows = try DB.showJournal(db, journal: "One", limit: 10, from: from, to: to)
        XCTAssertEqual(rows.map(\.identifier), ["E5", "E4", "E2"])
    }

    func testWrongDatesAreRefused() throws {
        XCTAssertThrowsError(try DateFilter.parse(["--from", "not-a-date"]).cocoaRange())
        XCTAssertThrowsError(try DateFilter.parse(["--from", "2024-02-31"]).cocoaRange())
        XCTAssertThrowsError(try DateFilter.parse(["--year", "2024", "--from", "2024-01-01"]).cocoaRange())
    }

    func testExportKeepsItsDestinationApartFromTheDates() throws {
        let export = try ExportCmd.parse(["--to", "/tmp/out", "--since", "2024-01-01", "--until", "2024-01-02"])
        XCTAssertEqual(export.to, "/tmp/out")
        let (from, to) = try export.dateRange()
        XCTAssertEqual(from, seconds("2024-01-01 00:00"))
        XCTAssertEqual(try XCTUnwrap(to), seconds("2024-01-03 00:00"), accuracy: 0.01)

        let (none, open) = try ExportCmd.parse(["--to", "/tmp/out"]).dateRange()
        XCTAssertNil(none)
        XCTAssertNil(open)
        XCTAssertThrowsError(try ExportCmd.parse(["--to", "/tmp/out", "--year", "2024", "--until", "2024-01-02"]).dateRange())
    }

    /// Two options with one name on a command stop the whole program in a debug build.
    func testEveryCommandParses() {
        XCTAssertFalse(EverlogCLI.helpMessage(for: ExportCmd.self).isEmpty)
        for command in EverlogCLI.configuration.subcommands {
            XCTAssertFalse(EverlogCLI.helpMessage(for: command).isEmpty)
        }
    }
}

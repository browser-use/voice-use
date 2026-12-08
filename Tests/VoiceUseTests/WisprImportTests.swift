import XCTest
import SQLite3
@testable import VoiceUse

/// Wispr Flow's History table into our history, once.
final class WisprImportTests: XCTestCase {
    var dir: URL!
    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("wispr-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }
    override func tearDown() { try? FileManager.default.removeItem(at: dir) }

    func flow(_ sql: String) -> URL {
        let url = dir.appendingPathComponent("flow.sqlite")
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(url.path, &db), SQLITE_OK)
        XCTAssertEqual(sqlite3_exec(db, sql, nil, nil, nil), SQLITE_OK, String(cString: sqlite3_errmsg(db)))
        sqlite3_close(db)
        return url
    }

    func testImportsEditedOverFormattedOverAsrSkipsArchivedAndIsIdempotent() throws {
        let db = flow("""
        CREATE TABLE History (asrText TEXT, formattedText TEXT, editedText TEXT, timestamp TEXT, isArchived INTEGER, app TEXT, duration REAL);
        INSERT INTO History VALUES ('raw one', 'Formatted one', NULL, '2026-11-14 18:30:00.000 +00:00', 0, 'Slack', 4.5);
        INSERT INTO History VALUES ('raw two', 'Formatted two', 'Edited two', '2026-11-15 09:00:01.250 +00:00', 0, NULL, 7000);
        INSERT INTO History VALUES ('gone', 'gone', NULL, '2026-11-15 10:00:00.000 +00:00', 1, 'X', 1);
        INSERT INTO History VALUES ('', '', '', '2026-11-15 11:00:00.000 +00:00', 0, 'X', 1);
        INSERT INTO History VALUES ('only asr', NULL, NULL, '2026-11-15T12:00:00Z', 0, 'Mail', 2);
        """)
        let history = History(directory: dir.appendingPathComponent("h"))
        let first = try WisprImport.run(db, into: history)
        XCTAssertEqual(first, .init(found: 3, imported: 3, skipped: 0))
        let rows = history.recent()
        XCTAssertEqual(rows.map(\.text), ["only asr", "Edited two", "Formatted one"], "newest first; edited beats formatted beats asr")
        XCTAssertEqual(rows.map(\.app), ["Mail", nil, "Slack"])
        XCTAssertEqual(rows[2].seconds, 4.5)
        XCTAssertEqual(rows[1].seconds, 7.0, "milliseconds are recognised")
        XCTAssertEqual(rows[2].at.timeIntervalSince1970, 1794681000, accuracy: 0.5)
        XCTAssertEqual(rows[0].at.timeIntervalSince1970, 1794744000, accuracy: 0.5)
        XCTAssertNil(rows[0].audio)
        let again = try WisprImport.run(db, into: history)
        XCTAssertEqual(again, .init(found: 3, imported: 0, skipped: 3))
        XCTAssertEqual(history.count, 3)
    }

    func testMinimalSchemaWithoutOptionalColumns() throws {
        let db = flow("""
        CREATE TABLE History (asrText TEXT, formattedText TEXT, editedText TEXT, timestamp TEXT, isArchived INTEGER);
        INSERT INTO History VALUES ('hello', 'Hello.', NULL, '2026-11-15 09:00:00 +00:00', 0);
        """)
        let history = History(directory: dir.appendingPathComponent("h"))
        XCTAssertEqual(try WisprImport.run(db, into: history).imported, 1)
        XCTAssertEqual(history.recent().first?.text, "Hello.")
        XCTAssertNil(history.recent().first?.app)
    }

    func testMissingOrForeignDatabase() {
        let history = History(directory: dir.appendingPathComponent("h"))
        XCTAssertThrowsError(try WisprImport.run(dir.appendingPathComponent("nope.sqlite"), into: history))
        let other = flow("CREATE TABLE Something (x TEXT);")
        XCTAssertThrowsError(try WisprImport.run(other, into: history))
        XCTAssertEqual(history.count, 0)
    }
}

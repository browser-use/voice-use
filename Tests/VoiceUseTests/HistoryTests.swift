import XCTest
import AppKit
import SQLite3
@testable import VoiceUse

/// The history store against a temp directory per test, the fuzzy scorer, day grouping, and both snapshot appearances.
final class HistoryTests: XCTestCase {
    var dir: URL!
    var history: History!

    override func setUp() {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("dictation-history-\(UUID().uuidString)", isDirectory: true)
        history = History(directory: dir)
    }

    override func tearDown() {
        history = nil
        try? FileManager.default.removeItem(at: dir)
    }

    @discardableResult
    func add(_ text: String, at: Date = Date(), seconds: Double = 3, app: String? = "Slack", audio: URL? = nil) -> Transcript? {
        history.add(text: text, at: at, seconds: seconds, app: app, language: "en", audio: audio)
    }

    func tempAudio() -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("clip-\(UUID().uuidString).m4a")
        try! Data([0, 1, 2, 3]).write(to: url)
        return url
    }

    // MARK: Store

    func testMicIsStoredPerTranscript() {
        history.add(text: "dji", seconds: 2, app: "Slack", language: "en", audio: nil, mic: "Wireless Mic Rx")
        history.add(text: "unknown", seconds: 2, app: nil, language: "en", audio: nil)
        let rows = History(directory: dir).recent()
        XCTAssertEqual(rows.map(\.mic), [nil, "Wireless Mic Rx"])
        XCTAssertEqual(DaySection.caption(rows[1]), "Slack · Wireless Mic Rx · 2 s")
    }

    func testVersion1DatabaseGainsMicColumnAndKeepsRows() throws {
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(dir.appendingPathComponent("history.sqlite").path, &db), SQLITE_OK)
        sqlite3_exec(db, """
            CREATE TABLE transcripts (id INTEGER PRIMARY KEY AUTOINCREMENT, at REAL NOT NULL, text TEXT NOT NULL,
                seconds REAL NOT NULL, app TEXT, language TEXT, audio TEXT);
            INSERT INTO transcripts (at, text, seconds) VALUES (1, 'old wispr row', 3);
            PRAGMA user_version=1;
            """, nil, nil, nil)
        sqlite3_close(db)
        history.add(text: "new", seconds: 1, app: nil, language: nil, audio: nil, mic: "MacBook Pro Microphone")
        let rows = History(directory: dir).recent()
        XCTAssertEqual(rows.map(\.text), ["new", "old wispr row"])
        XCTAssertEqual(rows.map(\.mic), ["MacBook Pro Microphone", nil])
    }

    func testInitDoesNotTouchDisk() {
        XCTAssertFalse(FileManager.default.fileExists(atPath: dir.path))
        _ = history.count
        XCTAssertTrue(FileManager.default.fileExists(atPath: dir.appendingPathComponent("history.sqlite").path))
        let perms = try? FileManager.default.attributesOfItem(atPath: dir.path)[.posixPermissions] as? Int
        XCTAssertEqual(perms, 0o700)
    }

    func testAddAndRecentNewestFirst() {
        let base = Date(timeIntervalSince1970: 1_700_000_000)
        add("first", at: base)
        add("second", at: base.addingTimeInterval(60))
        add("third", at: base.addingTimeInterval(120))
        XCTAssertEqual(history.recent().map(\.text), ["third", "second", "first"])
        XCTAssertEqual(history.recent(limit: 1).map(\.text), ["third"])
        XCTAssertEqual(history.count, 3)
        let t = history.recent().last!
        XCTAssertEqual(t.at.timeIntervalSince1970, base.timeIntervalSince1970, accuracy: 0.001)
        XCTAssertEqual(t.app, "Slack"); XCTAssertEqual(t.language, "en"); XCTAssertEqual(t.seconds, 3); XCTAssertNil(t.audio)
    }

    func testTrimsAndSkipsEmpty() {
        XCTAssertNil(add("   \n"))
        XCTAssertNil(add(""))
        let t = add("  hello there \n")
        XCTAssertEqual(t?.text, "hello there")
        XCTAssertEqual(history.recent().first?.text, "hello there")
        XCTAssertEqual(history.count, 1)
    }

    func testAudioMovedIntoAudioDirectory() {
        let temp = tempAudio()
        let t = add("with audio", audio: temp)!
        let expected = dir.appendingPathComponent("audio").appendingPathComponent("\(t.id).m4a")
        XCTAssertEqual(t.audio?.path, expected.path)
        XCTAssertTrue(FileManager.default.fileExists(atPath: expected.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: temp.path), "moved, not copied")
        XCTAssertEqual(history.recent().first?.audio?.path, expected.path)
        let perms = try? FileManager.default.attributesOfItem(atPath: dir.appendingPathComponent("audio").path)[.posixPermissions] as? Int
        XCTAssertEqual(perms, 0o700)
    }

    func testAudioMoveFailureStoresNull() {
        let missing = FileManager.default.temporaryDirectory.appendingPathComponent("nope-\(UUID().uuidString).m4a")
        let t = add("no file", audio: missing)
        XCTAssertNotNil(t)
        XCTAssertNil(t?.audio)
        XCTAssertNil(history.recent().first?.audio)
    }

    func testDeleteRemovesRowAndFile() {
        let t = add("gone", audio: tempAudio())!
        add("stays")
        history.delete(id: t.id)
        XCTAssertEqual(history.recent().map(\.text), ["stays"])
        XCTAssertFalse(FileManager.default.fileExists(atPath: t.audio!.path))
    }

    func testClearEmptiesEverything() {
        add("a", audio: tempAudio()); add("b", audio: tempAudio()); add("c")
        history.clear()
        XCTAssertEqual(history.count, 0)
        XCTAssertTrue(history.recent().isEmpty)
        let left = (try? FileManager.default.contentsOfDirectory(atPath: dir.appendingPathComponent("audio").path)) ?? []
        XCTAssertTrue(left.isEmpty)
        add("after clear")
        XCTAssertEqual(history.count, 1)
    }

    func testChangedPostedOnMainQueue() {
        let exp = expectation(forNotification: History.changed, object: history) { _ in Thread.isMainThread }
        add("ping")
        wait(for: [exp], timeout: 2)
    }

    func testConcurrentAddsAllLand() {
        let n = 200
        let group = DispatchGroup()
        for thread in 0..<4 {
            group.enter()
            Thread.detachNewThread { [history] in
                for i in 0..<(n / 4) { history!.add(text: "t\(thread)-\(i)", seconds: 1, app: nil, language: nil, audio: nil) }
                group.leave()
            }
        }
        XCTAssertEqual(group.wait(timeout: .now() + 20), .success)
        XCTAssertEqual(history.count, n)
        XCTAssertEqual(Set(history.recent(limit: n).map(\.text)).count, n)
    }

    // MARK: Search

    func testScore() {
        let s = { (q: String, text: String, app: String?) in History.score(tokens: History.tokens(q), text: text, app: app) }
        XCTAssertEqual(s("akamai", "add the Akamai dashboard", "Linear"), 4, "substring at word start")
        XCTAssertEqual(s("kama", "add the Akamai dashboard", nil), 3, "substring inside a word")
        XCTAssertEqual(s("linear", "add the Akamai dashboard", "Linear"), 4, "app name counts")
        XCTAssertEqual(s("akmi", "add the Akamai dashboard", nil), 1, "subsequence of one word")
        XCTAssertEqual(s("akamai dash", "add the Akamai dashboard", nil), 8, "multi token sums")
        XCTAssertEqual(s("akamai zebra", "add the Akamai dashboard", nil), 0, "every token must match")
        XCTAssertEqual(s("addash", "add the Akamai dashboard", nil), 0, "subsequence does not span words")
        XCTAssertEqual(s("", "anything", nil), 0, "no tokens, no score")
        XCTAssertTrue(History.subsequence("", of: "x"))
        XCTAssertFalse(History.subsequence("ab", of: "ba"))
    }

    func testSearch() {
        let base = Date(timeIntervalSince1970: 1_700_000_000)
        add("ship the Akamai dashboard tonight", at: base, app: "Linear")
        add("the proxy pricing is coming", at: base.addingTimeInterval(60), app: "Mail")
        add("akamai again, keep it simple", at: base.addingTimeInterval(120), app: "Slack")
        add("nothing to see", at: base.addingTimeInterval(180), app: "X")
        XCTAssertEqual(history.search("akamai").map(\.text), ["akamai again, keep it simple", "ship the Akamai dashboard tonight"], "tie: newest first")
        XCTAssertEqual(history.search("akamai dash").map(\.text), ["ship the Akamai dashboard tonight"])
        XCTAssertEqual(history.search("akamai simple").map(\.text), ["akamai again, keep it simple"])
        XCTAssertEqual(history.search("prcng").map(\.text), ["the proxy pricing is coming"], "subsequence")
        XCTAssertEqual(history.search("mail").map(\.text), ["the proxy pricing is coming"], "app name")
        XCTAssertEqual(history.search("AKAMAI DASHBOARD").first?.text, "ship the Akamai dashboard tonight", "case-insensitive")
        XCTAssertEqual(history.search("akamai", limit: 1).count, 1)
        XCTAssertTrue(history.search("zzzz").isEmpty)
        XCTAssertEqual(history.search("   ").map(\.text), history.recent().map(\.text), "blank query is recent")
        XCTAssertEqual(history.search("").count, 4)
    }

    func testSearchRanksSubstringOverSubsequence() {
        let base = Date(timeIntervalSince1970: 1_700_000_000)
        add("a k a m a i spelled out", at: base.addingTimeInterval(100))   // no single word contains it
        add("akmai typo", at: base.addingTimeInterval(50))                   // subsequence: 1
        add("akamai exact", at: base)                                        // substring at word start: 4, oldest
        XCTAssertEqual(history.search("akamai").map(\.text), ["akamai exact"])
        XCTAssertEqual(history.search("akmai").map(\.text), ["akmai typo", "akamai exact"], "substring (4) before subsequence (1) despite age")
        XCTAssertEqual(history.search("akai").map(\.text), ["akmai typo", "akamai exact"], "both subsequence (1): newest first")
    }

    // MARK: Window

    func testDayGroupingAndTitles() {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: "Europe/Berlin")!
        let now = cal.date(from: DateComponents(year: 2026, month: 11, day: 15, hour: 17))!
        let rows = [
            Transcript(id: 1, at: now.addingTimeInterval(-3600), text: "a", seconds: 1, app: nil, language: nil, audio: nil),
            Transcript(id: 2, at: now.addingTimeInterval(-60), text: "b", seconds: 1, app: nil, language: nil, audio: nil),
            Transcript(id: 3, at: now.addingTimeInterval(-86400), text: "c", seconds: 1, app: nil, language: nil, audio: nil),
            Transcript(id: 4, at: now.addingTimeInterval(-4 * 86400), text: "d", seconds: 1, app: nil, language: nil, audio: nil),
            Transcript(id: 5, at: now.addingTimeInterval(-400 * 86400), text: "e", seconds: 1, app: nil, language: nil, audio: nil),
        ]
        let sections = DaySection.group(rows, now: now, calendar: cal)
        XCTAssertEqual(sections.map(\.title), ["TODAY", "YESTERDAY", "WED, NOV 11", "SAT, OCT 11, 2025"])
        XCTAssertEqual(sections[0].rows.map(\.text), ["b", "a"], "newest first inside a day")
        XCTAssertEqual(DaySection.caption(Transcript(id: 1, at: now, text: "", seconds: 6.6, app: "Slack", language: nil, audio: nil)), "Slack · 7 s")
        XCTAssertEqual(DaySection.caption(Transcript(id: 1, at: now, text: "", seconds: 75, app: nil, language: nil, audio: nil)), "1:15")
    }

    /// Both appearances render at 2x; set VOICE_USE_SNAPSHOT_DIR to keep the PNGs and look at them.
    @MainActor
    func testSnapshotBothAppearances() throws {
        let now = Date()
        let rows = (0..<5).map { i in
            Transcript(id: Int64(i), at: now.addingTimeInterval(Double(-i) * 40_000), text: "transcript number \(i) with some words in it", seconds: 4, app: "Slack", language: "en", audio: nil)
        }
        let size = NSSize(width: 520, height: 640)
        for (dark, name) in [(true, "history.png"), (false, "history-light.png")] {
            let image = try XCTUnwrap(HistoryWindow.shared.snapshot(rows, size: size, dark: dark))
            XCTAssertEqual(image.size.width, size.width, accuracy: 1)
            XCTAssertEqual(image.size.height, size.height, accuracy: 1)
            let rep = try XCTUnwrap(image.representations.first)
            XCTAssertEqual(rep.pixelsWide, Int(size.width) * 2, "scale 2")
            if let out = ProcessInfo.processInfo.environment["VOICE_USE_SNAPSHOT_DIR"] {
                let url = URL(fileURLWithPath: out).appendingPathComponent(name)
                try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                let png = try XCTUnwrap(NSBitmapImageRep(data: try XCTUnwrap(image.tiffRepresentation))?.representation(using: .png, properties: [:]))
                try png.write(to: url)
            }
        }
        XCTAssertNotNil(HistoryWindow.shared.snapshot([], size: size, dark: true), "empty state renders")
    }
}

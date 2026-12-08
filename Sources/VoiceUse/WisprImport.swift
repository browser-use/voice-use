import Foundation
import SQLite3

/// Wispr Flow's past dictations into our history, once: `~/Library/Application Support/Wispr Flow/flow.sqlite`,
/// table History (asrText, formattedText, editedText, timestamp, isArchived; app and duration when present),
/// opened read-only and immutable (never locks or writes Wispr's file). Idempotent: a row whose text and time
/// are already in history is skipped. No audio (Wispr keeps none we can read).
enum WisprImport {
    static let defaultDatabase = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Application Support/Wispr Flow/flow.sqlite")

    struct Row: Equatable { var text: String; var at: Date; var app: String?; var seconds: Double }
    struct Outcome: Equatable { var found: Int; var imported: Int; var skipped: Int }

    enum Failure: LocalizedError {
        case missing(String), unreadable(String)
        var errorDescription: String? {
            switch self {
            case .missing(let p): return "no Wispr Flow database at \(p)"
            case .unreadable(let m): return "could not read Wispr Flow's database: \(m)"
            }
        }
    }

    /// Wispr writes "2026-11-15 12:00:00.000 +00:00"; ISO 8601 is accepted too.
    static func date(_ raw: String) -> Date? {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        for format in ["yyyy-MM-dd HH:mm:ss.SSS Z", "yyyy-MM-dd HH:mm:ss Z", "yyyy-MM-dd HH:mm:ss.SSS", "yyyy-MM-dd HH:mm:ss"] {
            f.dateFormat = format
            f.timeZone = format.hasSuffix("Z") ? nil : TimeZone(identifier: "UTC")
            if let d = f.date(from: raw) { return d }
        }
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let d = iso.date(from: raw) { return d }
        iso.formatOptions = [.withInternetDateTime]
        return iso.date(from: raw)
    }

    static func read(_ database: URL = defaultDatabase) throws -> [Row] {
        guard FileManager.default.isReadableFile(atPath: database.path) else { throw Failure.missing(database.path) }
        var db: OpaquePointer?
        let uri = "file:" + database.path.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed)! + "?immutable=1&mode=ro"
        guard sqlite3_open_v2(uri, &db, SQLITE_OPEN_READONLY | SQLITE_OPEN_URI, nil) == SQLITE_OK, let db else {
            throw Failure.unreadable(db.map { String(cString: sqlite3_errmsg($0)) } ?? "open failed")
        }
        defer { sqlite3_close(db) }
        var columns = Set<String>()
        var info: OpaquePointer?
        if sqlite3_prepare_v2(db, "PRAGMA table_info(History)", -1, &info, nil) == SQLITE_OK {
            while sqlite3_step(info) == SQLITE_ROW { if let c = sqlite3_column_text(info, 1) { columns.insert(String(cString: c).lowercased()) } }
        }
        sqlite3_finalize(info)
        guard columns.contains("timestamp"), columns.contains("asrtext") || columns.contains("formattedtext") else { throw Failure.unreadable("no History table") }
        func col(_ names: [String]) -> String { names.first { columns.contains($0.lowercased()) } ?? "NULL" }
        let text = "COALESCE(NULLIF(\(col(["editedText"])), ''), NULLIF(\(col(["formattedText"])), ''), \(col(["asrText"])))"
        let app = col(["app", "appName", "application", "bundleId"])
        let seconds = col(["duration", "durationSeconds", "audioDuration"])
        let archived = columns.contains("isarchived") ? "COALESCE(isArchived, 0) = 0" : "1"
        let sql = "SELECT \(text), timestamp, \(app), \(seconds) FROM History WHERE \(archived) AND \(text) IS NOT NULL ORDER BY timestamp"
        var s: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &s, nil) == SQLITE_OK, let s else { throw Failure.unreadable(String(cString: sqlite3_errmsg(db))) }
        defer { sqlite3_finalize(s) }
        var rows: [Row] = []
        while sqlite3_step(s) == SQLITE_ROW {
            guard let t = sqlite3_column_text(s, 0), let ts = sqlite3_column_text(s, 1), let at = date(String(cString: ts)) else { continue }
            let body = String(cString: t).trimmingCharacters(in: .whitespacesAndNewlines)
            if body.isEmpty { continue }
            let appName = sqlite3_column_text(s, 2).map { String(cString: $0) }.flatMap { $0.isEmpty ? nil : $0 }
            var secs = sqlite3_column_double(s, 3)
            if secs > 3600 { secs /= 1000 }   // milliseconds
            rows.append(Row(text: body, at: at, app: appName, seconds: secs))
        }
        return rows
    }

    /// Reads Wispr's rows and stores the ones history does not have yet.
    @discardableResult
    static func run(_ database: URL = defaultDatabase, into history: History) throws -> Outcome {
        let rows = try read(database)
        let have = Set(history.recent(limit: 100_000).map { "\(Int($0.at.timeIntervalSince1970))|\($0.text)" })
        var imported = 0
        for r in rows where !have.contains("\(Int(r.at.timeIntervalSince1970))|\(r.text)") {
            if history.add(text: r.text, at: r.at, seconds: r.seconds, app: r.app, language: nil, audio: nil) != nil { imported += 1 }
        }
        return Outcome(found: rows.count, imported: imported, skipped: rows.count - imported)
    }
}

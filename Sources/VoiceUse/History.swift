import Foundation
import SQLite3

/// One dictation as kept in history.
struct Transcript: Identifiable, Equatable, Sendable {
    var id: Int64
    var at: Date
    var text: String
    var seconds: Double
    /// The app it was pasted into (localized name), if known.
    var app: String?
    var language: String?
    /// The m4a, if audio was kept (inside History.audioDirectory).
    var audio: URL?
    /// The input it was recorded from, when known (not for Wispr imports or older rows).
    var mic: String? = nil
}

/// Every transcript, locally, in ~/Library/Application Support/Voice Use/history.sqlite (+ audio/<id>.m4a).
/// Thread-safe: all SQLite work goes through one serial queue. Posts `History.changed` on the main queue after
/// every write. Nothing touches disk until the first call (the shared instance is built at static init).
final class History: @unchecked Sendable {
    static let changed = Notification.Name("VoiceUseHistoryChanged")
    static let shared = History(directory: Config.support)
    let directory: URL
    var audioDirectory: URL { directory.appendingPathComponent("audio", isDirectory: true) }
    var file: URL { directory.appendingPathComponent("history.sqlite") }

    private let queue = DispatchQueue(label: "dictation.history")
    private var db: OpaquePointer?
    private var opened = false

    init(directory: URL) { self.directory = directory }

    deinit { if let db { sqlite3_close_v2(db) } }

    // MARK: Writes

    /// Saves a transcript; moves `audio` (a temp m4a) into audioDirectory when given. Returns the stored row.
    /// Empty text is not stored. If the move fails the row keeps NULL and the temp file stays for the caller.
    @discardableResult
    func add(text: String, at: Date = Date(), seconds: Double, app: String?, language: String?, audio: URL?, mic: String? = nil) -> Transcript? {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        let stored: Transcript? = queue.sync {
            guard let db = open() else { return nil }
            var ok = exec("INSERT INTO transcripts (at, text, seconds, app, language, audio, mic) VALUES (?, ?, ?, ?, ?, NULL, ?)") { s in
                sqlite3_bind_double(s, 1, at.timeIntervalSince1970)
                Self.bind(s, 2, text)
                sqlite3_bind_double(s, 3, seconds)
                Self.bind(s, 4, app)
                Self.bind(s, 5, language)
                Self.bind(s, 6, mic)
            }
            guard ok else { return nil }
            let id = sqlite3_last_insert_rowid(db)
            var kept: URL?
            if let audio {
                let name = "\(id).m4a"
                let dest = audioDirectory.appendingPathComponent(name)
                try? FileManager.default.createDirectory(at: audioDirectory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
                try? FileManager.default.removeItem(at: dest)
                if (try? FileManager.default.moveItem(at: audio, to: dest)) != nil {
                    ok = exec("UPDATE transcripts SET audio = ? WHERE id = ?") { s in Self.bind(s, 1, name); sqlite3_bind_int64(s, 2, id) }
                    if ok { kept = dest }
                }
            }
            return Transcript(id: id, at: at, text: text, seconds: seconds, app: app, language: language, audio: kept, mic: mic)
        }
        if stored != nil { notify() }
        return stored
    }

    /// A transcript's text, replaced (the Carbon re-check's fix). Empty text is ignored.
    func update(id: Int64, text: String) {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        let ok = queue.sync { () -> Bool in
            guard open() != nil else { return false }
            return exec("UPDATE transcripts SET text = ? WHERE id = ?") { s in Self.bind(s, 1, text); sqlite3_bind_int64(s, 2, id) }
        }
        if ok { notify() }
    }

    func delete(id: Int64) {
        queue.sync {
            guard open() != nil else { return }
            if let name = query("SELECT audio FROM transcripts WHERE id = ?", bind: { sqlite3_bind_int64($0, 1, id) }, row: { column($0, 0) }).first ?? nil {
                try? FileManager.default.removeItem(at: audioDirectory.appendingPathComponent(name))
            }
            exec("DELETE FROM transcripts WHERE id = ?") { sqlite3_bind_int64($0, 1, id) }
        }
        notify()
    }

    /// Everything, including audio files.
    func clear() {
        queue.sync {
            guard open() != nil else { return }
            exec("DELETE FROM transcripts")
            exec("VACUUM")
            try? FileManager.default.removeItem(at: audioDirectory)
        }
        notify()
    }

    // MARK: Reads

    /// Newest first.
    func recent(limit: Int = 500) -> [Transcript] {
        queue.sync {
            guard open() != nil else { return [] }
            return query("SELECT id, at, text, seconds, app, language, audio, mic FROM transcripts ORDER BY at DESC, id DESC LIMIT ?",
                         bind: { sqlite3_bind_int(($0), 1, Int32(max(0, limit))) }, row: transcript)
        }
    }

    var count: Int {
        queue.sync {
            guard open() != nil else { return 0 }
            return query("SELECT COUNT(*) FROM transcripts", row: { Int(sqlite3_column_int64($0, 0)) }).first ?? 0
        }
    }

    /// Fuzzy: every query word must appear (case-insensitive substring of text or app) or be a subsequence of some
    /// word in the text; best score first, newest first on ties. An empty query is `recent(limit:)`.
    func search(_ query: String, limit: Int = 50) -> [Transcript] {
        let tokens = Self.tokens(query)
        if tokens.isEmpty { return recent(limit: limit) }
        // Scan everything: a few thousand short rows score in well under a frame, and SQL LIKE cannot do subsequences.
        let all = recent(limit: Int(Int32.max))
        var scored: [(Transcript, Int)] = []
        for t in all {
            let s = Self.score(tokens: tokens, text: t.text, app: t.app)
            if s > 0 { scored.append((t, s)) }
        }
        scored.sort { a, b in a.1 != b.1 ? a.1 > b.1 : (a.0.at != b.0.at ? a.0.at > b.0.at : a.0.id > b.0.id) }
        return scored.prefix(max(0, limit)).map(\.0)
    }

    // MARK: Scoring (pure, tested)

    static func tokens(_ query: String) -> [String] {
        query.lowercased().split(whereSeparator: \.isWhitespace).map(String.init)
    }

    /// 0 when any token misses. Per token: 3 for a substring (+1 when it starts a word), else 1 for a subsequence
    /// of a single word. Already-lowercased tokens.
    static func score(tokens: [String], text: String, app: String?) -> Int {
        let text = text.lowercased()
        let app = app?.lowercased() ?? ""
        let words = text.split(whereSeparator: { !$0.isLetter && !$0.isNumber }).map(String.init)
        var total = 0
        for token in tokens {
            if text.contains(token) || app.contains(token) {
                total += 3
                if words.contains(where: { $0.hasPrefix(token) }) || app.split(separator: " ").contains(where: { $0.hasPrefix(token) }) { total += 1 }
            } else if words.contains(where: { subsequence(token, of: $0) }) {
                total += 1
            } else {
                return 0
            }
        }
        return total
    }

    /// `needle` appears in `word` in order, not necessarily adjacent ("akmi" in "akamai").
    static func subsequence(_ needle: String, of word: String) -> Bool {
        var i = needle.startIndex
        for c in word where i < needle.endIndex && c == needle[i] { i = needle.index(after: i) }
        return i == needle.endIndex
    }

    // MARK: SQLite plumbing (queue only)

    private func notify() {
        DispatchQueue.main.async { NotificationCenter.default.post(name: History.changed, object: self) }
    }

    /// Opens (once) and migrates. nil when the directory or database cannot be made; the caller then does nothing.
    private func open() -> OpaquePointer? {
        if opened { return db }
        opened = true
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        var handle: OpaquePointer?
        guard sqlite3_open_v2(file.path, &handle, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX, nil) == SQLITE_OK, let handle else {
            if let handle { sqlite3_close_v2(handle) }
            return nil
        }
        db = handle
        sqlite3_busy_timeout(handle, 2000)
        exec("PRAGMA journal_mode=WAL")
        if (query("PRAGMA user_version", row: { Int(sqlite3_column_int(($0), 0)) }).first ?? 0) < 1 {
            exec("""
            CREATE TABLE IF NOT EXISTS transcripts (
                id INTEGER PRIMARY KEY AUTOINCREMENT,
                at REAL NOT NULL,
                text TEXT NOT NULL,
                seconds REAL NOT NULL,
                app TEXT,
                language TEXT,
                audio TEXT)
            """)
            exec("CREATE INDEX IF NOT EXISTS transcripts_at ON transcripts(at)")
            exec("PRAGMA user_version=1")
        }
        if (query("PRAGMA user_version", row: { Int(sqlite3_column_int(($0), 0)) }).first ?? 0) < 2 {
            exec("ALTER TABLE transcripts ADD COLUMN mic TEXT")
            exec("PRAGMA user_version=2")
        }
        return handle
    }

    @discardableResult
    private func exec(_ sql: String, bind: ((OpaquePointer) -> Void)? = nil) -> Bool {
        guard let db else { return false }
        var s: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &s, nil) == SQLITE_OK, let s else { return false }
        defer { sqlite3_finalize(s) }
        bind?(s)
        return sqlite3_step(s) == SQLITE_DONE
    }

    private func query<T>(_ sql: String, bind: ((OpaquePointer) -> Void)? = nil, row: (OpaquePointer) -> T) -> [T] {
        guard let db else { return [] }
        var s: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &s, nil) == SQLITE_OK, let s else { return [] }
        defer { sqlite3_finalize(s) }
        bind?(s)
        var out: [T] = []
        while sqlite3_step(s) == SQLITE_ROW { out.append(row(s)) }
        return out
    }

    private static let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    private static func bind(_ s: OpaquePointer, _ i: Int32, _ value: String?) {
        if let value { sqlite3_bind_text(s, i, value, -1, transient) } else { sqlite3_bind_null(s, i) }
    }

    private func column(_ s: OpaquePointer, _ i: Int32) -> String? {
        guard let p = sqlite3_column_text(s, i) else { return nil }
        return String(cString: p)
    }

    private func transcript(_ s: OpaquePointer) -> Transcript {
        Transcript(id: sqlite3_column_int64(s, 0),
                   at: Date(timeIntervalSince1970: sqlite3_column_double(s, 1)),
                   text: column(s, 2) ?? "",
                   seconds: sqlite3_column_double(s, 3),
                   app: column(s, 4),
                   language: column(s, 5),
                   audio: column(s, 6).map { audioDirectory.appendingPathComponent($0) }.flatMap { FileManager.default.fileExists(atPath: $0.path) ? $0 : nil },
                   mic: column(s, 7))
    }
}

import Foundation

/// One line per dictation in ~/Library/Logs/Voice Use/latency.jsonl. Timings and sizes only: never the
/// text, never the audio, never the key.
struct Stat: Codable {
    var at: String
    var ok: Bool
    var error: String?
    var audioSeconds: Double
    var bytes: Int
    var keyterms: Int
    /// Fn+Space down to the recorder running.
    var startMs: Int
    /// Release (or second tap) to Scribe's answer.
    var scribeMs: Int
    /// Release to the paste posted.
    var totalMs: Int
    var chars: Int
    var language: String?
    /// The input it was recorded from (its Core Audio name).
    var mic: String? = nil

    static let file = Config.logs.appendingPathComponent("latency.jsonl")

    func append() {
        try? FileManager.default.createDirectory(at: Config.logs, withIntermediateDirectories: true)
        guard let data = try? JSONEncoder().encode(self) else { return }
        if let handle = try? FileHandle(forWritingTo: Self.file) {
            handle.seekToEndOfFile()
            handle.write(data + Data("\n".utf8))
            try? handle.close()
        } else {
            try? (data + Data("\n".utf8)).write(to: Self.file)
        }
    }
}

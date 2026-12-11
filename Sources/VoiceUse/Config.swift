import Foundation

/// Where the key, the keyterm count and the dictionary come from, first hit wins:
///  key:        $ELEVENLABS_API_KEY, ~/.config/voice-use/config.json {apiKey}
///  keyterms:   config.json {keyterms}, 100
///  model:      config.json {model} ("scribe_v2" or "scribe_v3"), scribe_v2
///  dictionary: config.json {dictionary: path}, ~/.config/voice-use/vocabulary.json
///  carbon:     config.json {carbonRecheck: true} (off by default), {carbonMinSeconds}, 30;
///              OpenRouter key: $OPENROUTER_API_KEY, config.json {openrouterKey} (only "sk-or-" keys)
/// Nothing here is ever written by the app; the key is read on each dictation, so adding it needs no restart.
/// Each field is taken on its own (a bad "keyterms" does not lose the key); what is wrong is said in `problem`.
struct Config {
    var apiKey: String?
    var keySource: String?
    var keyterms: Int = Scribe.defaultKeyterms
    var dictionaryFile: URL?
    var dictionary: VoiceDictionary.Loaded = .empty
    var trailingSpace = true
    /// Fn held at least this long is a dictation (transcribed on release); a shorter tap is nothing.
    var holdSeconds: Double = 0.3
    /// Leave every transcript on the clipboard (Wispr Flow does). Off: the previous clipboard comes back after 1 s.
    var copyToClipboard = true
    /// Carbon re-check (Carbon.swift): off unless config.json {"carbonRecheck": true}. Clips of at least
    /// `carbonMinSeconds` get a second listen after the paste; needs an OpenRouter key.
    var carbonRecheck = false
    var carbonMinSeconds: Double = Carbon.defaultMinSeconds
    var openrouterKey: String?
    /// Keep the m4a next to the transcript in history, for playback. Off: deleted right after Scribe answers.
    var keepAudio: Bool { UserDefaults.standard.object(forKey: "keepAudio") as? Bool ?? true }
    /// Hold Fn to talk (Wispr Flow's push to talk). Off: Fn alone does nothing, only Fn+Space dictates.
    /// Scribe language (ISO 639 code, e.g. "en"), nil = detect per clip. First hit wins: the menu (UserDefaults
    /// "language", "auto" = detect), config.json {"language"}.
    var language: String?
    static func validLanguage(_ v: Any?) -> String? {
        guard let s = (v as? String)?.trimmingCharacters(in: .whitespaces).lowercased(), s.range(of: #"^[a-z]{2,3}$"#, options: .regularExpression) != nil else { return nil }
        return s
    }
    /// The language for the next request.
    static var currentLanguage: String? {
        if let picked = UserDefaults.standard.string(forKey: "language") { return picked == "auto" ? nil : validLanguage(picked) }
        return load().language
    }
    /// Scribe model: config.json {"model"} when it is one of `Scribe.models`, else scribe_v2.
    var model = Scribe.defaultModel
    static func validModel(_ v: Any?) -> String? {
        guard let s = (v as? String)?.trimmingCharacters(in: .whitespaces).lowercased(), Scribe.models.contains(s) else { return nil }
        return s
    }
    /// The model for the next request.
    static var currentModel: String { load().model }
    static var holdToTalk: Bool { UserDefaults.standard.object(forKey: "holdToTalk") as? Bool ?? true }
    /// What is wrong with config.json, for the menu and --check.
    var problem: String?

    static let home = FileManager.default.homeDirectoryForCurrentUser
    static let own = home.appendingPathComponent(".config/voice-use", isDirectory: true)
    static let ownFile = own.appendingPathComponent("config.json")
    static let logs = home.appendingPathComponent("Library/Logs/Voice Use", isDirectory: true)
    /// History (SQLite + audio) and status.json.
    static let support = home.appendingPathComponent("Library/Application Support/Voice Use", isDirectory: true)

    /// transcribe.mjs loadKey: printable ASCII, 16-200 long. Surrounding whitespace (a pasted newline) is forgiven.
    static func validKey(_ key: String?) -> String? {
        guard let key = key?.trimmingCharacters(in: .whitespacesAndNewlines),
              key.range(of: #"^[\x21-\x7e]{16,200}$"#, options: .regularExpression) != nil else { return nil }
        return key
    }

    private static func json(_ url: URL) -> (object: [String: Any]?, present: Bool, broken: Bool) {
        guard let data = try? Data(contentsOf: url) else { return (nil, false, false) }
        guard let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return (nil, true, true) }
        return (object, true, false)
    }

    static func load(environment: [String: String] = ProcessInfo.processInfo.environment, file: URL = ownFile) -> Config {
        var config = Config()
        let own = json(file)
        if own.broken { config.problem = "~/.config/voice-use/config.json is not valid JSON" }
        if let key = validKey(environment["ELEVENLABS_API_KEY"]) { config.apiKey = key; config.keySource = "ELEVENLABS_API_KEY" }
        else if let key = validKey(own.object?["apiKey"] as? String) { config.apiKey = key; config.keySource = "~/.config/voice-use/config.json" }
        if config.apiKey == nil, own.object?["apiKey"] != nil, config.problem == nil {
            config.problem = "config.json apiKey must be 16-200 printable characters, no spaces"
        }

        config.language = validLanguage(own.object?["language"])
        if let model = own.object?["model"] {
            if let valid = validModel(model) { config.model = valid }
            else if config.problem == nil { config.problem = "config.json model must be \"scribe_v2\" or \"scribe_v3\"" }
        }
        if let n = own.object?["keyterms"] as? Int, (1...1000).contains(n) { config.keyterms = n }

        var candidates: [URL] = []
        if let path = own.object?["dictionary"] as? String { candidates.append(URL(fileURLWithPath: (path as NSString).expandingTildeInPath)) }
        candidates.append(self.own.appendingPathComponent("vocabulary.json"))
        for url in candidates {
            if let loaded = VoiceDictionary.cached(url) { config.dictionaryFile = url; config.dictionary = loaded; break }
        }
        if let v = own.object?["trailingSpace"] as? Bool { config.trailingSpace = v }
        if let v = own.object?["holdSeconds"] as? Double, (0.1...2).contains(v) { config.holdSeconds = v }
        if let v = own.object?["copyToClipboard"] as? Bool { config.copyToClipboard = v }
        if let v = own.object?["carbonRecheck"] as? Bool { config.carbonRecheck = v }
        if let v = own.object?["carbonMinSeconds"] as? Double, (1...600).contains(v) { config.carbonMinSeconds = v }
        config.openrouterKey = Carbon.validKey(environment["OPENROUTER_API_KEY"]) ?? Carbon.validKey(own.object?["openrouterKey"] as? String)
        // v0.1.1 had "keepAudio" in config.json; it seeds the menu toggle once.
        if let v = own.object?["keepAudio"] as? Bool, UserDefaults.standard.object(forKey: "keepAudio") == nil { UserDefaults.standard.set(v, forKey: "keepAudio") }
        return config
    }

    /// Whether this clip gets the Carbon re-check: switched on, an OpenRouter key, long enough.
    func carbonApplies(seconds: Double) -> Bool {
        carbonRecheck && openrouterKey != nil && seconds >= carbonMinSeconds
    }

    /// This recording's keyterms: the dictionary plus what's on screen (front app name, window title).
    func keyterms(onScreen: [String] = []) -> [String] {
        Keyterms.pick(app: Keyterms.app(onScreen, max: keyterms), dictionary: dictionary.terms, n: keyterms, pinned: dictionary.pinned)
    }
}

extension VoiceDictionary {
    private static var cache: (url: URL, modified: Date, loaded: Loaded)?
    private static let cacheLock = NSLock()
    /// The parsed, ranked dictionary; re-read only when the file changes (227 KB of JSON otherwise on every dictation).
    static func cached(_ url: URL) -> Loaded? {
        guard let modified = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date else { return nil }
        cacheLock.lock(); defer { cacheLock.unlock() }
        if let cache, cache.url == url, cache.modified == modified { return cache.loaded }
        guard let loaded = load(url) else { return nil }
        cache = (url, modified, loaded)
        return loaded
    }
}

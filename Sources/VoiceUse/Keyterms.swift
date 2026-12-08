import Foundation

/// Keyterm cleanup and selection, character for character the same as vocab/vocabulary.mjs normalizeTerm()/pick():
/// a term is 2-49 characters, at most 5 words, has a letter, and nothing Scribe rejects (no email, URL or path);
/// pick() takes pinned dictionary terms, then on-screen terms up to half, then the dictionary best first, then the
/// rest, deduped without case. The tests compare both against recorded Node answers (vectors/vocabulary.json).
/// Lengths are UTF-16, as in JavaScript.
enum Keyterms {
    private static func regex(_ pattern: String) -> NSRegularExpression { try! NSRegularExpression(pattern: pattern) }
    private static let junk = regex(#"[^\p{L}\p{N} .'&+_-]+"#)
    private static let spaces = regex(#"\s+"#)
    private static let rejects = regex(#"[@/\\:<>{}\[\]]|(?<![A-Za-z0-9_])https?(?![A-Za-z0-9_])"#)
    private static let edges = regex(#"^[-.'&+_ ]+|[-.'&+_ ]+$"#)
    private static let appEdges = regex(#"^[-.'&+_]+|[-.'&+_]+$"#)
    private static let letter = regex(#"\p{L}"#)
    private static let capital = regex(#"^\p{Lu}"#)
    private static let named = regex(#".\p{Lu}|\p{N}|\p{L}[-_.]\p{L}"#)

    private static func has(_ re: NSRegularExpression, _ s: String) -> Bool { re.firstMatch(in: s, range: NSRange(s.startIndex..., in: s)) != nil }
    private static func replace(_ re: NSRegularExpression, _ s: String, _ with: String) -> String {
        re.stringByReplacingMatches(in: s, range: NSRange(s.startIndex..., in: s), withTemplate: with)
    }
    /// JavaScript's trim() on what's left after `junk`: spaces only.
    private static func clean(_ raw: String) -> String {
        replace(spaces, replace(junk, raw.precomposedStringWithCompatibilityMapping, " "), " ").trimmingCharacters(in: .whitespaces)
    }

    /// One term as Scribe takes it, or nil: 2-49 characters, at most 5 words, a letter in it, nothing
    /// Scribe rejects, no email, URL, path or sentence.
    static func normalize(_ raw: String) -> String? {
        guard raw.utf16.count <= 200, !has(rejects, raw) else { return nil }
        let term = replace(edges, clean(raw), "")
        guard term.utf16.count >= 2, term.utf16.count < 50, has(letter, term), term.split(separator: " ", omittingEmptySubsequences: false).count <= 5 else { return nil }
        return term
    }

    /// The app's vocabulary (what's on screen: here the front app's name and window title) as keyterms:
    /// a short name stays whole ("Browser Use"), a long title gives only its unusual words (Datadog, bu-cloud).
    static func app(_ vocabulary: [String], max: Int) -> [String] {
        var out: [String] = [], seen = Set<String>()
        func add(_ raw: String) {
            let term = replace(appEdges, raw, "")
            let key = term.lowercased()
            if out.count < max, term.utf16.count > 1, term.utf16.count < 50, has(letter, term), !seen.contains(key) { out.append(term); seen.insert(key) }
        }
        for raw in vocabulary.prefix(500) {
            let cleaned = clean(raw)
            let words = cleaned.split(separator: " ").map(String.init)
            if !words.isEmpty, words.count <= 3, cleaned.utf16.count < 50 { add(cleaned) }
            else { for (i, word) in words.enumerated() where (i > 0 && has(capital, word)) || has(named, word) { add(word) } }
        }
        return out
    }

    /// One job's keyterms: pinned dictionary terms, the app's (what's on screen now) up to half, the
    /// dictionary best first, then the rest of the app's. Deduped without case, at most n.
    static func pick(app: [String], dictionary: [String], n: Int, pinned: Int) -> [String] {
        var out: [String] = [], seen = Set<String>()
        func add(_ raw: String) {
            guard let term = normalize(raw), out.count < n, !seen.contains(term.lowercased()) else { return }
            out.append(term); seen.insert(term.lowercased())
        }
        let pinned = min(max(pinned, 0), dictionary.count)
        dictionary.prefix(pinned).forEach(add)
        app.prefix(Int((Double(n) / 2).rounded(.up))).forEach(add)
        dictionary.dropFirst(pinned).forEach(add)
        app.forEach(add)
        return out
    }
}

/// The voice dictionary on disk: vocab/build.mjs's vocabulary.json ({entries: [{term, weight, pinned}]}),
/// or a plain JSON array of terms written by hand. Terms only, never sentences.
enum VoiceDictionary {
    struct Entry: Decodable {
        let term: String
        let weight: Double?
        let pinned: Bool?
    }
    struct Loaded: Equatable {
        var terms: [String]
        var pinned: Int
        var count: Int { terms.count }
        static let empty = Loaded(terms: [], pinned: 0)
    }

    /// vocabulary.mjs rank(): pinned first, weight down, then code points of the lowercased term, then
    /// of the case-swapped term.
    static func rank(_ entries: [Entry]) -> [Entry] {
        func points(_ a: String, _ b: String) -> Int {
            let x = a.unicodeScalars.map(\.value), y = b.unicodeScalars.map(\.value)
            return x.lexicographicallyPrecedes(y) ? -1 : (y.lexicographicallyPrecedes(x) ? 1 : 0)
        }
        func swapCase(_ t: String) -> String {
            String(t.map { c in let s = String(c); return s == s.lowercased() ? Character(s.uppercased()) : Character(s.lowercased()) })
        }
        return entries.sorted { a, b in
            let pa = a.pinned == true ? 1 : 0, pb = b.pinned == true ? 1 : 0
            if pa != pb { return pa > pb }
            let wa = a.weight ?? 0, wb = b.weight ?? 0
            if wa != wb { return wa > wb }
            let p = points(a.term.lowercased(), b.term.lowercased())
            if p != 0 { return p < 0 }
            return points(swapCase(a.term), swapCase(b.term)) < 0
        }
    }

    static func parse(_ data: Data) -> Loaded? {
        struct File: Decodable { let entries: [Entry] }
        if let file = try? JSONDecoder().decode(File.self, from: data) {
            let ranked = rank(file.entries)
            return Loaded(terms: ranked.map(\.term), pinned: ranked.filter { $0.pinned == true }.count)
        }
        if let plain = try? JSONDecoder().decode([String].self, from: data) { return Loaded(terms: plain, pinned: 0) }
        return nil
    }

    static func load(_ url: URL) -> Loaded? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return parse(data)
    }
}

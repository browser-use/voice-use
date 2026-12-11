import XCTest
@testable import VoiceUse

/// The keyterm code against recorded vectors (vectors/vocabulary.json: vocab/vocabulary.mjs's answers in Node).
final class KeytermsTests: XCTestCase {
    struct Vectors: Decodable {
        let terms: [[String?]]
        let picks: [Pick]
        let rank: Rank
        struct Pick: Decodable {
            let app: [String], dictionary: [String], n: Int, pinned: Int, expected: [String]
            init(from decoder: Decoder) throws {
                var c = try decoder.unkeyedContainer()
                app = try c.decode([String].self); dictionary = try c.decode([String].self)
                n = try c.decode(Int.self); pinned = try c.decode(Int.self); expected = try c.decode([String].self)
            }
        }
        struct Rank: Decodable { let entries: [VoiceDictionary.Entry]; let ranked: [String] }
    }
    static let vectors: Vectors = {
        let url = Bundle.module.url(forResource: "vocabulary", withExtension: "json", subdirectory: "vectors")!
        return try! JSONDecoder().decode(Vectors.self, from: try! Data(contentsOf: url))
    }()

    func testNormalizeMatchesNode() {
        for pair in Self.vectors.terms {
            XCTAssertEqual(Keyterms.normalize(pair[0]!), pair[1], "normalize(\(pair[0]!))")
        }
    }

    func testPickMatchesNode() {
        for p in Self.vectors.picks {
            XCTAssertEqual(Keyterms.pick(app: Keyterms.app(p.app, max: p.n), dictionary: p.dictionary, n: p.n, pinned: p.pinned), p.expected)
        }
    }

    func testRankMatchesNode() {
        XCTAssertEqual(VoiceDictionary.rank(Self.vectors.rank.entries).map(\.term), Self.vectors.rank.ranked)
    }

    func testDictionaryFileFormats() {
        let entries = #"{"version":1,"entries":[{"term":"Datadog","weight":3,"pinned":false},{"term":"Alice","weight":9,"pinned":false},{"term":"hordr","weight":1,"pinned":true}]}"#
        XCTAssertEqual(VoiceDictionary.parse(Data(entries.utf8)), .init(terms: ["hordr", "Alice", "Datadog"], pinned: 1))
        XCTAssertEqual(VoiceDictionary.parse(Data(#"["Tinybird","bu-cloud"]"#.utf8)), .init(terms: ["Tinybird", "bu-cloud"], pinned: 0))
        XCTAssertNil(VoiceDictionary.parse(Data("nope".utf8)))
    }

    func testFormIsFieldForField() {
        let body = String(decoding: Scribe.form(Data("AUDIO".utf8), terms: ["Tinybird", "bu-cloud"], boundary: "B"), as: UTF8.self)
        XCTAssertEqual(body, "--B\r\nContent-Disposition: form-data; name=\"model_id\"\r\n\r\nscribe_v2\r\n"
            + "--B\r\nContent-Disposition: form-data; name=\"file\"; filename=\"voice.m4a\"\r\nContent-Type: audio/mp4\r\n\r\nAUDIO\r\n"
            + "--B\r\nContent-Disposition: form-data; name=\"tag_audio_events\"\r\n\r\nfalse\r\n"
            + "--B\r\nContent-Disposition: form-data; name=\"no_verbatim\"\r\n\r\ntrue\r\n"
            + "--B\r\nContent-Disposition: form-data; name=\"timestamps_granularity\"\r\n\r\nnone\r\n"
            + "--B\r\nContent-Disposition: form-data; name=\"keyterms\"\r\n\r\nTinybird\r\n"
            + "--B\r\nContent-Disposition: form-data; name=\"keyterms\"\r\n\r\nbu-cloud\r\n--B--\r\n")
    }

    func testKeyValidation() {
        XCTAssertNil(Config.validKey(nil)); XCTAssertNil(Config.validKey("short")); XCTAssertNil(Config.validKey("has space in it 1234567"))
        XCTAssertEqual(Config.validKey("sk_0123456789abcdef0123"), "sk_0123456789abcdef0123")
    }

    func testLanguageCodeOnlyWhenPreferred() {
        let auto = String(decoding: Scribe.form(Data("A".utf8), terms: [], boundary: "B"), as: UTF8.self)
        XCTAssertFalse(auto.contains("language_code"))
        let en = String(decoding: Scribe.form(Data("A".utf8), terms: [], language: "en", boundary: "B"), as: UTF8.self)
        XCTAssertTrue(en.contains("name=\"language_code\"\r\n\r\nen\r\n"))
        XCTAssertEqual(Config.validLanguage(" EN "), "en")
        XCTAssertNil(Config.validLanguage("english"))
        XCTAssertNil(Config.validLanguage(""))
    }

    func testDefaultSendsWholeDictionaryUpTo201() {
        var config = Config()
        XCTAssertEqual(config.keyterms, 201)
        let terms = (1...250).map { "Term\($0)" }
        config.dictionary = VoiceDictionary.Loaded(terms: terms, pinned: 0)
        XCTAssertEqual(config.keyterms().count, 201)
        XCTAssertEqual(config.keyterms(), Array(terms.prefix(201)))
    }

    func testModelDefaultsToV2AndConfigMayPickV3() {
        XCTAssertEqual(Config().model, "scribe_v2")
        let v3 = String(decoding: Scribe.form(Data("A".utf8), terms: [], model: "scribe_v3", boundary: "B"), as: UTF8.self)
        XCTAssertTrue(v3.hasPrefix("--B\r\nContent-Disposition: form-data; name=\"model_id\"\r\n\r\nscribe_v3\r\n"))
        XCTAssertEqual(Config.validModel(" Scribe_V3 "), "scribe_v3")
        XCTAssertEqual(Config.validModel("scribe_v2"), "scribe_v2")
        XCTAssertNil(Config.validModel("scribe_v1"))
        XCTAssertNil(Config.validModel(3))
    }
}

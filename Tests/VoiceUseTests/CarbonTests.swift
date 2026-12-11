import XCTest
import AVFoundation
@testable import VoiceUse

/// The Carbon re-check: when it runs (off by default, 30 s+, OpenRouter keys only), what it sends, and that any
/// failure or rewrite keeps Scribe's text.
final class CarbonTests: XCTestCase {
    var dir: URL!
    var server: Process?

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("carbon-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }
    override func tearDown() { server?.terminate(); server = nil; try? FileManager.default.removeItem(at: dir) }

    func config(_ json: String, env: [String: String] = [:]) throws -> Config {
        let file = dir.appendingPathComponent("config.json")
        try json.write(to: file, atomically: true, encoding: .utf8)
        return Config.load(environment: env, file: file)
    }

    // MARK: Gating

    func testOffByDefault() throws {
        XCTAssertFalse(Config().carbonRecheck)
        let c = try config(#"{"openrouterKey": "sk-or-v1-0123456789abcdef0123"}"#)
        XCTAssertFalse(c.carbonRecheck)
        XCTAssertFalse(c.carbonApplies(seconds: 120))
    }

    func testOnOnlyForClipsOfThirtySecondsOrMore() throws {
        let c = try config(#"{"carbonRecheck": true, "openrouterKey": "sk-or-v1-0123456789abcdef0123"}"#)
        XCTAssertEqual(c.carbonMinSeconds, 30)
        XCTAssertFalse(c.carbonApplies(seconds: 29.9))
        XCTAssertTrue(c.carbonApplies(seconds: 30))
        let lower = try config(#"{"carbonRecheck": true, "carbonMinSeconds": 10, "openrouterKey": "sk-or-v1-0123456789abcdef0123"}"#)
        XCTAssertTrue(lower.carbonApplies(seconds: 12))
    }

    func testGoogleKeyIsRefused() throws {
        let c = try config(#"{"carbonRecheck": true, "openrouterKey": "AIzaSyFakeFakeFakeFakeFakeFakeFake"}"#,
                           env: ["OPENROUTER_API_KEY": "AIzaSyAnotherFakeFakeFakeFakeFake"])
        XCTAssertNil(c.openrouterKey)
        XCTAssertFalse(c.carbonApplies(seconds: 60))
        XCTAssertNil(Carbon.validKey("AIzaSyFakeFakeFakeFakeFakeFakeFake"))
        XCTAssertNil(Carbon.validKey("sk-or-short"))
        XCTAssertEqual(Carbon.validKey(" sk-or-v1-0123456789abcdef0123\n"), "sk-or-v1-0123456789abcdef0123")
    }

    func testNoKeyMeansNoRecheck() throws {
        let c = try config(#"{"carbonRecheck": true}"#)
        XCTAssertNil(c.openrouterKey)
        XCTAssertFalse(c.carbonApplies(seconds: 60))
        let fromEnv = try config(#"{"carbonRecheck": true}"#, env: ["OPENROUTER_API_KEY": "sk-or-v1-0123456789abcdef0123"])
        XCTAssertTrue(fromEnv.carbonApplies(seconds: 60))
    }

    // MARK: Guards

    func testWildRewriteIsRejected() {
        let draft = "Ship it to post hoc and tiny bird today."
        XCTAssertEqual(Carbon.accept(draft: draft, fixed: "Ship it to PostHog and Tinybird today."), "Ship it to PostHog and Tinybird today.")
        XCTAssertNil(Carbon.accept(draft: draft, fixed: draft), "no change")
        XCTAssertNil(Carbon.accept(draft: draft, fixed: ""), "empty")
        XCTAssertNil(Carbon.accept(draft: draft, fixed: "Ship."), "too short")
        XCTAssertNil(Carbon.accept(draft: draft, fixed: draft + " Here is the corrected transcript with notes."), "too long")
    }

    func testCleanStripsFences() {
        XCTAssertEqual(Carbon.clean("```\nHello PostHog\n```"), "Hello PostHog")
        XCTAssertEqual(Carbon.clean("  Hello  \n"), "Hello")
    }

    func testUniqueRange() {
        XCTAssertEqual(Carbon.uniqueRange(of: "post hoc", in: "a post hoc b"), NSRange(location: 2, length: 8))
        XCTAssertNil(Carbon.uniqueRange(of: "post hoc", in: "post hoc and post hoc"), "twice: ambiguous")
        XCTAssertNil(Carbon.uniqueRange(of: "post hoc", in: "nothing here"))
        XCTAssertEqual(Carbon.uniqueRange(of: "b", in: "🙂 b"), NSRange(location: 3, length: 1), "UTF-16 offsets, as AX counts")
    }

    // MARK: Audio

    func tone(seconds: Double) throws -> URL {
        let url = dir.appendingPathComponent("tone.m4a")
        let format = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1)!
        let file = try AVAudioFile(forWriting: url, settings: Recorder.settings, commonFormat: .pcmFormatFloat32, interleaved: false)
        let frames = AVAudioFrameCount(48_000 * seconds)
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames)!
        buffer.frameLength = frames
        for i in 0..<Int(frames) { buffer.floatChannelData![0][i] = 0.3 * sin(Float(i) * 2 * .pi * 440 / 48_000) }
        try file.write(from: buffer)
        return url
    }

    func testClipBecomesSixteenKilohertzMonoWav() throws {
        let wav = try Carbon.wav(from: try tone(seconds: 1))
        XCTAssertEqual(String(decoding: wav.prefix(4), as: UTF8.self), "RIFF")
        XCTAssertEqual(String(decoding: wav[8..<12], as: UTF8.self), "WAVE")
        let rate = wav[24..<28].withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) }
        let channels = wav[22..<24].withUnsafeBytes { $0.loadUnaligned(as: UInt16.self) }
        XCTAssertEqual(rate, 16_000); XCTAssertEqual(channels, 1)
        XCTAssertEqual(Double(wav.count - 44), 32_000, accuracy: 4_000, "about 1 s of 16-bit samples")
    }

    // MARK: Against a local mock

    func start(_ plan: [[String: Any]]) throws -> URL {
        let script = dir.appendingPathComponent("mock.py")
        try """
        import http.server, json, sys, time
        plan = json.load(open(sys.argv[2]))
        log = open(sys.argv[3], "a")
        class H(http.server.BaseHTTPRequestHandler):
            def do_POST(self):
                body = self.rfile.read(int(self.headers.get("Content-Length", 0)))
                log.write(json.dumps({"auth": self.headers.get("Authorization"), "body": json.loads(body)}) + "\\n"); log.flush()
                step = plan.pop(0) if len(plan) > 1 else plan[0]
                time.sleep(step.get("delay", 0))
                data = json.dumps(step.get("body", {})).encode()
                self.send_response(step["status"]); self.send_header("Content-Type", "application/json"); self.send_header("Content-Length", str(len(data))); self.end_headers(); self.wfile.write(data)
            def log_message(self, *a): pass
        http.server.ThreadingHTTPServer(("127.0.0.1", int(sys.argv[1])), H).serve_forever()
        """.write(to: script, atomically: true, encoding: .utf8)
        let port = Int.random(in: 40000..<50000)
        let planFile = dir.appendingPathComponent("plan.json")
        try JSONSerialization.data(withJSONObject: plan).write(to: planFile)
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        p.arguments = ["-I", script.path, String(port), planFile.path, dir.appendingPathComponent("log.jsonl").path]
        try p.run()
        server = p
        Thread.sleep(forTimeInterval: 0.6)
        return URL(string: "http://127.0.0.1:\(port)/api/v1/chat/completions")!
    }
    func requests() -> [[String: Any]] {
        (try? String(contentsOf: dir.appendingPathComponent("log.jsonl"), encoding: .utf8))?.split(separator: "\n").compactMap { try? JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any] } ?? []
    }
    func answer(_ text: String) -> [String: Any] { ["status": 200, "body": ["choices": [["message": ["content": text]]]]] }

    func testRequestCarriesModelAudioDictionaryAndDraft() async throws {
        let url = try start([answer("Ship it to PostHog today.")])
        let fixed = await Carbon.recheck(audio: try tone(seconds: 1), draft: "Ship it to post hoc today.", dictionary: ["PostHog", "Tinybird"],
                                         key: "sk-or-v1-0123456789abcdef0123", to: url)
        XCTAssertEqual(fixed, "Ship it to PostHog today.")
        let r = requests()
        XCTAssertEqual(r.count, 1)
        XCTAssertEqual(r[0]["auth"] as? String, "Bearer sk-or-v1-0123456789abcdef0123")
        let body = r[0]["body"] as! [String: Any]
        XCTAssertEqual(body["model"] as? String, "google/gemini-4-carbon")
        XCTAssertEqual(body["temperature"] as? Int, 0)
        XCTAssertEqual((body["reasoning"] as? [String: Any])?["effort"] as? String, "low")
        let content = ((body["messages"] as! [[String: Any]])[0]["content"]) as! [[String: Any]]
        XCTAssertEqual(content.map { $0["type"] as? String }, ["text", "input_audio"])
        let prompt = content[0]["text"] as! String
        XCTAssertTrue(prompt.hasPrefix("This is a voice dictation and a fast draft transcript of it."))
        XCTAssertTrue(prompt.contains("Dictionary (names the speaker often says): PostHog, Tinybird\n"))
        XCTAssertTrue(prompt.hasSuffix("Draft:\nShip it to post hoc today."))
        let audio = content[1]["input_audio"] as! [String: Any]
        XCTAssertEqual(audio["format"] as? String, "wav")
        let wav = Data(base64Encoded: audio["data"] as! String)!
        XCTAssertEqual(String(decoding: wav.prefix(4), as: UTF8.self), "RIFF")
    }

    func testServerErrorKeepsTheDraft() async throws {
        let url = try start([["status": 500, "body": ["error": "boom"]]])
        let fixed = await Carbon.recheck(audio: try tone(seconds: 1), draft: "Ship it to post hoc today.", dictionary: ["PostHog"],
                                         key: "sk-or-v1-0123456789abcdef0123", to: url)
        XCTAssertNil(fixed)
    }

    func testRewriteFromTheModelKeepsTheDraft() async throws {
        let url = try start([answer("Sure! Here is the corrected transcript of your dictation: Ship it to PostHog today.")])
        let fixed = await Carbon.recheck(audio: try tone(seconds: 1), draft: "Ship it to post hoc today.", dictionary: ["PostHog"],
                                         key: "sk-or-v1-0123456789abcdef0123", to: url)
        XCTAssertNil(fixed)
    }

    func testUnreadableAudioKeepsTheDraftWithoutCalling() async throws {
        let url = try start([answer("x")])
        let junk = dir.appendingPathComponent("junk.m4a")
        try Data(repeating: 7, count: 100).write(to: junk)
        let fixed = await Carbon.recheck(audio: junk, draft: "hello", dictionary: [], key: "sk-or-v1-0123456789abcdef0123", to: url)
        XCTAssertNil(fixed)
        XCTAssertEqual(requests().count, 0)
    }
}

/// The re-check inside the real Session: off = never called; on + long clip = history and last transcript get the fix.
@MainActor
final class CarbonSessionTests: XCTestCase {
    var dir: URL!
    var mic: SessionTests.FakeMic!
    var session: Session!
    var pasted: [String] = []
    var swapped: [(String, String)] = []
    final class Calls: @unchecked Sendable { var n = 0; var draft = ""; var dictionary: [String] = []; var key = "" }

    override func setUp() async throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("carbon-session-\(UUID().uuidString)")
        mic = SessionTests.FakeMic()
        session = Session(recorder: mic)
        session.history = History(directory: dir)
        session.microphoneAuthorized = { true }
        session.paste = { [weak self] text, _ in self?.pasted.append(text) }
        session.replaceInApp = { [weak self] old, new, _ in self?.swapped.append((old, new)); return true }
        session.transcribe = { _, _, _ in Scribe.Heard(text: "ship it to post hoc", language: "eng") }
        session.holdToTalk = { true }
        UserDefaults.standard.set(true, forKey: "keepAudio")
    }
    override func tearDown() { try? FileManager.default.removeItem(at: dir) }

    func configure(on: Bool) {
        session.loadConfig = {
            var c = Config(); c.apiKey = "fake-key-for-testing"; c.trailingSpace = false; c.copyToClipboard = false
            c.carbonRecheck = on; c.openrouterKey = "sk-or-v1-0123456789abcdef0123"
            c.dictionary = .init(terms: ["PostHog", "Tinybird"], pinned: 0)
            return c
        }
    }
    func dictate(seconds: Double) {
        mic.seconds = seconds
        session.pushStart()
        session.pushEnd(held: 1.2, holdSeconds: 0.3)
    }
    func settle(_ seconds: Double = 2, until done: @escaping () -> Bool) async {
        let end = Date().addingTimeInterval(seconds)
        while !done(), Date() < end { try? await Task.sleep(for: .milliseconds(20)) }
    }

    func testOffNeverRechecks() async {
        configure(on: false)
        let calls = Calls()
        session.recheck = { _, _, _, _ in calls.n += 1; return "x" }
        dictate(seconds: 45)
        await settle { self.session.history.count == 1 && self.session.state == .idle }
        try? await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(calls.n, 0)
        XCTAssertEqual(pasted, ["ship it to post hoc"])
        XCTAssertEqual(session.history.recent().map(\.text), ["ship it to post hoc"])
    }

    func testShortClipIsNotRechecked() async {
        configure(on: true)
        let calls = Calls()
        session.recheck = { _, _, _, _ in calls.n += 1; return "x" }
        dictate(seconds: 12)
        await settle { self.session.history.count == 1 && self.session.state == .idle }
        try? await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(calls.n, 0)
    }

    func testLongClipGetsTheFixInHistoryAndApp() async {
        configure(on: true)
        let calls = Calls()
        session.recheck = { clip, draft, dictionary, key in
            calls.n += 1; calls.draft = draft; calls.dictionary = dictionary; calls.key = key
            XCTAssertTrue(FileManager.default.fileExists(atPath: clip.path), "a copy of the clip, not the one history moved")
            return "ship it to PostHog"
        }
        dictate(seconds: 31)
        await settle { self.session.history.recent().first?.text == "ship it to PostHog" && !self.swapped.isEmpty }
        XCTAssertEqual(pasted, ["ship it to post hoc"], "Scribe's text pastes first, untouched")
        XCTAssertEqual(calls.n, 1)
        XCTAssertEqual(calls.draft, "ship it to post hoc")
        XCTAssertEqual(calls.dictionary, ["PostHog", "Tinybird"])
        XCTAssertEqual(calls.key, "sk-or-v1-0123456789abcdef0123")
        XCTAssertEqual(session.history.recent().map(\.text), ["ship it to PostHog"])
        XCTAssertEqual(session.lastText, "ship it to PostHog")
        XCTAssertEqual(swapped.map(\.0), ["ship it to post hoc"]); XCTAssertEqual(swapped.map(\.1), ["ship it to PostHog"])
    }

    func testFailedRecheckKeepsScribesText() async {
        configure(on: true)
        let calls = Calls()
        session.recheck = { _, _, _, _ in calls.n += 1; return nil }
        dictate(seconds: 31)
        await settle { calls.n == 1 }
        try? await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(session.history.recent().map(\.text), ["ship it to post hoc"])
        XCTAssertEqual(session.lastText, "ship it to post hoc")
        XCTAssertTrue(swapped.isEmpty)
    }
}

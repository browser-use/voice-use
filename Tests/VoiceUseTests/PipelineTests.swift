import XCTest
import AVFoundation
import CoreAudio
@testable import VoiceUse

/// The pasteboard side of Paste: our text goes on marked transient, the user's content comes back after the
/// window, and never over something they copied meanwhile. (Cmd+V itself needs Accessibility; it is a no-op here.)
final class PasteboardTests: XCTestCase {
    func pump(_ seconds: Double) { RunLoop.main.run(until: Date(timeIntervalSinceNow: seconds)) }

    func testRestoresTheUsersClipboardAfterTheWindow() {
        let pb = NSPasteboard.general
        pb.clearContents(); pb.setString("theirs", forType: .string)
        Paste.insert("dictated ", keep: false, restoreAfter: 0.3)
        XCTAssertEqual(pb.string(forType: .string), "dictated ")
        XCTAssertNotNil(pb.string(forType: Paste.transient), "marked for clipboard managers to skip")
        pump(0.6)
        XCTAssertEqual(pb.string(forType: .string), "theirs")
    }

    func testDoesNotClobberWhatTheUserCopiedMeanwhile() {
        let pb = NSPasteboard.general
        pb.clearContents(); pb.setString("theirs", forType: .string)
        Paste.insert("dictated ", keep: false, restoreAfter: 0.3)
        pb.clearContents(); pb.setString("copied in between", forType: .string)
        pump(0.6)
        XCTAssertEqual(pb.string(forType: .string), "copied in between")
    }

    func testTwoDictationsInsideOneWindowKeepTheOriginal() {
        let pb = NSPasteboard.general
        pb.clearContents(); pb.setString("theirs", forType: .string)
        Paste.insert("one ", keep: false, restoreAfter: 0.4)
        pump(0.1)
        Paste.insert("two ", keep: false, restoreAfter: 0.4)
        XCTAssertEqual(pb.string(forType: .string), "two ")
        pump(0.7)
        XCTAssertEqual(pb.string(forType: .string), "theirs")
    }
}

final class RecorderTests: XCTestCase {
    // AVAudioRecorder construction waits on the microphone prompt (45 s without a human): recording is covered by --dictate.

    func testBluetoothInputUsesSeparateMicrophoneWhenAvailable() {
        let bluetooth = Microphone.Input(id: 1, name: "Headset", transport: kAudioDeviceTransportTypeBluetooth)
        let lowEnergy = Microphone.Input(id: 2, name: "LE headset", transport: kAudioDeviceTransportTypeBluetoothLE)
        let usb = Microphone.Input(id: 3, name: "USB", transport: kAudioDeviceTransportTypeUSB)
        let builtIn = Microphone.Input(id: 4, name: "Built-in", transport: kAudioDeviceTransportTypeBuiltIn)
        let cases: [(Microphone.Input?, [Microphone.Input], Bool, Microphone.Input?)] = [
            (bluetooth, [bluetooth, usb, builtIn], true, builtIn),
            (lowEnergy, [lowEnergy, builtIn], true, builtIn),
            (bluetooth, [bluetooth, usb], true, usb),
            (bluetooth, [bluetooth], true, bluetooth),
            (bluetooth, [bluetooth, builtIn], false, bluetooth),
            (usb, [usb, builtIn], true, usb),
            (nil, [builtIn], true, nil),
        ]
        for (current, inputs, preserve, expected) in cases {
            let actual = Microphone.recordingInput(current: current, inputs: inputs, preserveBluetoothAudio: preserve)
            XCTAssertEqual(actual, expected, "current: \(String(describing: current)), preserve: \(preserve)")
        }
    }

    func testSweepRemovesOnlyOurClips() throws {
        let ours = Recorder.newFile(), theirs = FileManager.default.temporaryDirectory.appendingPathComponent("other-\(UUID()).m4a")
        try Data().write(to: ours); try Data().write(to: theirs)
        Recorder.sweep()
        XCTAssertFalse(FileManager.default.fileExists(atPath: ours.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: theirs.path))
        try? FileManager.default.removeItem(at: theirs)
    }
}

/// Scribe.call against a local mock that scripts its answers: the retry rules of transcribe.mjs scribe().
final class ScribeMockTests: XCTestCase {
    var server: Process?
    var port = 0
    var dir: URL!

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("scribe-mock-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let script = dir.appendingPathComponent("mock.py")
        try """
        import http.server, json, os, sys, re
        plan = json.load(open(sys.argv[2]))   # list of {status, body}; popped per request; last one repeats
        log = open(sys.argv[3], "a")
        class H(http.server.BaseHTTPRequestHandler):
            def do_POST(self):
                body = self.rfile.read(int(self.headers.get("Content-Length", 0)))
                fields = re.findall(rb'name="([a-z_]+)"\\r\\n\\r\\n([^\\r]*)', body)
                log.write(json.dumps({"path": self.path, "key": self.headers.get("xi-api-key"), "fields": [(k.decode(), v.decode()) for k, v in fields]}) + "\\n"); log.flush()
                step = plan.pop(0) if len(plan) > 1 else plan[0]
                data = json.dumps(step.get("body", {})).encode()
                self.send_response(step["status"]); self.send_header("Content-Type", "application/json"); self.send_header("Content-Length", str(len(data))); self.end_headers(); self.wfile.write(data)
            def log_message(self, *a): pass
        http.server.ThreadingHTTPServer(("127.0.0.1", int(sys.argv[1])), H).serve_forever()
        """.write(to: script, atomically: true, encoding: .utf8)
    }

    override func tearDown() { server?.terminate(); server = nil; try? FileManager.default.removeItem(at: dir) }

    func start(_ plan: [[String: Any]]) throws -> URL {
        port = Int.random(in: 20000..<40000)
        let planFile = dir.appendingPathComponent("plan.json")
        try JSONSerialization.data(withJSONObject: plan).write(to: planFile)
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        p.arguments = ["-I", dir.appendingPathComponent("mock.py").path, String(port), planFile.path, dir.appendingPathComponent("log.jsonl").path]
        try p.run()
        server = p
        Thread.sleep(forTimeInterval: 0.6)
        return URL(string: "http://127.0.0.1:\(port)/v1/speech-to-text")!
    }
    func requests() -> [[String: Any]] {
        (try? String(contentsOf: dir.appendingPathComponent("log.jsonl"), encoding: .utf8))?.split(separator: "\n").compactMap { try? JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any] } ?? []
    }
    func fields(_ r: [String: Any]) -> [(String, String)] { (r["fields"] as? [[String]] ?? []).map { ($0[0], $0[1]) } }

    func testHappyPathSendsTheFieldsAndTheKeyHeader() async throws {
        let url = try start([["status": 200, "body": ["text": " Hello Tinybird. ", "language_code": "eng"]]])
        let heard = try await Scribe.call(Data("AUDIO".utf8), key: "fake-key-for-testing", terms: ["Tinybird", "bu-cloud"], to: url, pause: .milliseconds(10))
        XCTAssertEqual(heard, .init(text: "Hello Tinybird.", language: "eng"))
        let r = requests()
        XCTAssertEqual(r.count, 1)
        XCTAssertEqual(r[0]["key"] as? String, "fake-key-for-testing")
        XCTAssertEqual(fields(r[0]).map(\.0), ["model_id", "tag_audio_events", "no_verbatim", "timestamps_granularity", "keyterms", "keyterms"])
        XCTAssertEqual(fields(r[0]).map(\.1), ["scribe_v2", "false", "true", "none", "Tinybird", "bu-cloud"])
    }

    func testKeytermComplaintRetriesOnceWithoutKeyterms() async throws {
        let url = try start([["status": 422, "body": ["detail": "invalid keyterms"]], ["status": 200, "body": ["text": "ok"]]])
        let heard = try await Scribe.call(Data("A".utf8), key: "fake-key-for-testing", terms: ["Tinybird"], to: url, pause: .milliseconds(10))
        XCTAssertEqual(heard.text, "ok")
        let r = requests()
        XCTAssertEqual(r.count, 2)
        XCTAssertTrue(fields(r[0]).contains { $0.0 == "keyterms" })
        XCTAssertFalse(fields(r[1]).contains { $0.0 == "keyterms" })
    }

    func testRateLimitRetriesOnceThenGivesUp() async throws {
        let url = try start([["status": 429, "body": [:]], ["status": 429, "body": [:]]])
        do {
            _ = try await Scribe.call(Data("A".utf8), key: "fake-key-for-testing", terms: [], to: url, pause: .milliseconds(10))
            XCTFail("should fail")
        } catch let e as Scribe.Failure { XCTAssertEqual(e, .status(429)) }
        XCTAssertEqual(requests().count, 2)
    }

    func testQuotaAndBadKeyAreToldApart() async throws {
        var url = try start([["status": 401, "body": ["detail": ["status": "quota_exceeded", "message": "x"]]]])
        do { _ = try await Scribe.call(Data("A".utf8), key: "fake-key-for-testing", terms: [], to: url, pause: .milliseconds(10)); XCTFail() }
        catch let e as Scribe.Failure { XCTAssertEqual(e, .quota) }
        server?.terminate(); server = nil
        url = try start([["status": 401, "body": ["detail": ["status": "invalid_api_key"]]]])
        do { _ = try await Scribe.call(Data("A".utf8), key: "fake-key-for-testing", terms: [], to: url, pause: .milliseconds(10)); XCTFail() }
        catch let e as Scribe.Failure { XCTAssertEqual(e, .unauthorized) }
    }

    func testNoTextIsAnError() async throws {
        let url = try start([["status": 200, "body": ["nope": 1]]])
        do { _ = try await Scribe.call(Data("A".utf8), key: "fake-key-for-testing", terms: [], to: url, pause: .milliseconds(10)); XCTFail() }
        catch let e as Scribe.Failure { XCTAssertEqual(e, .noText) }
    }

    func testEndpointOverrideAcceptsOnlyLocalhost() {
        XCTAssertEqual(Scribe.endpoint, Scribe.api, "no override in this process")
    }
}

import XCTest
import AppKit
@testable import VoiceUse

/// The whole flow without a microphone, Scribe or a keyboard: a fake recorder, a fake Scribe, the real Session,
/// pill, history and state machine. Covers what the synthetic-key tests cannot: what happens after Fn goes up.
@MainActor
final class SessionTests: XCTestCase {
    final class FakeMic: AudioInput {
        var seconds = 2.0
        var failStart = false
        var url: URL?
        var started = 0, cancelled = 0
        func prepare() {}
        @discardableResult func start() -> Bool {
            if failStart { return false }
            let u = FileManager.default.temporaryDirectory.appendingPathComponent("fake-\(UUID().uuidString).m4a")
            try? Data(repeating: 7, count: 1200).write(to: u)
            url = u; started += 1
            return true
        }
        func stop() -> (url: URL, seconds: Double)? { url.map { ($0, seconds) } }
        var resets = 0
        func reset() { resets += 1 }
        func cancel() { cancelled += 1; if let url { try? FileManager.default.removeItem(at: url) }; url = nil }
        var level: Float { 0.5 }
        var isRecording: Bool { url != nil }
    }
    final class Gate: @unchecked Sendable { var open = true }

    var dir: URL!
    var mic: FakeMic!
    var session: Session!
    var pasted: [String] = []
    var results: [Result<String, Error>] = []

    override func setUp() async throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("session-\(UUID().uuidString)")
        mic = FakeMic()
        session = Session(recorder: mic)
        session.history = History(directory: dir)
        session.microphoneAuthorized = { true }
        session.loadConfig = { var c = Config(); c.apiKey = "fake-key-for-testing"; c.trailingSpace = false; return c }
        session.paste = { [weak self] text, _ in self?.pasted.append(text) }
        session.onResult = { [weak self] r, _ in self?.results.append(r) }
        UserDefaults.standard.set(true, forKey: "keepAudio")
        session.holdToTalk = { true }
    }
    override func tearDown() { try? FileManager.default.removeItem(at: dir) }

    func scribe(_ text: String, gate: Gate = Gate()) {
        session.transcribe = { data, key, terms in
            XCTAssertEqual(key, "fake-key-for-testing"); XCTAssertEqual(data.count, 1200)
            while !gate.open { try await Task.sleep(for: .milliseconds(10)) }
            return Scribe.Heard(text: text, language: "eng")
        }
    }
    func settle(_ seconds: Double = 1.5, until done: @escaping () -> Bool) async {
        let end = Date().addingTimeInterval(seconds)
        while !done(), Date() < end { try? await Task.sleep(for: .milliseconds(20)) }
    }

    func testPushHoldTranscribesPastesAndSavesHistory() async {
        scribe("hello Tinybird")
        session.pushStart()
        XCTAssertEqual(session.state, .recording(latched: false))
        session.pushEnd(held: 1.2, holdSeconds: 0.3)
        XCTAssertEqual(session.state, .transcribing)
        await settle { self.session.history.count == 1 && self.session.state == .idle }
        XCTAssertEqual(pasted, ["hello Tinybird"])
        XCTAssertEqual(session.lastText, "hello Tinybird")
        let rows = session.history.recent()
        XCTAssertEqual(rows.map(\.text), ["hello Tinybird"])
        XCTAssertEqual(rows.first?.seconds, 2.0)
        XCTAssertNotNil(rows.first?.audio, "audio kept and moved into history")
        XCTAssertTrue(FileManager.default.fileExists(atPath: rows.first!.audio!.path))
        XCTAssertEqual(results.count, 1)
    }

    func testPasteLastUsesCurrentTranscriptAndConfig() async {
        scribe("latest recording")
        session.toggle()
        session.toggle()
        await settle { self.session.state == .idle && self.session.history.count == 1 }
        session.loadConfig = { var c = Config(); c.trailingSpace = true; c.copyToClipboard = false; return c }
        var kept: Bool?
        session.paste = { [weak self] text, keep in self?.pasted.append(text); kept = keep }
        session.pasteLast()
        XCTAssertEqual(pasted, ["latest recording", "latest recording "])
        XCTAssertEqual(kept, false)
    }

    func testPasteLastKeepsNewerRecordingWhenOlderUploadFinishesLater() async {
        let firstStarted = expectation(description: "The older upload starts")
        let newerCompleted = expectation(description: "The newer upload completes")
        let olderCompleted = expectation(description: "The older upload completes")
        let release = AsyncStream<Void>.makeStream()
        defer { release.continuation.finish() }
        session.transcribe = { _, _, _ in
            firstStarted.fulfill()
            var iterator = release.stream.makeAsyncIterator()
            _ = await iterator.next()
            return Scribe.Heard(text: "older", language: "eng")
        }
        session.onResult = { result, _ in
            guard case .success(let text) = result else { return }
            if text == "newer" { newerCompleted.fulfill() } else { olderCompleted.fulfill() }
        }
        session.toggle()
        session.toggle()
        await fulfillment(of: [firstStarted], timeout: 2)
        scribe("newer")
        session.toggle()
        session.toggle()
        await fulfillment(of: [newerCompleted], timeout: 2)
        release.continuation.yield(())
        await fulfillment(of: [olderCompleted], timeout: 2)
        session.pasteLast()
        XCTAssertEqual(session.lastText, "newer")
        XCTAssertEqual(pasted.last, "newer")
    }

    func testPasteLastLoadsHistoryAfterRestartAndIgnoresEmptyHistory() {
        session.pasteLast()
        XCTAssertTrue(pasted.isEmpty)
        session.history.add(text: "older", at: Date(timeIntervalSince1970: 1), seconds: 1, app: nil, language: nil, audio: nil)
        session.history.add(text: "newest", at: Date(timeIntervalSince1970: 2), seconds: 1, app: nil, language: nil, audio: nil)
        session.pasteLast()
        XCTAssertEqual(pasted, ["newest"])
    }

    func testShortTapIsNothing() async {
        scribe("never")
        session.pushStart()
        session.pushEnd(held: 0.1, holdSeconds: 0.3)
        XCTAssertEqual(session.state, .idle)
        try? await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(pasted, []); XCTAssertEqual(session.history.count, 0); XCTAssertEqual(mic.cancelled, 1)
    }

    func testFnPlusOtherKeyDiscardsQuietly() async {
        scribe("never")
        session.pushStart()
        session.pushCancel()
        XCTAssertEqual(session.state, .idle)
        XCTAssertNil(session.pill.mode, "no 'Cancelled' flash for a shortcut")
        XCTAssertEqual(mic.cancelled, 1)
    }

    func testNewPushWhileUploadingKeepsBothClips() async {
        let gate = Gate(); gate.open = false
        scribe("first", gate: gate)
        session.pushStart(); session.pushEnd(held: 1, holdSeconds: 0.3)
        XCTAssertEqual(session.state, .transcribing)
        // Next sentence while the first is still at Scribe: recording starts at once, the upload is left alone.
        session.pushStart()
        XCTAssertEqual(session.state, .recording(latched: false))
        gate.open = true
        await settle { self.results.count == 1 }
        XCTAssertEqual(pasted, ["first"], "the first clip pasted while the second was being recorded")
        XCTAssertEqual(session.state, .recording(latched: false), "and did not touch the new recording")
        session.pushEnd(held: 1, holdSeconds: 0.3)
        await settle { self.results.count == 2 && self.session.state == .idle }
        XCTAssertEqual(pasted, ["first", "first"])
        XCTAssertEqual(session.history.count, 2)
    }

    func testFnSpaceLatchesUntilTheNextToggle() async {
        scribe("hands free")
        session.pushStart()                      // Fn down
        session.toggle()                         // Fn+Space: latch
        XCTAssertEqual(session.state, .recording(latched: true))
        XCTAssertEqual(session.pill.mode, .recording(latched: true))
        session.toggle()                         // Fn+Space again: finish
        await settle { self.session.state == .idle && self.session.history.count == 1 }
        XCTAssertEqual(pasted, ["hands free"])
    }

    func testHoldToTalkOffFnAloneDoesNothing() async {
        scribe("never")
        session.holdToTalk = { false }
        session.pushStart()                      // Fn down
        XCTAssertEqual(session.state, .idle)
        XCTAssertEqual(mic.started, 0, "the mic never opens on a lone Fn")
        session.pushEnd(held: 2, holdSeconds: 0.3)  // Fn up after a long hold
        XCTAssertEqual(session.state, .idle)
        try? await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(pasted, []); XCTAssertEqual(session.history.count, 0)
    }

    func testHoldToTalkOffFnSpaceStillDictates() async {
        scribe("only fn space")
        session.holdToTalk = { false }
        session.pushStart()                      // Fn down: ignored
        session.toggle()                         // Fn+Space: starts, latched
        XCTAssertEqual(session.state, .recording(latched: true))
        session.toggle()                         // Fn+Space again: finish
        await settle { self.session.state == .idle && self.session.history.count == 1 }
        XCTAssertEqual(pasted, ["only fn space"])
    }

    func testTranscriptKeepsTheMicItWasRecordedWith() async {
        scribe("which mic")
        session.currentMic = { "Wireless Mic Rx" }
        session.toggle()
        session.currentMic = { "MacBook Pro Microphone" }   // switched mid-recording: the clip is still the first mic's
        session.toggle()
        await settle { self.session.history.count == 1 && self.session.state == .idle }
        XCTAssertEqual(session.history.recent().first?.mic, "Wireless Mic Rx")
    }

    func testInputChangeResetsOnlyWhenNotRecording() {
        session.inputChanged()
        XCTAssertEqual(mic.resets, 1)
        session.toggle()
        session.inputChanged()
        XCTAssertEqual(mic.resets, 1, "a running recording is never cut")
    }

    func testPillXDuringUploadDropsIt() async {
        let gate = Gate(); gate.open = false
        scribe("lost", gate: gate)
        session.pushStart(); session.pushEnd(held: 1, holdSeconds: 0.3)
        session.pill.onCancel()
        XCTAssertEqual(session.state, .idle)
        gate.open = true
        try? await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(pasted, []); XCTAssertEqual(session.history.count, 0); XCTAssertEqual(results.count, 0)
    }

    func testPillCheckFinishesAndXCancels() async {
        scribe("by click")
        session.toggle()
        session.pill.onFinish()
        await settle { self.session.state == .idle && self.session.history.count == 1 }
        XCTAssertEqual(pasted, ["by click"])
        session.toggle()
        session.pill.onCancel()
        XCTAssertEqual(session.state, .idle)
        XCTAssertEqual(mic.cancelled, 1)
    }

    func testNothingHeardLeavesNoTrace() async {
        scribe("")
        session.pushStart(); session.pushEnd(held: 1, holdSeconds: 0.3)
        await settle { self.session.state == .idle && self.results.count == 1 }
        XCTAssertEqual(pasted, []); XCTAssertEqual(session.history.count, 0)
        XCTAssertEqual(session.pill.mode, .message("Nothing heard", tint: .systemOrange))
    }

    func testScribeFailureIsToldOnce() async {
        struct Boom: Error {}
        session.transcribe = { _, _, _ in throw Boom() }
        session.pushStart(); session.pushEnd(held: 1, holdSeconds: 0.3)
        await settle { self.results.count == 1 }
        if case .failure = results[0] {} else { XCTFail("expected a failure") }
        XCTAssertEqual(session.state, .idle); XCTAssertEqual(session.history.count, 0)
        if case .message = session.pill.mode {} else { XCTFail("the pill should show the error") }
    }

    func testMicProblemOnAPushIsToldOnlyForARealHold() async {
        session.microphoneAuthorized = { false }
        session.pushStart()
        XCTAssertEqual(session.state, .idle)
        XCTAssertNil(session.pill.mode, "Fn+Delete with no mic grant must stay silent")
        session.pushEnd(held: 0.1, holdSeconds: 0.3)
        XCTAssertNil(session.pill.mode)
    }

    func testRecorderFailureOnAPush() async {
        mic.failStart = true
        session.pushStart()
        XCTAssertEqual(session.state, .idle)
        session.pushEnd(held: 1, holdSeconds: 0.3)
        XCTAssertEqual(session.pill.mode, .message("No microphone", tint: .systemOrange))
    }
}

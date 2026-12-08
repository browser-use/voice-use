import XCTest
import AppKit
@testable import VoiceUse

/// Esc must never cancel a dictation: people press it in their editor while talking.
/// The real Hotkey wired to the real Session exactly as the app does it (`AppDelegate.wire`), a fake mic and a fake
/// Scribe. Esc passes through and changes nothing: push to talk, hands-free, recording or uploading, Fn held or not.
/// Only the pill's X cancels. Esc keeps closing the quick search, and even then leaves a running dictation alone.
@MainActor
final class EscapeTests: XCTestCase {
    var dir: URL!
    var mic: SessionTests.FakeMic!
    var session: Session!
    var hotkey: Hotkey!
    var pasted: [String] = []
    let gate = SessionTests.Gate()

    override func setUp() async throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("esc-\(UUID().uuidString)")
        mic = SessionTests.FakeMic()
        session = Session(recorder: mic)
        session.history = History(directory: dir)
        session.microphoneAuthorized = { true }
        session.loadConfig = { var c = Config(); c.apiKey = "fake-key-for-testing"; c.trailingSpace = false; return c }
        session.paste = { [weak self] text, _ in self?.pasted.append(text) }
        session.holdToTalk = { true }
        let gate = self.gate
        gate.open = false
        session.transcribe = { _, _, _ in
            while !gate.open { try await Task.sleep(for: .milliseconds(10)) }
            return Scribe.Heard(text: "kept", language: "eng")
        }
        hotkey = Hotkey()
        AppDelegate.wire(hotkey, to: session, panel: QuickPanel.shared, holdSeconds: { 0.3 })
    }
    override func tearDown() { QuickPanel.shared.close(); try? FileManager.default.removeItem(at: dir) }

    func key(_ code: Int64, down: Bool, fn: Bool = false, flags extra: CGEventFlags = [], at seconds: Double = 1) -> CGEvent {
        let e = CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(code), keyDown: down)!
        var flags = extra
        if fn { flags.insert(.maskSecondaryFn) }
        e.flags = flags
        e.timestamp = CGEventTimestamp(seconds * 1e9)
        return e
    }
    func fnKey(down: Bool, at seconds: Double) -> CGEvent {
        let e = CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(Hotkey.fn), keyDown: down)!
        e.type = .flagsChanged
        e.flags = down ? .maskSecondaryFn : []
        e.timestamp = CGEventTimestamp(seconds * 1e9)
        return e
    }
    /// The tap hands callbacks to the main queue; an await lets the main actor drain them (a RunLoop spin does not
    /// inside an async test).
    func pump() async { try? await Task.sleep(for: .milliseconds(80)) }
    /// A person taps Esc: down and up. Asserts whether both reached the app in front (nil = eaten by us).
    func tapEscape(fn: Bool = false, through: Bool = true, _ message: String = "", file: StaticString = #filePath, line: UInt = #line) async {
        let down = hotkey.handle(.keyDown, key(Hotkey.escape, down: true, fn: fn)) != nil
        let up = hotkey.handle(.keyUp, key(Hotkey.escape, down: false, fn: fn)) != nil
        await pump()
        XCTAssertEqual(down, through, "key down: " + message, file: file, line: line)
        XCTAssertEqual(up, through, "key up: " + message, file: file, line: line)
    }
    func settle(_ seconds: Double = 2, until done: @escaping () -> Bool) async {
        let end = Date().addingTimeInterval(seconds)
        while !done(), Date() < end { try? await Task.sleep(for: .milliseconds(20)) }
    }

    func testEscapeWhileHoldingFnKeepsRecordingAndTranscript() async {
        _ = hotkey.handle(.flagsChanged, fnKey(down: true, at: 1.0)); await pump()
        XCTAssertEqual(session.state, .recording(latched: false))
        await tapEscape(fn: true, "Esc goes to the editor, Fn held or not")
        XCTAssertEqual(session.state, .recording(latched: false), "still recording")
        XCTAssertEqual(mic.cancelled, 0)
        _ = hotkey.handle(.flagsChanged, fnKey(down: false, at: 2.5)); await pump()
        XCTAssertEqual(session.state, .transcribing, "the release transcribes as if Esc was never pressed")
        await tapEscape("Esc during the upload")
        XCTAssertEqual(session.state, .transcribing, "upload untouched")
        gate.open = true
        await settle { self.session.state == .idle }
        XCTAssertEqual(pasted, ["kept"])
        XCTAssertEqual(mic.cancelled, 0)
    }

    func testEscapeInHandsFreeKeepsRecordingAndTranscript() async {
        _ = hotkey.handle(.flagsChanged, fnKey(down: true, at: 1.0))
        _ = hotkey.handle(.keyDown, key(Hotkey.space, down: true, fn: true))
        _ = hotkey.handle(.keyUp, key(Hotkey.space, down: false, fn: true))
        _ = hotkey.handle(.flagsChanged, fnKey(down: false, at: 1.2)); await pump()
        XCTAssertEqual(session.state, .recording(latched: true))
        await tapEscape()
        await tapEscape("twice, nothing")
        XCTAssertEqual(session.state, .recording(latched: true), "still listening")
        XCTAssertEqual(mic.cancelled, 0)
        _ = hotkey.handle(.flagsChanged, fnKey(down: true, at: 5.0))
        _ = hotkey.handle(.keyDown, key(Hotkey.space, down: true, fn: true))
        _ = hotkey.handle(.keyUp, key(Hotkey.space, down: false, fn: true))
        _ = hotkey.handle(.flagsChanged, fnKey(down: false, at: 5.2)); await pump()
        XCTAssertEqual(session.state, .transcribing)
        await tapEscape()
        XCTAssertEqual(session.state, .transcribing)
        gate.open = true
        await settle { self.session.state == .idle }
        XCTAssertEqual(pasted, ["kept"])
        XCTAssertEqual(mic.cancelled, 0)
    }

    func testOnlyThePillXCancels() async {
        _ = hotkey.handle(.flagsChanged, fnKey(down: true, at: 1.0)); await pump()
        XCTAssertEqual(session.state, .recording(latched: false))
        session.pill.onCancel(); await pump()
        XCTAssertEqual(session.state, .idle)
        XCTAssertEqual(mic.cancelled, 1)
        XCTAssertEqual(pasted, [])
    }

    func testEscapeClosesTheQuickSearchAndLeavesTheDictationAlone() async {
        _ = hotkey.handle(.flagsChanged, fnKey(down: true, at: 1.0))
        _ = hotkey.handle(.keyDown, key(Hotkey.space, down: true, fn: true))
        _ = hotkey.handle(.keyUp, key(Hotkey.space, down: false, fn: true))
        _ = hotkey.handle(.flagsChanged, fnKey(down: false, at: 1.2)); await pump()
        XCTAssertEqual(session.state, .recording(latched: true))
        QuickPanel.shared.show()
        XCTAssertTrue(QuickPanel.shared.isVisible)
        await tapEscape(through: false, "the panel's Esc is ours, like any Spotlight-style panel")
        XCTAssertFalse(QuickPanel.shared.isVisible, "panel closed")
        XCTAssertEqual(session.state, .recording(latched: true), "dictation untouched")
        XCTAssertEqual(mic.cancelled, 0)
        await tapEscape("with the panel gone, Esc is the editor's again")
        XCTAssertEqual(session.state, .recording(latched: true))
    }
}

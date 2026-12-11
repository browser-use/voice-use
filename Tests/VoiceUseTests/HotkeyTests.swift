import XCTest
@testable import VoiceUse

/// Wispr Flow's shortcuts on synthetic events (no tap, no permissions needed). Hold length comes from the
/// events' own timestamps. `nil` from handle() means the event was eaten.
final class HotkeyTests: XCTestCase {
    func key(_ code: Int64, down: Bool, fn: Bool = false, flags extra: CGEventFlags = [], autorepeat: Bool = false, at seconds: Double = 1) -> CGEvent {
        let e = CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(code), keyDown: down)!
        var flags = extra
        if fn { flags.insert(.maskSecondaryFn) }
        e.flags = flags
        e.setIntegerValueField(.keyboardEventAutorepeat, value: autorepeat ? 1 : 0)
        e.timestamp = CGEventTimestamp(seconds * 1e9)
        return e
    }
    /// The Fn (Globe) key itself: a flagsChanged event, keycode 63.
    func fnKey(down: Bool, at seconds: Double) -> CGEvent {
        let e = CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(Hotkey.fn), keyDown: down)!
        e.type = .flagsChanged
        e.flags = down ? .maskSecondaryFn : []
        e.timestamp = CGEventTimestamp(seconds * 1e9)
        return e
    }
    func pump() { RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.1)) }

    final class Log { var starts = 0, ends: [TimeInterval] = [], cancels = 0, toggles = 0, quick = 0, escapes = 0 }
    func wired(_ h: Hotkey, _ log: Log) {
        h.onPushStart = { log.starts += 1 }
        h.onPushEnd = { log.ends.append($0) }
        h.onPushCancel = { log.cancels += 1 }
        h.onToggle = { log.toggles += 1 }
        h.onQuickSearch = { log.quick += 1 }
        h.onEscape = { log.escapes += 1 }
    }

    func testHoldFnIsPushToTalk() {
        let h = Hotkey(); let log = Log(); wired(h, log)
        XCTAssertTrue(h.handle(.flagsChanged, fnKey(down: true, at: 1.0)) != nil, "Fn itself always passes through")
        XCTAssertTrue(h.handle(.flagsChanged, fnKey(down: false, at: 2.5)) != nil)
        pump()
        XCTAssertEqual(log.starts, 1)
        XCTAssertEqual(log.ends.count, 1)
        XCTAssertEqual(log.ends[0], 1.5, accuracy: 0.001)
        XCTAssertEqual(log.cancels, 0); XCTAssertEqual(log.toggles, 0)
    }

    func testFnPlusAnotherKeyIsAShortcutNotADictation() {
        let h = Hotkey(); let log = Log(); wired(h, log)
        _ = h.handle(.flagsChanged, fnKey(down: true, at: 1.0))
        XCTAssertTrue(h.handle(.keyDown, key(117, down: true, fn: true, at: 1.1)) != nil, "Fn+Delete goes to the app")
        XCTAssertTrue(h.handle(.keyDown, key(117, down: true, fn: true, autorepeat: true, at: 1.3)) != nil)
        XCTAssertTrue(h.handle(.keyUp, key(117, down: false, fn: true, at: 1.4)) != nil)
        XCTAssertTrue(h.handle(.keyDown, key(126, down: true, fn: true, at: 1.5)) != nil, "a second key in the same hold")
        _ = h.handle(.flagsChanged, fnKey(down: false, at: 2.0))
        pump()
        XCTAssertEqual(log.starts, 1)
        XCTAssertEqual(log.cancels, 1, "cancelled once, on the first key")
        XCTAssertEqual(log.ends.count, 0, "the release is not a push end")
    }

    func testFnSpaceTogglesAndIsSwallowed() {
        let h = Hotkey(); let log = Log(); wired(h, log)
        _ = h.handle(.flagsChanged, fnKey(down: true, at: 1.0))
        XCTAssertTrue(h.handle(.keyDown, key(49, down: true, fn: true, at: 1.2)) == nil)
        XCTAssertTrue(h.handle(.keyDown, key(49, down: true, fn: true, autorepeat: true, at: 1.4)) == nil, "repeats are dropped")
        XCTAssertTrue(h.handle(.keyUp, key(49, down: false, fn: true, at: 1.5)) == nil, "the Space up is ours too")
        _ = h.handle(.flagsChanged, fnKey(down: false, at: 1.6))
        pump()
        XCTAssertEqual(log.starts, 1, "the Fn down started a push")
        XCTAssertEqual(log.toggles, 1)
        XCTAssertEqual(log.ends.count, 0, "after Fn+Space the Fn release is nothing")
        XCTAssertEqual(log.cancels, 0, "Space is the toggle, not a cancel: the recording continues latched")
        // Fn+Space again, later: a second toggle (stop), still swallowed.
        _ = h.handle(.flagsChanged, fnKey(down: true, at: 5.0))
        XCTAssertTrue(h.handle(.keyDown, key(49, down: true, fn: true, at: 5.1)) == nil)
        XCTAssertTrue(h.handle(.keyUp, key(49, down: false, fn: false, at: 5.2)) == nil, "Fn may be released first: the Space up is still ours")
        _ = h.handle(.flagsChanged, fnKey(down: false, at: 5.3))
        pump()
        XCTAssertEqual(log.toggles, 2)
        XCTAssertEqual(log.starts, 2)
        XCTAssertEqual(log.ends.count, 0)
    }

    func testPlainKeysPassThrough() {
        let h = Hotkey(); let log = Log(); wired(h, log)
        XCTAssertTrue(h.handle(.keyDown, key(49, down: true)) != nil)
        XCTAssertTrue(h.handle(.keyUp, key(49, down: false)) != nil)
        XCTAssertTrue(h.handle(.keyDown, key(0, down: true, fn: true)) != nil, "Fn+A without a tracked Fn down: not ours")
        XCTAssertTrue(h.handle(.keyDown, key(53, down: true)) != nil, "Escape at idle is not ours")
        XCTAssertTrue(h.handle(.keyUp, key(53, down: false)) != nil)
        XCTAssertTrue(h.handle(.flagsChanged, key(56, down: true, flags: .maskShift)) != nil, "other modifiers are nobody's business")
        XCTAssertTrue(h.handle(.keyDown, key(49, down: true, flags: [.maskControl, .maskAlternate, .maskCommand])) != nil, "Ctrl+Opt+Cmd+Space is not the quick search")
        pump()
        XCTAssertEqual(log.starts, 0); XCTAssertEqual(log.toggles, 0); XCTAssertEqual(log.quick, 0); XCTAssertEqual(log.escapes, 0)
    }

    func testQuickSearchIsCtrlOptSpace() {
        let h = Hotkey(); let log = Log(); wired(h, log)
        XCTAssertTrue(h.handle(.keyDown, key(49, down: true, flags: [.maskControl, .maskAlternate])) == nil)
        XCTAssertTrue(h.handle(.keyUp, key(49, down: false, flags: [.maskControl, .maskAlternate])) == nil)
        pump()
        XCTAssertEqual(log.quick, 1)
        XCTAssertEqual(log.toggles, 0)
    }

    func testOptionVPastesOnceAndConsumesKeyRelease() {
        let h = Hotkey()
        let pasted = expectation(description: "The latest transcript pastes once")
        pasted.assertForOverFulfill = true
        h.onPasteLast = { pasted.fulfill() }
        let v = Int64(Paste.keyCode(for: "v") ?? 9)
        XCTAssertNil(h.handle(.keyDown, key(v, down: true, flags: .maskAlternate)))
        XCTAssertNil(h.handle(.keyDown, key(v, down: true, flags: .maskAlternate, autorepeat: true)))
        XCTAssertNil(h.handle(.keyUp, key(v, down: false)))
        wait(for: [pasted], timeout: 1)
    }

    func testOtherVShortcutsPassThrough() {
        let h = Hotkey()
        h.onPasteLast = { XCTFail("Another V shortcut must not paste the latest transcript") }
        let v = Int64(Paste.keyCode(for: "v") ?? 9)
        let combinations: [CGEventFlags] = [[], .maskCommand, [.maskAlternate, .maskCommand],
                                          [.maskAlternate, .maskControl], [.maskAlternate, .maskShift],
                                          [.maskAlternate, .maskSecondaryFn]]
        for flags in combinations {
            XCTAssertTrue(h.handle(.keyDown, key(v, down: true, flags: flags)) != nil, "flags: \(flags.rawValue)")
            XCTAssertTrue(h.handle(.keyUp, key(v, down: false, flags: flags)) != nil, "flags: \(flags.rawValue)")
        }
    }

    func testEscapeIsEatenOnlyWhileAsked() {
        let h = Hotkey(); let log = Log(); wired(h, log)
        var busy = false
        h.swallowEscape = { busy }
        XCTAssertTrue(h.handle(.keyDown, key(53, down: true)) != nil)
        busy = true
        XCTAssertTrue(h.handle(.keyDown, key(53, down: true)) == nil)
        XCTAssertTrue(h.handle(.keyUp, key(53, down: false)) == nil)
        pump()
        XCTAssertEqual(log.escapes, 1)
    }

    func testEscapeWhileFnIsHeldIsNotACombo() {
        let h = Hotkey(); let log = Log(); wired(h, log)
        _ = h.handle(.flagsChanged, fnKey(down: true, at: 1.0))
        XCTAssertTrue(h.handle(.keyDown, key(53, down: true, fn: true)) != nil, "Esc passes through")
        XCTAssertTrue(h.handle(.keyUp, key(53, down: false, fn: true)) != nil)
        _ = h.handle(.flagsChanged, fnKey(down: false, at: 2.0))
        pump()
        XCTAssertEqual(log.cancels, 0, "Esc under Fn is not Fn+Delete: the push goes on")
        XCTAssertEqual(log.escapes, 0)
        XCTAssertEqual(log.ends.count, 1, "and the release still ends it")
        // Fn+Delete (forward delete, 117) still is a combo.
        _ = h.handle(.flagsChanged, fnKey(down: true, at: 3.0))
        XCTAssertTrue(h.handle(.keyDown, key(117, down: true, fn: true)) != nil)
        _ = h.handle(.flagsChanged, fnKey(down: false, at: 4.0))
        pump()
        XCTAssertEqual(log.cancels, 1)
        XCTAssertEqual(log.ends.count, 1)
    }

    func testStopClearsAHeldFn() {
        let h = Hotkey(); let log = Log(); wired(h, log)
        _ = h.handle(.flagsChanged, fnKey(down: true, at: 1.0))
        h.stop()
        _ = h.handle(.flagsChanged, fnKey(down: false, at: 3.0))
        pump()
        XCTAssertEqual(log.starts, 1)
        XCTAssertEqual(log.ends.count, 0, "a stopped tap owes nothing")
    }

    func testFnDownTwiceWithoutUpIsOnePush() {
        let h = Hotkey(); let log = Log(); wired(h, log)
        _ = h.handle(.flagsChanged, fnKey(down: true, at: 1.0))
        _ = h.handle(.flagsChanged, fnKey(down: true, at: 1.2))
        _ = h.handle(.flagsChanged, fnKey(down: false, at: 2.0))
        pump()
        XCTAssertEqual(log.starts, 1)
        XCTAssertEqual(log.ends.count, 1)
        XCTAssertEqual(log.ends[0], 1.0, accuracy: 0.001, "measured from the first down")
    }

    func testOwnPasteKeystrokeDoesNotBreakAPush() {
        let h = Hotkey(); let log = Log(); wired(h, log)
        _ = h.handle(.flagsChanged, fnKey(down: true, at: 1.0))
        // The previous clip's Cmd+V lands while Fn is held: it is ours, not "another key".
        let v = key(9, down: true, flags: .maskCommand, at: 1.1)
        let source = CGEventSource(stateID: .combinedSessionState); source?.userData = Paste.mark
        let ours = CGEvent(keyboardEventSource: source, virtualKey: 9, keyDown: true)!
        ours.flags = .maskCommand; ours.timestamp = v.timestamp
        XCTAssertTrue(h.handle(.keyDown, ours) != nil)
        _ = h.handle(.flagsChanged, fnKey(down: false, at: 2.0))
        pump()
        XCTAssertEqual(log.cancels, 0)
        XCTAssertEqual(log.ends.count, 1)
    }
}

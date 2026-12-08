import AppKit
import Carbon.HIToolbox

/// Wispr Flow's two shortcuts, seen before any app gets them (a session event tap; needs Accessibility):
///  - Fn (Globe) held on its own: `onPushStart` the moment it goes down, `onPushEnd(heldSeconds)` when it comes
///    up. Any other key pressed while Fn is down (Fn+Delete, Fn+arrows, Fn+Space) turns the press into a combo:
///    `onPushCancel` once, and the Fn release is not a push end. Fn events always pass through.
///  - Fn+Space: `onToggle` (hands-free start, or stop). The Space never reaches the app; repeats are dropped.
///  - Ctrl+Opt+Space: `onQuickSearch` (the history panel), swallowed.
///  - Escape while `swallowEscape()` says so (the quick panel is open): eaten, `onEscape`. Otherwise Escape is never
///    ours, not even with Fn held: it passes through and is not a combo, so it cannot cancel a dictation.
/// Everything else passes through untouched. The tap lives on its own thread, so nothing the app does on the
/// main thread can hold up the keyboard. A lost Fn-up (tap disabled, event dropped) is caught by a 250 ms
/// watchdog that reads the physical key state. Callbacks are delivered on the main queue.
final class Hotkey {
    var onPushStart: () -> Void = {}
    var onPushEnd: (TimeInterval) -> Void = { _ in }
    var onPushCancel: () -> Void = {}
    var onToggle: () -> Void = {}
    var onQuickSearch: () -> Void = {}
    var onPasteLast: () -> Void = {}
    var onEscape: () -> Void = {}
    var swallowEscape: () -> Bool = { false }
    private var tap: CFMachPort?
    private var thread: Thread?
    private let lock = NSLock()
    /// Event timestamp (ns since boot) of the Fn down we own, while held.
    private var fnDownAt: UInt64?
    /// Another key went down while Fn was held: the release is not a dictation.
    private var combo = false
    /// A Space or Escape whose keyDown we ate: its keyUp is ours too.
    private var swallowUp = Set<Int64>()
    private var watchdog: DispatchSourceTimer?

    static let space: Int64 = 49
    static let escape: Int64 = 53
    static let fn: Int64 = Int64(kVK_Function)

    static var trusted: Bool { AXIsProcessTrusted() }
    static func askForTrust() { _ = AXIsProcessTrustedWithOptions([kAXTrustedCheckOptionPrompt.takeUnretainedValue(): true] as CFDictionary) }
    /// A password field or Terminal's Secure Keyboard Entry: taps see nothing until it ends.
    static var secureInput: Bool { IsSecureEventInputEnabled() }

    var isLive: Bool { tap.map { CFMachPortIsValid($0) && CGEvent.tapIsEnabled(tap: $0) } ?? false }

    @discardableResult
    func start() -> Bool {
        if isLive { return true }
        stop()
        let mask: CGEventMask = (1 << CGEventType.keyDown.rawValue) | (1 << CGEventType.keyUp.rawValue) | (1 << CGEventType.flagsChanged.rawValue)
        let callback: CGEventTapCallBack = { _, type, event, refcon in
            Unmanaged<Hotkey>.fromOpaque(refcon!).takeUnretainedValue().handle(type, event)
        }
        guard let tap = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap, options: .defaultTap,
                                          eventsOfInterest: mask, callback: callback, userInfo: Unmanaged.passUnretained(self).toOpaque()) else { return false }
        self.tap = tap
        let source = CFMachPortCreateRunLoopSource(nil, tap, 0)
        let thread = Thread {
            CFRunLoopAddSource(CFRunLoopGetCurrent(), source, .commonModes)
            CGEvent.tapEnable(tap: tap, enable: true)
            CFRunLoopRun()
        }
        thread.name = "hotkey-tap"
        thread.qualityOfService = .userInteractive
        thread.start()
        self.thread = thread
        return true
    }

    func stop() {
        if let tap { CGEvent.tapEnable(tap: tap, enable: false); CFMachPortInvalidate(tap) }
        tap = nil
        thread = nil
        lock.lock()
        let pushing = fnDownAt != nil && !combo
        fnDownAt = nil; combo = false; swallowUp = []
        watchdog?.cancel(); watchdog = nil
        lock.unlock()
        // Torn down mid-push (Accessibility revoked): the recording would otherwise run with no key to end it.
        if pushing { DispatchQueue.main.async(execute: onPushCancel) }
    }

    private static func now() -> UInt64 { clock_gettime_nsec_np(CLOCK_UPTIME_RAW) }
    private static func seconds(from at: UInt64, to end: UInt64) -> TimeInterval { end > at ? Double(end - at) / 1e9 : 0 }
    static func isDown(_ key: Int64) -> Bool { CGEventSource.keyState(.combinedSessionState, key: CGKeyCode(key)) }

    /// Fn came up (or is found up by the watchdog).
    private func release(at end: UInt64) {
        lock.lock()
        guard let at = fnDownAt else { lock.unlock(); return }
        fnDownAt = nil
        let wasCombo = combo
        combo = false
        watchdog?.cancel(); watchdog = nil
        lock.unlock()
        guard !wasCombo else { return }
        let held = Self.seconds(from: at, to: end)
        DispatchQueue.main.async { self.onPushEnd(held) }
    }

    /// While Fn is held: if the key is physically up but no flagsChanged reached us, release.
    private func watch() {
        let timer = DispatchSource.makeTimerSource(queue: .global(qos: .userInteractive))
        timer.schedule(deadline: .now() + 0.25, repeating: 0.25)
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            if !Self.isDown(Self.fn) { self.release(at: Self.now()) }
        }
        lock.lock(); watchdog?.cancel(); watchdog = timer; lock.unlock()
        timer.resume()
    }

    func handle(_ type: CGEventType, _ event: CGEvent) -> Unmanaged<CGEvent>? {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let tap { CGEvent.tapEnable(tap: tap, enable: true) }
            if !Self.isDown(Self.fn) { release(at: Self.now()) }
            return Unmanaged.passUnretained(event)
        }
        // Our own Cmd+V (Paste.commandV) must not count as "another key while Fn is held".
        if event.getIntegerValueField(.eventSourceUserData) == Paste.mark { return Unmanaged.passUnretained(event) }
        let key = event.getIntegerValueField(.keyboardEventKeycode)
        let flags = event.flags
        let fn = flags.contains(.maskSecondaryFn)
        let repeating = event.getIntegerValueField(.keyboardEventAutorepeat) != 0
        lock.lock(); let held = fnDownAt != nil; lock.unlock()
        switch type {
        case .flagsChanged where key == Self.fn:
            if fn, !held {
                lock.lock(); fnDownAt = event.timestamp; combo = false; lock.unlock()
                watch()
                DispatchQueue.main.async(execute: onPushStart)
            } else if !fn, held {
                release(at: event.timestamp)
            }
            return Unmanaged.passUnretained(event)
        case .flagsChanged:
            return Unmanaged.passUnretained(event)
        case .keyDown where key == Self.space && fn:
            if repeating { return nil }
            lock.lock(); if held { combo = true }; swallowUp.insert(key); lock.unlock()
            DispatchQueue.main.async(execute: onToggle)
            return nil
        case .keyDown where key == Self.space && flags.contains(.maskControl) && flags.contains(.maskAlternate) && !flags.contains(.maskCommand):
            if repeating { return nil }
            lock.lock(); swallowUp.insert(key); lock.unlock()
            DispatchQueue.main.async(execute: onQuickSearch)
            return nil
        case .keyDown where flags.intersection([.maskShift, .maskControl, .maskAlternate, .maskCommand, .maskSecondaryFn]) == .maskAlternate
            && key == Int64(Paste.keyCode(for: "v") ?? 9):
            if repeating { return nil }
            lock.lock(); swallowUp.insert(key); lock.unlock()
            DispatchQueue.main.async(execute: onPasteLast)
            return nil
        case .keyDown where key == Self.escape && swallowEscape():
            if repeating { return nil }
            lock.lock(); swallowUp.insert(key); lock.unlock()
            DispatchQueue.main.async(execute: onEscape)
            return nil
        case .keyDown where held && key != Self.escape:
            // Fn+Delete, Fn+arrow, Fn+F5: a shortcut, not a dictation. Once per press; the key goes on untouched.
            // Esc is exempt: a recording must survive it.
            lock.lock(); let first = !combo; combo = true; lock.unlock()
            if first, !repeating { DispatchQueue.main.async(execute: onPushCancel) }
            return Unmanaged.passUnretained(event)
        case .keyUp:
            lock.lock(); let ours = swallowUp.remove(key) != nil; lock.unlock()
            return ours ? nil : Unmanaged.passUnretained(event)
        default:
            return Unmanaged.passUnretained(event)
        }
    }

    /// Posts the keys a person would press, for tests from a shell: `fn` down/up, Space with Fn, Escape.
    enum Synthetic {
        static func fn(down: Bool) {
            guard let e = CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(Hotkey.fn), keyDown: down) else { return }
            e.type = .flagsChanged
            e.flags = down ? .maskSecondaryFn : []
            e.post(tap: .cghidEventTap)
        }
        static func key(_ code: Int64, down: Bool, fn: Bool = false, flags extra: CGEventFlags = []) {
            guard let e = CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(code), keyDown: down) else { return }
            var flags = extra
            if fn { flags.insert(.maskSecondaryFn) }
            e.flags = flags
            e.post(tap: .cghidEventTap)
        }
    }
}

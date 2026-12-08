import AppKit
import Carbon.HIToolbox

/// Puts the text where the cursor is: on the pasteboard, Cmd+V to the front app. With `keep` (the default:
/// every transcript stays on the clipboard, as in Wispr Flow) the text stays there; otherwise it is marked transient (so
/// clipboard managers skip it) and the previous pasteboard comes back after `restoreAfter`, unless the user
/// copied something meanwhile. Posting keys needs Accessibility (the same permission as the hotkey tap).
enum Paste {
    static let transient = NSPasteboard.PasteboardType("org.nspasteboard.TransientType")
    static let concealed = NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType")
    private static var pending: (items: [NSPasteboardItem], work: DispatchWorkItem)?

    static func insert(_ text: String, keep: Bool = true, restoreAfter delay: TimeInterval = 1.0) {
        let pasteboard = NSPasteboard.general
        if keep {
            pending?.work.cancel(); pending = nil
            pasteboard.clearContents()
            pasteboard.setString(text, forType: .string)
            commandV()
            return
        }
        // Two dictations inside one restore window: keep the user's original, not our previous text.
        let before: [NSPasteboardItem]
        if let pending { pending.work.cancel(); before = pending.items; Self.pending = nil } else { before = snapshot(pasteboard) }
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
        pasteboard.setString("", forType: transient)
        if Hotkey.secureInput { pasteboard.setString("", forType: concealed) }
        let ours = pasteboard.changeCount
        commandV()
        let work = DispatchWorkItem {
            Self.pending = nil
            // Changed since our write: the user copied something; theirs wins.
            guard pasteboard.changeCount == ours else { return }
            restore(pasteboard, before)
        }
        pending = (before, work)
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    static func snapshot(_ pasteboard: NSPasteboard) -> [NSPasteboardItem] {
        (pasteboard.pasteboardItems ?? []).map { item in
            let copy = NSPasteboardItem()
            for type in item.types { if let data = item.data(forType: type) { copy.setData(data, forType: type) } }
            return copy
        }
    }

    static func restore(_ pasteboard: NSPasteboard, _ items: [NSPasteboardItem]) {
        pasteboard.clearContents()
        if !items.isEmpty { pasteboard.writeObjects(items) }
    }

    /// Just the clipboard, no keystroke (the quick panel's Copy, the menu's Copy last transcript).
    static func copy(_ text: String) {
        pending?.work.cancel(); pending = nil
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    /// Stamped on the events we post, so the hotkey tap knows they are ours.
    static let mark: Int64 = 0x4449_4354   // "DICT"

    static func commandV() {
        let source = CGEventSource(stateID: .combinedSessionState)
        source?.userData = mark
        let code = keyCode(for: "v") ?? 9
        guard let down = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: true),
              let up = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: false) else { return }
        down.flags = .maskCommand
        up.flags = .maskCommand
        down.post(tap: .cghidEventTap)
        up.post(tap: .cghidEventTap)
    }

    /// The key that types `char` on the current layout (Dvorak and friends), nil if none does.
    static func keyCode(for char: Character) -> CGKeyCode? {
        guard let source = TISCopyCurrentKeyboardLayoutInputSource()?.takeRetainedValue(),
              let raw = TISGetInputSourceProperty(source, kTISPropertyUnicodeKeyLayoutData) else { return nil }
        let data = Unmanaged<CFData>.fromOpaque(raw).takeUnretainedValue() as Data
        return data.withUnsafeBytes { bytes -> CGKeyCode? in
            guard let layout = bytes.baseAddress?.assumingMemoryBound(to: UCKeyboardLayout.self) else { return nil }
            for code in 0..<128 as Range<UInt16> {
                var dead: UInt32 = 0, length = 0, chars = [UniChar](repeating: 0, count: 4)
                let status = UCKeyTranslate(layout, code, UInt16(kUCKeyActionDisplay), 0, UInt32(LMGetKbdType()), UInt32(kUCKeyTranslateNoDeadKeysMask), &dead, 4, &length, &chars)
                if status == noErr, length == 1, let scalar = Unicode.Scalar(chars[0]), Character(scalar) == char { return code }
            }
            return nil
        }
    }

    /// What's on screen, for keyterms: the app's name and its focused window's title. AX calls wait at most
    /// 200 ms on the app, so a hung app costs nothing the user can feel.
    static func onScreen(_ app: NSRunningApplication?) -> [String] {
        var out: [String] = []
        guard let app else { return out }
        if let name = app.localizedName { out.append(name) }
        guard Hotkey.trusted else { return out }
        let element = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(element, 0.2)
        var window: CFTypeRef?
        if AXUIElementCopyAttributeValue(element, kAXFocusedWindowAttribute as CFString, &window) == .success, let window {
            var title: CFTypeRef?
            if AXUIElementCopyAttributeValue(window as! AXUIElement, kAXTitleAttribute as CFString, &title) == .success, let title = title as? String { out.append(title) }
        }
        return out
    }
}

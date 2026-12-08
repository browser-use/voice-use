import AppKit
import XCTest
@testable import VoiceUse

/// The quick panel's pure helpers, and the keyboard flow against the real panel (the window server is there even
/// with the lid closed; nothing needs Accessibility: the keys go in as the field editor's commands).
final class QuickPanelTests: XCTestCase {
    var utc: Calendar { var c = Calendar(identifier: .gregorian); c.timeZone = TimeZone(identifier: "UTC")!; return c }
    /// 2026-11-15 10:00:00 UTC.
    var now: Date { utc.date(from: DateComponents(year: 2026, month: 11, day: 15, hour: 10))! }

    func testAgeMinutesAndHours() {
        XCTAssertEqual(QuickPanel.age(now.addingTimeInterval(-5), now: now, calendar: utc), "now")
        XCTAssertEqual(QuickPanel.age(now.addingTimeInterval(-120), now: now, calendar: utc), "2m")
        XCTAssertEqual(QuickPanel.age(now.addingTimeInterval(-59 * 60), now: now, calendar: utc), "59m")
        XCTAssertEqual(QuickPanel.age(now.addingTimeInterval(-3600), now: now, calendar: utc), "1h")
        XCTAssertEqual(QuickPanel.age(now.addingTimeInterval(-9 * 3600), now: now, calendar: utc), "9h")
    }

    func testAgeDays() {
        // 10:00 today minus 11 h is 23:00 yesterday: a calendar day back, not "11h".
        XCTAssertEqual(QuickPanel.age(now.addingTimeInterval(-11 * 3600), now: now, calendar: utc), "Yesterday")
        XCTAssertEqual(QuickPanel.age(now.addingTimeInterval(-4 * 86400), now: now, calendar: utc), "Nov 11")
        XCTAssertEqual(QuickPanel.age(now.addingTimeInterval(-400 * 86400), now: now, calendar: utc), "Oct 11, 2025")
    }

    func testSelectionWraps() {
        XCTAssertEqual(QuickPanel.wrap(0, by: -1, count: 3), 2)
        XCTAssertEqual(QuickPanel.wrap(2, by: 1, count: 3), 0)
        XCTAssertEqual(QuickPanel.wrap(1, by: 1, count: 3), 2)
        XCTAssertEqual(QuickPanel.wrap(0, by: 1, count: 1), 0)
        XCTAssertEqual(QuickPanel.wrap(5, by: 1, count: 0), 0)
    }

    func testHeightFollowsRows() {
        XCTAssertEqual(QuickPanel.height(rows: 0), 56 + 44 + 28)
        XCTAssertEqual(QuickPanel.height(rows: 3), 56 + 3 * 44 + 28)
        XCTAssertEqual(QuickPanel.height(rows: 8), 56 + 8 * 44 + 28)
    }

    @MainActor
    func testKeyboardFlow() {
        let panel = QuickPanel()
        var pasted: [Transcript] = []
        panel.onPaste = { pasted.append($0) }
        XCTAssertFalse(panel.isVisible)
        panel.toggle()
        XCTAssertTrue(panel.isVisible)
        // The field is first responder straight away: typing goes into it without a click.
        let window = NSApp.windows.first { $0 is NSPanel && $0.isVisible && $0.frame.width == QuickPanel.width }
        XCTAssertNotNil(window)
        XCTAssertTrue((window?.firstResponder as? NSTextView)?.isFieldEditor ?? false, "first responder is \(String(describing: window?.firstResponder))")
        XCTAssertFalse(NSApp.isActive || window?.isMainWindow == true, "a non-activating panel must not make Voice Use the active app")

        // Down/Up wrap over the rows; Enter closes and pastes the selected one.
        panel.model.results = (1...3).map { Transcript(id: Int64($0), at: Date(), text: "t\($0)", seconds: 1, app: nil, language: nil, audio: nil) }
        let field = NSTextField(), editor = NSTextView()
        XCTAssertTrue(panel.control(field, textView: editor, doCommandBy: #selector(NSResponder.moveUp(_:))))
        XCTAssertEqual(panel.model.selected, 2)
        XCTAssertTrue(panel.control(field, textView: editor, doCommandBy: #selector(NSResponder.moveDown(_:))))
        XCTAssertEqual(panel.model.selected, 0)
        XCTAssertTrue(panel.control(field, textView: editor, doCommandBy: #selector(NSResponder.moveDown(_:))))
        XCTAssertTrue(panel.control(field, textView: editor, doCommandBy: #selector(NSResponder.insertNewline(_:))))
        XCTAssertEqual(pasted.map(\.text), ["t2"])
        XCTAssertFalse(panel.isVisible)

        // Esc closes; toggling again opens with an empty query.
        panel.show()
        XCTAssertTrue(panel.isVisible)
        XCTAssertTrue(panel.control(field, textView: editor, doCommandBy: #selector(NSResponder.cancelOperation(_:))))
        XCTAssertFalse(panel.isVisible)
        panel.toggle()
        XCTAssertEqual(panel.model.query, "")
        panel.close()
    }

    @MainActor
    func testSnapshotRenders() {
        let t = Transcript(id: 1, at: Date(), text: "hello", seconds: 1, app: "Slack", language: "en", audio: nil)
        let image = QuickPanel().snapshot(query: "he", [t, t, t])
        XCTAssertNotNil(image)
        XCTAssertEqual(image?.size.width, 600)
        XCTAssertEqual(image?.size.height, QuickPanel.height(rows: 3))
        XCTAssertNotNil(QuickPanel().snapshot(query: "zzz", []))
    }
}

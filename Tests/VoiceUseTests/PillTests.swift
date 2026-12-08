import XCTest
@testable import VoiceUse

/// The bars' math (pure) and the pill's show/hide contract, off screen and with a real panel in this process.
@MainActor
final class PillTests: XCTestCase {
    func pump(_ seconds: Double) { RunLoop.main.run(until: Date(timeIntervalSinceNow: seconds)) }
    override func setUp() { _ = NSApplication.shared }
    /// Both drawings: the Aurora capsule (PillView) and the Orb (OrbView on macOS 26+, else the capsule again).
    static let surfaces: [PillStyle] = [.aurora, .orb]
    func pill(_ style: PillStyle) -> Pill { let p = Pill(); p.style = style; return p }

    func testWindowIsSymmetricAndPeaksInTheMiddle() {
        let n = PillBars.count
        for i in 0..<n { XCTAssertEqual(PillBars.window(i), PillBars.window(n - 1 - i), accuracy: 1e-9) }
        XCTAssertLessThan(PillBars.window(0), 0.1)
        XCTAssertGreaterThan(PillBars.window(n / 2), 0.9)
        XCTAssertGreaterThan(PillBars.window(n / 2 - 1), PillBars.window(1))
    }

    func testHeightsStayInRangeAndGrowWithLevel() {
        let silent = PillBars.heights(level: 0, frame: 3)
        XCTAssertEqual(silent, Array(repeating: PillBars.minHeight, count: PillBars.count))
        var last = silent
        for level: Float in [0.15, 0.4, 0.7, 1] {
            let h = PillBars.heights(level: level, frame: 3)
            XCTAssertEqual(h.count, PillBars.count)
            for v in h { XCTAssertGreaterThanOrEqual(v, PillBars.minHeight); XCTAssertLessThanOrEqual(v, PillBars.maxHeight) }
            XCTAssertGreaterThan(h[5] + h[6], last[5] + last[6], "center bars grow with level \(level)")
            XCTAssertGreaterThan(h[5] + h[6], h[0] + h[11], "center taller than the edges at \(level)")
            last = h
        }
        XCTAssertGreaterThanOrEqual(PillBars.heights(level: 1, frame: 7).max()!, PillBars.maxHeight - 2.5, "jitter aside, full level reaches the top")
        XCTAssertEqual(PillBars.heights(level: 2, frame: 1), PillBars.heights(level: 1, frame: 1), "clamped")
        XCTAssertEqual(PillBars.heights(level: .nan, frame: 1), silent)
    }

    func testJitterIsDeterministicBoundedAndVaries() {
        XCTAssertEqual(PillBars.jitter(frame: 9, bar: 4), PillBars.jitter(frame: 9, bar: 4))
        var seen = Set<Int>()
        for f in 0..<30 { for b in 0..<PillBars.count {
            let j = PillBars.jitter(frame: f, bar: b)
            XCTAssertLessThanOrEqual(abs(j), 1)
            seen.insert(Int(j * 100))
        } }
        XCTAssertGreaterThan(seen.count, 50)
    }

    func testSmoothingRisesFastAndDecaysInAbout150ms() {
        var bars = PillBars()
        bars.tick(1)
        XCTAssertGreaterThan(bars.smoothed, 0.7, "one tick rises most of the way")
        bars.tick(1); bars.tick(1)
        XCTAssertGreaterThan(bars.smoothed, 0.95)
        let peak = bars.smoothed
        bars.tick(0)
        XCTAssertGreaterThan(bars.smoothed, peak * 0.7, "no cliff on the first silent tick")
        for _ in 0..<4 { bars.tick(0) }                       // 5 ticks = 167 ms
        XCTAssertLessThan(bars.smoothed, 0.4)
        XCTAssertGreaterThan(bars.smoothed, 0.2)
        for _ in 0..<30 { bars.tick(0) }
        XCTAssertLessThan(bars.smoothed, 0.001)
        bars.tick(0.3); bars.snap(0.9)
        XCTAssertEqual(bars.smoothed, 0.9, "snap skips the smoothing")
    }

    func testWaveTravelsAndStaysLow() {
        let a = PillBars.wave(at: 0), b = PillBars.wave(at: 1 / 1.2 / Double(PillBars.count))
        for (i, v) in a.enumerated() {
            XCTAssertGreaterThanOrEqual(v, PillBars.minHeight)
            XCTAssertLessThanOrEqual(v, 14)
            if i + 1 < a.count { XCTAssertEqual(b[i + 1], a[i], accuracy: 1e-6, "one twelfth of a period later the crest is one bar further") }
        }
        for (x, y) in zip(PillBars.wave(at: 0), PillBars.wave(at: 1 / 1.2)) { XCTAssertEqual(x, y, accuracy: 1e-6, "one period") }
    }

    func testOffScreenSnapshotTracksTheLastLevel() {
        for style in Self.surfaces { offScreenSnapshotTracksTheLastLevel(pill(style)) }
    }

    func offScreenSnapshotTracksTheLastLevel(_ pill: Pill) {
        XCTAssertNil(pill.mode)
        pill.show(.recording(latched: false))
        XCTAssertEqual(pill.mode, .recording(latched: false))
        XCTAssertNil(pill.panel, "no panel without a run loop")
        pill.advance(by: 0.5)                                   // past the entrance
        pill.level(0)
        let quiet = pill.snapshot()
        pill.level(0.9)
        let loud = pill.snapshot()
        pill.level(0.2)
        let soft = pill.snapshot()
        for image in [quiet, loud, soft] {
            XCTAssertNotNil(image)
            XCTAssertEqual(image?.representations.first?.pixelsWide, Int(image!.size.width * 2), "2x")
        }
        XCTAssertNotEqual(quiet?.tiffRepresentation, loud?.tiffRepresentation)
        XCTAssertNotEqual(loud?.tiffRepresentation, soft?.tiffRepresentation)
        pill.show(.message("Nothing heard", tint: .systemOrange))
        XCTAssertGreaterThanOrEqual(pill.view.frame.width - 2 * PillView.inset, 100)
        pill.show(.message("ok", tint: .systemGray))
        pill.advance(by: 1)                                     // the width morph settles
        XCTAssertEqual(pill.view.frame.width - 2 * PillView.inset, 100, "min width")
        pill.hide()
        XCTAssertNil(pill.mode)
    }

    func testTranscribingAnimatesFromLevelCallsOffScreen() {
        for style in Self.surfaces { transcribingAnimatesFromLevelCallsOffScreen(pill(style)) }
    }

    func transcribingAnimatesFromLevelCallsOffScreen(_ pill: Pill) {
        pill.show(.transcribing)
        let a = pill.snapshot()?.tiffRepresentation
        for _ in 0..<5 { pill.level(0) }
        XCTAssertNotEqual(a, pill.snapshot()?.tiffRepresentation)
    }

    func testDelayedShowNeverFlashesWhenHiddenFirst() {
        let pill = Pill()
        pill.animated = true
        pill.show(.recording(latched: false), after: 0.15)
        pill.hide()
        pump(0.3)
        XCTAssertNil(pill.panel)
        XCTAssertNil(pill.mode)
    }

    func testPanelShowsCenteredNeverKeyAndFadesOut() {
        for style in Self.surfaces { panelShowsCenteredNeverKeyAndFadesOut(pill(style)) }
    }

    func panelShowsCenteredNeverKeyAndFadesOut(_ pill: Pill) {
        pill.animated = true
        var finished = 0, cancelled = 0
        pill.onFinish = { finished += 1 }
        pill.onCancel = { cancelled += 1 }
        pill.show(.recording(latched: true), after: 0.1)
        XCTAssertNil(pill.panel, "not yet")
        pill.show(.recording(latched: true))
        guard let panel = pill.panel else { return XCTFail("no panel") }
        XCTAssertTrue(panel.isVisible)
        XCTAssertFalse(panel.canBecomeKey)
        XCTAssertFalse(panel.canBecomeMain)
        XCTAssertFalse(panel.ignoresMouseEvents)
        XCTAssertTrue(panel.styleMask.contains(.nonactivatingPanel))
        XCTAssertTrue(panel.collectionBehavior.contains(.canJoinAllSpaces))
        XCTAssertTrue(pill.view.acceptsFirstMouse(for: nil))
        pump(0.25)
        XCTAssertEqual(panel.alphaValue, 1, accuracy: 0.01)
        let screen = NSScreen.screens.first { $0.frame.intersects(panel.frame) }
        XCTAssertNotNil(screen)
        if let f = screen?.visibleFrame {
            XCTAssertEqual(panel.frame.midX, f.midX, accuracy: 1)
            XCTAssertEqual(panel.frame.minY + PillView.inset, f.minY + 24, accuracy: 0.5)
        }
        // A re-style while visible is immediate and keeps the capsule centered.
        pill.show(.message("Nothing heard, try again please", tint: .systemOrange))
        XCTAssertEqual(panel.frame.width, pill.view.frame.width)
        if let f = screen?.visibleFrame { XCTAssertEqual(panel.frame.midX, f.midX, accuracy: 1) }
        pill.show(.recording(latched: false))
        // Buttons fire through the view's own hit test.
        pill.view.onHit(.finish); pill.view.onHit(.cancel)
        XCTAssertEqual(finished, 1); XCTAssertEqual(cancelled, 1)
        pill.hide(after: 0.05)
        XCTAssertNotNil(pill.mode, "still up until the delay")
        pump(0.4)
        XCTAssertNil(pill.mode)
        XCTAssertFalse(panel.isVisible)
        XCTAssertEqual(panel.alphaValue, 0, accuracy: 0.01)
    }

    func testEntranceSpringsInSlightlyOvershootsAndSettles() {
        let start = PillMotion.entrance(from: .hidden, t: 0, reduce: false)
        XCTAssertEqual(start, .hidden)
        let samples = stride(from: 0.0, through: 1.0, by: 1.0 / 120).map { PillMotion.entrance(from: .hidden, t: $0, reduce: false) }
        let peak = samples.map(\.scale).max()!
        XCTAssertGreaterThan(peak, 1.002, "a little overshoot")
        XCTAssertLessThan(peak, 1.03, "but only a little")
        XCTAssertEqual(PillMotion.entrance(from: .hidden, t: 0.16, reduce: false).alpha, 1, accuracy: 1e-6, "opaque within 160 ms")
        let settled = PillMotion.entrance(from: .hidden, t: 1, reduce: false)
        XCTAssertEqual(settled.scale, 1, accuracy: 0.002)
        XCTAssertEqual(settled.rise, 0, accuracy: 0.05)
    }

    func testExitIsQuickAndReduceMotionOnlyFades() {
        let gone = PillMotion.exit(from: .rest, t: PillMotion.exitDuration, reduce: false)
        XCTAssertEqual(gone.alpha, 0, accuracy: 1e-6)
        XCTAssertLessThan(gone.scale, 1)
        for t in stride(from: 0.0, through: 0.6, by: 0.02) {
            let enter = PillMotion.entrance(from: PillMotion.Pose(scale: 1, alpha: 0, rise: 0), t: t, reduce: true)
            let exit = PillMotion.exit(from: .rest, t: t, reduce: true)
            XCTAssertEqual(enter.scale, 1); XCTAssertEqual(enter.rise, 0)
            XCTAssertEqual(exit.scale, 1); XCTAssertEqual(exit.rise, 0)
        }
        XCTAssertEqual(PillMotion.pop(0), 0)
        XCTAssertGreaterThan(PillMotion.pop(0.08), 0.15)
        XCTAssertEqual(PillMotion.pop(0.7), 0)
        XCTAssertNil(PillMotion.ring(0.6))
    }

    func testOffScreenLifecycleIsSteppedByTheClock() {
        for style in Self.surfaces { offScreenLifecycleIsSteppedByTheClock(pill(style)) }
    }

    func offScreenLifecycleIsSteppedByTheClock(_ pill: Pill) {
        pill.reduceMotion = false
        pill.show(.recording(latched: false))
        XCTAssertTrue(pill.isVisible)
        XCTAssertEqual(pill.view.pose.alpha, 0, "appears from nothing")
        pill.advance(by: 0.9)
        XCTAssertEqual(pill.view.pose, .rest, "settled entrance snaps to rest")
        pill.done()
        XCTAssertEqual(pill.mode, .done)
        let done = pill.snapshot()?.tiffRepresentation
        pill.advance(by: 0.1)
        XCTAssertNotEqual(done, pill.snapshot()?.tiffRepresentation, "the done moment moves")
        pill.hide()
        XCTAssertNil(pill.mode)
        XCTAssertTrue(pill.isVisible, "still leaving")
        pill.advance(by: 0.05)
        // Re-shown during the exit: turns around from where it is, no restart from nothing.
        let leaving = pill.view.pose
        pill.show(.recording(latched: true))
        XCTAssertEqual(pill.view.pose.alpha, leaving.alpha, accuracy: 0.05)
        pill.advance(by: 0.9)
        XCTAssertEqual(pill.view.pose, .rest)
        pill.hide()
        pill.advance(by: PillMotion.exitDuration + 0.01)
        XCTAssertFalse(pill.isVisible)
    }

    func testEveryStyleDrawsReactsToTheVoiceAndIdlesWhileTranscribing() {
        XCTAssertEqual(Set(PillStyle.allCases.map(\.displayName)).count, PillStyle.allCases.count, "unique menu names")
        for style in PillStyle.allCases {
            XCTAssertFalse(style.displayName.isEmpty)
            XCTAssertEqual(PillStyle(rawValue: style.rawValue), style)
            let pill = Pill()
            pill.style = style
            pill.reduceMotion = false
            pill.show(.recording(latched: false))
            pill.advance(by: 0.6, level: 0)
            let quiet = pill.snapshot()?.tiffRepresentation
            for _ in 0..<9 { pill.advance(by: 1.0 / 30, level: 0.6) }
            XCTAssertNotEqual(quiet, pill.snapshot()?.tiffRepresentation, "\(style) shows the voice")
            pill.show(.transcribing)
            pill.advance(by: 0.3, level: 0)
            let a = pill.snapshot()?.tiffRepresentation
            pill.advance(by: 0.3, level: 0)
            XCTAssertNotEqual(a, pill.snapshot()?.tiffRepresentation, "\(style) is alive while transcribing")
            pill.reduceMotion = true
            pill.hide()
            pill.show(.recording(latched: true))
            pill.advance(by: 0.5, level: 0.4)
            XCTAssertNotNil(pill.snapshot(), "\(style) under reduce motion")
        }
    }

    /// Aurora's light stays inside the capsule however loud the voice: the margin around it (shadow aside) is the
    /// same at silence and at a shout.
    func testAuroraLightStaysInsideTheCapsule() throws {
        func margin(level: Float) throws -> [UInt8] {
            let pill = Pill()
            pill.style = .aurora
            pill.reduceMotion = false
            pill.show(.recording(latched: false))
            pill.advance(by: 0.9, level: 0)
            for _ in 0..<12 { pill.advance(by: 1.0 / 30, level: level) }
            let rep = try XCTUnwrap(pill.snapshot()?.representations.first as? NSBitmapImageRep)
            // Rows above the capsule's top edge (2x pixels; the capsule starts `inset` pt from the top).
            let top = Int(PillView.inset) * 2 - 6
            return (0..<top).flatMap { y in stride(from: 0, to: rep.pixelsWide, by: 2).map { x in UInt8(255 * (rep.colorAt(x: x, y: y)?.alphaComponent ?? 0)) } }
        }
        // The soft shadow can round differently by a step or two; a glow leaking out is tens of steps.
        let worst = zip(try margin(level: 0), try margin(level: 0.7)).map { abs(Int($0) - Int($1)) }.max() ?? 0
        XCTAssertLessThanOrEqual(worst, 3)
    }

    func testDoneOnScreenHoldsThenLeavesByItself() {
        for style in Self.surfaces { doneOnScreenHoldsThenLeavesByItself(pill(style)) }
    }

    func doneOnScreenHoldsThenLeavesByItself(_ pill: Pill) {
        pill.animated = true
        pill.show(.recording(latched: true))
        pump(0.1)
        pill.done()
        XCTAssertEqual(pill.mode, .done)
        pump(PillMotion.doneHold - 0.1)
        XCTAssertEqual(pill.mode, .done, "holds the done moment")
        pump(0.5)
        XCTAssertNil(pill.mode)
        XCTAssertFalse(pill.isVisible)
        XCTAssertEqual(pill.panel?.isVisible, false)
    }
}

import XCTest
@testable import VoiceUse

/// The Orb pill: its motion (pure), the style registry, the off-screen surface (hit areas, containment, voice)
/// and, in a real panel on macOS 26+, the system glass behind it.
@MainActor
final class OrbTests: XCTestCase {
    func pump(_ seconds: Double) { RunLoop.main.run(until: Date(timeIntervalSinceNow: seconds)) }
    override func setUp() { _ = NSApplication.shared }

    func testSatellitesTravelOutWithALittleOvershootAndMeltBack() {
        XCTAssertEqual(OrbMotion.travel(0, reduce: false), 0)
        XCTAssertEqual(OrbMotion.travel(OrbMotion.travelDelay, reduce: false), 0, "a beat after the orb appears")
        let samples = stride(from: 0.0, through: 1.2, by: 1.0 / 120).map { OrbMotion.travel($0, reduce: false) }
        XCTAssertGreaterThanOrEqual(OrbMotion.travel(0.6, reduce: false), 0.98)
        XCTAssertGreaterThan(samples.max()!, 1.0, "a little overshoot (the glass bridge snaps)")
        XCTAssertLessThan(samples.max()!, 1.08)
        XCTAssertEqual(OrbMotion.travel(0, reduce: true), 1, "reduce motion: out at once")
        XCTAssertEqual(OrbMotion.travel(0.3, reduce: true), 1)
        XCTAssertEqual(OrbMotion.melt(0.1, reduce: false), 0, "the check pops first")
        XCTAssertGreaterThanOrEqual(OrbMotion.melt(0.40, reduce: false), 0.99)
        XCTAssertLessThanOrEqual(OrbMotion.melt(1, reduce: false), 1)
        XCTAssertEqual(OrbMotion.melt(0.5, reduce: true), 0, "reduce motion: the satellites fade instead")
    }

    func testBreathingAndRimAreBoundedAndStillUnderReduceMotion() {
        for t in stride(from: 0.0, through: 9.0, by: 0.1) {
            XCTAssertLessThanOrEqual(abs(OrbMotion.breath(t, idle: 1, reduce: false)), 1)
            XCTAssertEqual(OrbMotion.breath(t, idle: 0, reduce: false), 0, "no breathing while the voice is heard")
            XCTAssertEqual(OrbMotion.breath(t, idle: 1, reduce: true), 0)
        }
        XCTAssertNotEqual(OrbMotion.breath(1.05, idle: 1, reduce: false), 0)
        var last: CGFloat = -1
        for l in stride(from: 0.0, through: 1.0, by: 0.1) {
            let r = OrbMotion.rim(loud: l)
            XCTAssertGreaterThan(r, last); last = r
            XCTAssertGreaterThanOrEqual(r, 0.3); XCTAssertLessThanOrEqual(r, 1)
        }
        XCTAssertEqual(OrbMotion.rim(loud: 3), OrbMotion.rim(loud: 1), "clamped")
    }

    func testSatellitesSitBesideTheOrbAtRest() {
        let c = CGPoint(x: 84, y: 48)
        let rest = OrbMotion.satellites(center: c, out: 1)
        XCTAssertEqual(rest.cancel.x, c.x - OrbMotion.offset); XCTAssertEqual(rest.finish.x, c.x + OrbMotion.offset)
        XCTAssertEqual(rest.finish.x - rest.cancel.x + OrbMotion.satellite, OrbMotion.controlsWidth, "the controls span 128 pt")
        XCTAssertEqual(OrbMotion.offset - OrbMotion.orb / 2 - OrbMotion.satellite / 2, 8, "edge gap 8 pt")
        let inside = OrbMotion.satellites(center: c, out: 0)
        XCTAssertEqual(inside.cancel, c); XCTAssertEqual(inside.finish, c)
        XCTAssertEqual(OrbMotion.satelliteScale(out: 0), 0.5); XCTAssertEqual(OrbMotion.satelliteScale(out: 1), 1)
        XCTAssertEqual(OrbMotion.satelliteScale(out: 1.05), 1, "overshoot does not grow them")
    }

    func testOrbIsTheDefaultStyleAndPicksTheSurface() {
        XCTAssertEqual(PillStyle.standard, .orb)
        XCTAssertEqual(PillStyle(rawValue: "orb"), .orb)
        XCTAssertEqual(PillStyle.orb.displayName, "Orb")
        XCTAssertEqual(PillStyle.aurora.displayName, "Aurora")
        UserDefaults.standard.removeObject(forKey: "pillStyle")
        XCTAssertEqual(PillStyle.saved, .orb, "nothing picked = Orb")
        UserDefaults.standard.set("nonsense", forKey: "pillStyle")
        XCTAssertEqual(PillStyle.saved, .orb)
        UserDefaults.standard.set("aurora", forKey: "pillStyle")
        XCTAssertEqual(PillStyle.saved, .aurora, "a style picked before the orb existed stays picked")
        UserDefaults.standard.removeObject(forKey: "pillStyle")
        if #available(macOS 26.0, *) {
            XCTAssertEqual(PillStyle.orb.make().surface, .orb)
            let pill = Pill()
            pill.show(.recording(latched: false))
            XCTAssertTrue(pill.view is OrbView, "a fresh pill is the orb")
            pill.style = .aurora
            XCTAssertTrue(pill.view is PillView, "Aurora is the capsule")
            pill.style = .orb
            XCTAssertTrue(pill.view is OrbView)
        } else {
            XCTAssertEqual(PillStyle.orb.make().surface, .capsule, "older macOS: the Aurora capsule")
            let pill = Pill()
            pill.show(.recording(latched: false))
            XCTAssertTrue(pill.view is PillView)
        }
        XCTAssertEqual(PillStyle.aurora.make().surface, .capsule)
        XCTAssertEqual(PillStyle.classic.make().surface, .capsule)
    }

    func testPoseTrackEntersSettlesAndTurnsAroundMidExit() {
        var track = PillPoseTrack()
        track.enter(at: 0, fresh: true, reduce: false)
        XCTAssertEqual(track.pose(at: 0, reduce: false), .hidden)
        XCTAssertEqual(track.pose(at: 0.16, reduce: false).alpha, 1, accuracy: 1e-6)
        XCTAssertEqual(track.pose(at: 0.9, reduce: false), .rest, "settled: snapped to rest")
        track.exit(at: 1)
        let mid = track.pose(at: 1.09, reduce: false)
        XCTAssertLessThan(mid.alpha, 1); XCTAssertGreaterThan(mid.alpha, 0)
        XCTAssertFalse(track.exitFinished(at: 1.09))
        track.enter(at: 1.09, fresh: false, reduce: false)
        XCTAssertEqual(track.pose(at: 1.09, reduce: false).alpha, mid.alpha, accuracy: 1e-6, "turns around from where it is")
        XCTAssertFalse(track.exitFinished(at: 2), "no exit any more")
        var reduced = PillPoseTrack()
        reduced.enter(at: 0, fresh: true, reduce: true)
        XCTAssertEqual(reduced.pose(at: 0, reduce: true), PillMotion.Pose(scale: 1, alpha: 0, rise: 0))
        XCTAssertEqual(reduced.pose(at: 0.1, reduce: true).scale, 1, "reduce motion: a fade only")
    }

    func testOffScreenHitAreasFollowTheSatellites() {
        let view = OrbView()
        view.apply(.recording(latched: false), at: 0, animated: false)
        view.enter(at: 0, fresh: true)
        view.render(time: 0.2, level: 0)
        let c = CGPoint(x: view.bounds.midX, y: view.bounds.midY)
        let left = CGPoint(x: c.x - OrbMotion.offset, y: c.y), right = CGPoint(x: c.x + OrbMotion.offset, y: c.y)
        XCTAssertNil(view.hit(at: left), "still travelling out: not yet a button")
        view.render(time: 0.8, level: 0)
        XCTAssertEqual(view.hit(at: left), .cancel)
        XCTAssertEqual(view.hit(at: right), .finish)
        XCTAssertEqual(view.hit(at: CGPoint(x: left.x + 12, y: left.y + 8)), .cancel, "a 16 pt radius")
        XCTAssertNil(view.hit(at: c), "the orb itself is not a button")
        XCTAssertNil(view.hit(at: CGPoint(x: 4, y: 4)))
        view.apply(.transcribing, at: 0.8, animated: true)
        view.render(time: 1.0, level: 0)
        XCTAssertNil(view.hit(at: right), "no check while the clip is at Scribe")
        XCTAssertEqual(view.hit(at: left), .cancel, "the X still cancels an upload")
        view.apply(.done, at: 1.0, animated: true)
        view.render(time: 1.3, level: 0)
        XCTAssertNil(view.hit(at: left)); XCTAssertNil(view.hit(at: right))
        view.apply(.message("Nothing heard", tint: .systemOrange), at: 1.3, animated: true)
        view.render(time: 1.6, level: 0)
        XCTAssertNil(view.hit(at: left)); XCTAssertNil(view.hit(at: right))
        var hits: [PillView.Hit] = []
        view.onHit = { hits.append($0) }
        view.onHit(.finish)
        XCTAssertEqual(hits, [.finish])
    }

    /// The lights stay inside the sphere however loud the voice: the pixels around the orb and above the
    /// satellites (shadow aside) are the same at silence and at a shout, and the rim gets brighter at the shout.
    func testLightStaysInsideTheSphereAndTheRimAnswersTheVoice() throws {
        func shot(level: Float) throws -> NSBitmapImageRep {
            let pill = Pill()
            pill.style = .orb
            pill.reduceMotion = false
            pill.show(.recording(latched: false))
            guard pill.view is OrbView else { throw XCTSkip("no orb on this macOS") }
            pill.advance(by: 1.2, level: 0)
            for _ in 0..<12 { pill.advance(by: 1.0 / 30, level: level) }
            return try XCTUnwrap(pill.snapshot()?.representations.first as? NSBitmapImageRep)
        }
        let quiet = try shot(level: 0), loud = try shot(level: 0.7)
        // Every pixel (2x) outside the sphere and outside both satellites: all sides, the gaps between them too.
        let cx = Double(quiet.pixelsWide) / 2, cy = Double(quiet.pixelsHigh) / 2
        let orbR = Double(OrbMotion.orb) + 4, satR = Double(OrbMotion.satellite) + 4, off = Double(OrbMotion.offset) * 2
        var worst = 0, sampled = 0
        for y in stride(from: 0, to: quiet.pixelsHigh, by: 2) { for x in stride(from: 0, to: quiet.pixelsWide, by: 2) {
            let dx = Double(x) - cx, dy = Double(y) - cy
            guard hypot(dx, dy) > orbR, hypot(dx - off, dy) > satR, hypot(dx + off, dy) > satR else { continue }
            sampled += 1
            let a = Int(255 * (quiet.colorAt(x: x, y: y)?.alphaComponent ?? 0)), b = Int(255 * (loud.colorAt(x: x, y: y)?.alphaComponent ?? 0))
            worst = max(worst, abs(a - b))
        } }
        XCTAssertGreaterThan(sampled, 1000)
        XCTAssertLessThanOrEqual(worst, 3, "nothing leaks out of the sphere")
        // The lower-left rim (the caustic) is brighter with the voice.
        let r = Int(OrbMotion.orb) - 3
        let a = 205.0 * Double.pi / 180
        let px = Int(cx) + Int(Double(r) * cos(a)), py = Int(cy) - Int(Double(r) * sin(a))   // bitmap rows go down
        func brightness(_ rep: NSBitmapImageRep) -> CGFloat {
            var sum: CGFloat = 0
            for dy in -2...2 { for dx in -2...2 { if let c = rep.colorAt(x: px + dx, y: py + dy) { sum += (c.redComponent + c.greenComponent + c.blueComponent) * c.alphaComponent } } }
            return sum
        }
        XCTAssertGreaterThan(brightness(loud), brightness(quiet) * 1.15, "the rim brightens with the voice")
    }

    func testReduceMotionNeverTravelsOrBreathes() throws {
        let pill = Pill()
        pill.style = .orb
        pill.reduceMotion = true
        pill.show(.recording(latched: false))
        guard let view = pill.view as? OrbView else { throw XCTSkip("no orb on this macOS") }
        pill.advance(by: 0.05, level: 0)
        let c = CGPoint(x: view.bounds.midX, y: view.bounds.midY)
        XCTAssertEqual(view.hit(at: CGPoint(x: c.x - OrbMotion.offset, y: c.y)), .cancel, "the satellites are out at once")
        XCTAssertEqual(view.pose.scale, 1, "a fade only")
        pill.advance(by: 4, level: 0)                         // deep in the idle breathing window
        for _ in 0..<8 {
            pill.advance(by: 0.15, level: 0)
            XCTAssertTrue(CATransform3DIsIdentity(view.visualizer.layer.transform), "no breathing under reduce motion")
            XCTAssertEqual(view.hit(at: CGPoint(x: c.x - OrbMotion.offset, y: c.y)), .cancel, "the satellites stay put")
        }
        // Done: the satellites fade where they are (no melt), and stop being buttons at once.
        pill.done()
        pill.advance(by: 0.05, level: 0)
        XCTAssertNil(view.hit(at: CGPoint(x: c.x - OrbMotion.offset, y: c.y)), "no X once the text landed")
        pill.advance(by: OrbMotion.meltDelay + OrbMotion.meltFade, level: 0)
        XCTAssertEqual(view.satelliteOpacity, 0, accuracy: 0.01, "faded out")
        XCTAssertEqual(view.satelliteCenters.cancel.x, c.x - OrbMotion.offset, accuracy: 0.01, "never moved")
    }

    /// The same OrbView serves every appearance: the second dictation must start over (satellites inside, idle
    /// breathing after a silence), not inherit the first one's voice clock.
    func testReShownOrbStartsOver() throws {
        let pill = Pill()
        pill.style = .orb
        pill.reduceMotion = false
        pill.show(.recording(latched: false))
        guard let view = pill.view as? OrbView else { throw XCTSkip("no orb on this macOS") }
        for _ in 0..<300 { pill.advance(by: 1.0 / 30, level: 0.6) }    // 10 s of talking
        pill.hide()
        pill.advance(by: PillMotion.exitDuration + 0.05)
        XCTAssertFalse(pill.isVisible)
        pill.show(.recording(latched: false))
        let c = CGPoint(x: view.bounds.midX, y: view.bounds.midY)
        pill.advance(by: 0.05, level: 0)
        XCTAssertNil(view.hit(at: CGPoint(x: c.x - OrbMotion.offset, y: c.y)), "satellites start inside the orb again")
        pill.advance(by: 4, level: 0)
        var breathed = false
        for _ in 0..<40 { pill.advance(by: 0.05, level: 0); if !CATransform3DIsIdentity(view.visualizer.layer.transform) { breathed = true } }
        XCTAssertTrue(breathed, "idle breathing after a silence on the second appearance")
    }

    func testDemoRendersTheOrb() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("orb-demo-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        XCTAssertTrue(Demo.render(to: dir, styles: [.orb]))
        for name in ["pill-orb.png", "pill-orb.gif", "pill.gif", "pill-message.png"] {
            XCTAssertTrue(FileManager.default.fileExists(atPath: dir.appendingPathComponent(name).path), name)
        }
    }

    /// In a real panel the sphere and the satellites are system glass: one container, three clear untinted glass
    /// views, every click ours, and the entrance/exit fade on the window.
    func testLivePanelHasSystemGlassAndKeepsTheMouse() throws {
        #if compiler(>=6.2)
        guard #available(macOS 26.0, *), OrbView.glassAvailable else { throw XCTSkip("no system glass here") }
        let pill = Pill()
        pill.animated = true
        pill.style = .orb
        pill.show(.recording(latched: true))
        guard let panel = pill.panel, let view = pill.view as? OrbView else { return XCTFail("no panel or orb") }
        XCTAssertTrue(view.ownsWindowAlpha)
        let containers = view.subviews.compactMap { $0 as? NSGlassEffectContainerView }
        XCTAssertEqual(containers.count, 1)
        let glass = containers.first?.contentView?.subviews.compactMap { $0 as? NSGlassEffectView } ?? []
        XCTAssertEqual(glass.count, 3, "the orb and two satellites")
        XCTAssertEqual(containers.first?.spacing, 6)
        for g in glass {
            XCTAssertEqual(g.style, .clear)
            XCTAssertNil(g.tintColor, "colour lives in the layers, so the glass views stay mergeable")
            XCTAssertEqual(g.frame.width, g.frame.height, "circles")
        }
        pump(1.3)                                               // entrance and satellite travel settled
        XCTAssertEqual(panel.alphaValue, 1, accuracy: 0.01, "faded in on the window")
        let orb = glass.max { $0.frame.width < $1.frame.width }!
        XCTAssertEqual(orb.frame.width, OrbMotion.orb, accuracy: 0.01)
        XCTAssertEqual(orb.frame.midX, view.bounds.midX, accuracy: 0.5)
        let sats = glass.filter { $0 !== orb }
        XCTAssertEqual(Set(sats.map { ($0.frame.midX - view.bounds.midX).rounded() }), [-OrbMotion.offset, OrbMotion.offset], "satellites at rest beside the orb")
        // The glass never takes the mouse: every point in the view hit-tests to the view itself.
        for p in [CGPoint(x: view.bounds.midX, y: view.bounds.midY), CGPoint(x: view.bounds.midX - OrbMotion.offset, y: view.bounds.midY)] {
            XCTAssertTrue(view.hitTest(view.convert(p, to: view.superview)) === view)
        }
        XCTAssertFalse(panel.canBecomeKey)
        pill.show(.message("Nothing heard", tint: .systemOrange))
        pump(0.3)
        XCTAssertTrue(containers.first!.isHidden, "the orb glass gives way to the message lozenge")
        let lozenge = view.subviews.compactMap { $0 as? NSGlassEffectView }.first
        XCTAssertNotNil(lozenge); XCTAssertEqual(lozenge?.isHidden, false)
        // A style swap while up re-hosts the other surface in the same panel, centred, at full window alpha.
        pill.show(.recording(latched: false))
        pump(0.3)
        pill.style = .aurora
        pump(0.1)
        XCTAssertTrue(pill.view is PillView)
        XCTAssertTrue(panel.contentView === pill.view)
        XCTAssertEqual(panel.alphaValue, 1, accuracy: 0.01)
        XCTAssertEqual(panel.frame.width, pill.view.frame.width)
        if let screen = NSScreen.screens.first(where: { $0.frame.intersects(panel.frame) }) { XCTAssertEqual(panel.frame.midX, screen.visibleFrame.midX, accuracy: 1) }
        pill.style = .orb
        pump(0.1)
        let orbAgain = try XCTUnwrap(pill.view as? OrbView)
        XCTAssertTrue(panel.contentView === orbAgain)
        XCTAssertEqual(orbAgain.subviews.compactMap { $0 as? NSGlassEffectContainerView }.count, 1, "the glass is back")
        pill.hide()
        pump(0.4)
        XCTAssertEqual(panel.alphaValue, 0, accuracy: 0.01)
        XCTAssertFalse(panel.isVisible)
        #else
        throw XCTSkip("built with a toolchain older than the macOS 26 SDK")
        #endif
    }
}

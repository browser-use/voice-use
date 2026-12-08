import AppKit
import QuartzCore

/// Wispr Flow's floating pill, bottom center of the screen while a dictation runs. Dark, rounded, three parts:
/// an X (cancel), the voice (a PillVisualizer style), a check (finish). A non-activating panel that never becomes
/// key, so the app the user dictates into keeps focus even when the buttons are clicked.
///
/// One clock drives every pixel: seconds since the pill appeared. On screen a display link ticks it (~60 Hz) while
/// the pill is up and stops when it is gone; off screen (`--demo`, tests) level() and advance(by:) step it, so the
/// demo renders exactly what the screen shows.
@MainActor
final class Pill {
    enum Mode: Equatable {
        /// Recording. `latched` is hands-free (Fn+Space); otherwise Fn is being held.
        case recording(latched: Bool)
        /// The clip is at Scribe: the voice idles, the check is disabled, the X still cancels.
        case transcribing
        /// The text landed: the check fills and pops for a beat, then the pill leaves (see done()).
        case done
        /// A short notice ("Nothing heard", an error): text only, no buttons.
        case message(String, tint: NSColor)
    }
    var onCancel: () -> Void = {}
    var onFinish: () -> Void = {}
    private(set) var mode: Mode?
    /// The look between the buttons. A change shows at once if the pill is up.
    var style: PillStyle = .standard {
        didSet {
            // Up: re-style in place (a surface swap replaces the view). Leaving or hidden: the next appear() installs.
            guard style != oldValue, let mode, isVisible else { return }
            install()
            if let panel, !view.ownsWindowAlpha { panel.alphaValue = 1 }
            view.apply(mode, at: now, animated: true)
            tick()
        }
    }
    /// nil follows System Settings > Accessibility > Reduce motion (read when the pill appears).
    var reduceMotion: Bool?

    /// The drawing: the capsule (`PillView`) or the Liquid Glass orb (`OrbView`), chosen by the style's surface.
    private(set) var view: any PillSurface = PillView()
    private var surface = PillSurfaceKind.capsule
    /// The style the current visualizer was made from (a change while the pill leaves is applied when it comes back).
    private var installed: PillStyle?
    private(set) var panel: PillPanel?
    /// Drawn: on screen, or (off screen) between show() and the end of the exit.
    private(set) var isVisible = false
    private var level: Float = 0
    /// Off-screen clock; on screen the time comes from CACurrentMediaTime().
    private var clock: TimeInterval = 0
    private var appearedAt: CFTimeInterval = 0
    private var ticker: PillTicker?
    private var pending: DispatchWorkItem?
    private var hiding: DispatchWorkItem?
    private var watchdog: DispatchWorkItem?
    /// Chosen when the pill appears (the screen under the mouse) and kept until it hides, so a re-style never moves it.
    private var screen: NSScreen?
    /// `--demo` and tests run without an AppKit run loop: no panel, no display link, level() steps the clock 1/30 s.
    /// Tests set `animated` to exercise the panel anyway.
    var animated: Bool?
    private var live: Bool { animated ?? (NSApp?.isRunning ?? false) }
    private var now: TimeInterval { live ? CACurrentMediaTime() - appearedAt : clock }

    init() { wire(view) }

    private func wire(_ v: any PillSurface) {
        v.onHit = { [weak self] hit in
            switch hit {
            case .cancel: self?.onCancel()
            case .finish: self?.onFinish()
            }
        }
    }

    /// Shows (or re-styles) the pill. `after` delays the first appearance (Fn+Delete should not flash a pill);
    /// a hide() or show() before then cancels or replaces it. A visible pill morphs to the new mode.
    func show(_ mode: Mode, after delay: TimeInterval = 0) {
        hiding?.cancel(); hiding = nil
        let wasLeaving = isVisible && self.mode == nil
        self.mode = mode
        if isVisible {
            if wasLeaving {
                watchdog?.cancel(); watchdog = nil
                if installed != style { install() }
                view.enter(at: now, fresh: false)
            }
            view.apply(mode, at: now, animated: true)
            tick()
            return
        }
        guard live else { appear(); return }
        pending?.cancel()
        if delay > 0 {
            let work = DispatchWorkItem { [weak self] in self?.appear() }
            pending = work
            DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
        } else {
            appear()
        }
    }

    /// 0...1, called about 30 times a second while recording. Off screen it also steps the clock by 1/30 s.
    func level(_ value: Float) {
        level = value.isNaN ? 0 : min(1, max(0, value))
        if !live { advance(by: 1.0 / 30) }
    }

    /// Off screen only: move the clock `dt` seconds (optionally with a new level) and draw that frame.
    func advance(by dt: TimeInterval, level value: Float? = nil) {
        if let value { level = value.isNaN ? 0 : min(1, max(0, value)) }
        guard isVisible, !live else { return }
        clock += dt
        tick()
    }

    /// The transcript landed: the check fills and pops, a ring goes out, then the pill leaves. On screen it hides
    /// itself after `PillMotion.doneHold`; off screen the caller hides it.
    func done() {
        guard mode != nil else { return }
        show(.done)
        if live { hide(after: PillMotion.doneHold) }
    }

    func hide(after delay: TimeInterval = 0) {
        hiding?.cancel(); hiding = nil
        if delay > 0 {
            let work = DispatchWorkItem { [weak self] in self?.hide() }
            hiding = work
            DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
            return
        }
        pending?.cancel(); pending = nil
        let leaving = mode != nil
        mode = nil
        guard isVisible, leaving else { return }
        view.exit(at: now)
        if live {
            // The display link drives the exit; if it stalls (display asleep), the panel still goes.
            let work = DispatchWorkItem { [weak self] in if self?.mode == nil { self?.finishExit() } }
            watchdog = work
            DispatchQueue.main.asyncAfter(deadline: .now() + PillMotion.exitDuration + 0.1, execute: work)
        }
        tick()
    }

    /// The pill drawn to an image (2x), for the demo renderer and the report. Works off screen.
    func snapshot() -> NSImage? { view.snapshot() }

    private func appear() {
        pending = nil
        guard let mode else { return }
        isVisible = true
        clock = 0
        appearedAt = CACurrentMediaTime()
        install()
        view.apply(mode, at: 0, animated: false)
        view.enter(at: 0, fresh: true)
        guard live else { tick(); return }
        let panel = self.panel ?? makePanel()
        let mouse = NSEvent.mouseLocation
        screen = NSScreen.screens.first { $0.frame.contains(mouse) } ?? NSScreen.main ?? NSScreen.screens.first
        tick()          // the first (transparent) frame, before the panel is ordered front
        place()
        if !view.ownsWindowAlpha { panel.alphaValue = 1 }
        panel.orderFrontRegardless()
        ticker?.stop()
        ticker = PillTicker(view: view) { [weak self] in self?.tick() }
    }

    /// A fresh visualizer of the current style (clean state for every appearance). A style that wants the other
    /// surface (orb <-> capsule) swaps the view, in the panel too if it is up.
    private func install() {
        installed = style
        let v = style.make()
        if v.surface != surface || (v.surface == .orb) != (view is OrbView) {
            surface = v.surface
            let fresh: any PillSurface = v.surface == .orb ? OrbView() : PillView()
            wire(fresh)
            view = fresh
            if let panel {
                panel.contentView = fresh
                if live, isVisible { ticker?.stop(); ticker = PillTicker(view: fresh) { [weak self] in self?.tick() } }
            }
        }
        view.setVisualizer(v, reduceMotion: reduceMotion ?? NSWorkspace.shared.accessibilityDisplayShouldReduceMotion)
    }

    private func tick() {
        guard isVisible else { return }
        let t = now
        let size = view.frame.size
        view.render(time: t, level: level)
        if live, view.frame.size != size { place() }
        if mode == nil, view.exitFinished(at: t) { finishExit() }
    }

    private func finishExit() {
        watchdog?.cancel(); watchdog = nil
        ticker?.stop(); ticker = nil
        isVisible = false
        screen = nil
        level = 0
        if let panel { panel.orderOut(nil); panel.alphaValue = 0 }
        view.clearHover()
    }

    private func makePanel() -> PillPanel {
        let panel = PillPanel(contentRect: view.frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.contentView = view
        panel.isOpaque = false
        panel.backgroundColor = .clear
        // The capsule layer draws its own shadow (so snapshots have it too); a window shadow on top would double it.
        panel.hasShadow = false
        panel.level = .statusBar
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        panel.hidesOnDeactivate = false
        panel.ignoresMouseEvents = false
        panel.acceptsMouseMovedEvents = true
        panel.isMovable = false
        panel.isReleasedWhenClosed = false
        panel.animationBehavior = .none
        panel.alphaValue = 0
        self.panel = panel
        return panel
    }

    /// Centered on the screen under the mouse (where the user is typing, most likely), capsule 24 pt above the
    /// Dock / screen bottom.
    private func place() {
        guard let panel, let screen else { return }
        let f = screen.visibleFrame
        let size = view.frame.size
        let origin = NSPoint(x: (f.midX - size.width / 2).rounded(), y: f.minY + 24 - PillView.inset)
        panel.setFrame(NSRect(origin: origin, size: size), display: true)
    }
}

/// Never key, never main: a click on the pill leaves the user's app in front.
final class PillPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

/// The pill's clock on screen: the view's display link (vsync, capped at 60 Hz so ProMotion does not double the
/// work). A display link stays silent while the window is not visible (display asleep, screen locked, a headless
/// test run); if it has not ticked within 0.1 s, a plain 60 Hz timer takes over for the rest of this appearance.
@MainActor
final class PillTicker: NSObject {
    private var link: CADisplayLink?
    private var timer: Timer?
    private var linkTicks = 0
    private let onTick: () -> Void

    init(view: NSView, onTick: @escaping () -> Void) {
        self.onTick = onTick
        super.init()
        guard view.window != nil else { startTimer(); return }
        let link = view.displayLink(target: self, selector: #selector(step(_:)))
        link.preferredFrameRateRange = CAFrameRateRange(minimum: 30, maximum: 60, preferred: 60)
        link.add(to: .main, forMode: .common)
        self.link = link
        let check = Timer(timeInterval: 0.1, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.link != nil, self.linkTicks == 0 else { return }
                self.link?.invalidate(); self.link = nil
                self.startTimer()
            }
        }
        RunLoop.main.add(check, forMode: .common)
    }

    private func startTimer() {
        let timer = Timer(timeInterval: 1.0 / 60, repeats: true) { [weak self] _ in MainActor.assumeIsolated { self?.onTick() } }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    @objc private func step(_ link: CADisplayLink) { linkTicks += 1; onTick() }

    /// Needed: the link retains its target.
    func stop() { link?.invalidate(); link = nil; timer?.invalidate(); timer = nil }
}

/// The pill's own motion as pure functions of time (seconds since the event), so it can be stepped and tested.
enum PillMotion {
    /// What the whole pill does: scale about its center, opacity, vertical offset in pt (negative = lower).
    struct Pose: Equatable {
        var scale: CGFloat, alpha: CGFloat, rise: CGFloat
        static let rest = Pose(scale: 1, alpha: 1, rise: 0)
        static let hidden = Pose(scale: 0.85, alpha: 0, rise: -6)
    }
    static let exitDuration: TimeInterval = 0.18
    /// How long the done moment holds before the exit.
    static let doneHold: TimeInterval = 0.42
    /// Mode crossfade (buttons + voice <-> message text).
    static let crossfade: TimeInterval = 0.24
    /// Check color changes (latch, transcribing, done).
    static let recolor: TimeInterval = 0.16
    /// A width change has settled by then.
    static let morphSettle: TimeInterval = 0.6
    /// The entrance spring has settled (within 0.1 %) by then.
    static let enterSettle: TimeInterval = 0.8

    /// Damped spring from 0 to 1 (SwiftUI-style response/damping). Overshoots a little when damping < 1.
    static func spring(_ t: Double, response: Double = 0.34, damping: Double = 0.62) -> Double {
        guard t > 0 else { return 0 }
        let w0 = 2 * .pi / response
        let wd = w0 * sqrt(1 - damping * damping)
        return 1 - exp(-damping * w0 * t) * (cos(wd * t) + damping * w0 / wd * sin(wd * t))
    }

    static func easeOut(_ p: Double) -> Double {
        let q = 1 - min(1, max(0, p))
        return 1 - q * q * q
    }

    /// Spring in from `from` (a fresh appearance starts at `.hidden`). Reduce motion: a fade only.
    static func entrance(from: Pose, t: Double, reduce: Bool) -> Pose {
        let alpha = from.alpha + (1 - from.alpha) * CGFloat(easeOut(t / (reduce ? 0.2 : 0.16)))
        if reduce { return Pose(scale: 1, alpha: alpha, rise: 0) }
        let s = CGFloat(spring(t))
        return Pose(scale: from.scale + (1 - from.scale) * s, alpha: alpha, rise: from.rise * (1 - s))
    }

    /// Shrink, sink a little and fade, from wherever it was. Reduce motion: a fade only.
    static func exit(from: Pose, t: Double, reduce: Bool) -> Pose {
        let p = CGFloat(easeOut(t / exitDuration))
        let alpha = from.alpha * (1 - p)
        if reduce { return Pose(scale: from.scale, alpha: alpha, rise: from.rise) }
        return Pose(scale: from.scale + (0.9 - from.scale) * p, alpha: alpha, rise: from.rise + (-3 - from.rise) * p)
    }

    /// Extra scale for the check after a latch or done: a quick kick (~+22 % at 80 ms) that settles in ~0.4 s.
    static func pop(_ t: Double) -> CGFloat {
        guard t > 0, t < 0.6 else { return 0 }
        return CGFloat(0.55 * exp(-t / 0.09) * sin(t * 2 * .pi / 0.32))
    }

    /// The done ring around the check: grows to ~2x and fades out in 0.5 s. nil when over.
    static func ring(_ t: Double) -> (scale: CGFloat, alpha: CGFloat)? {
        guard t >= 0, t < 0.5 else { return nil }
        let e = CGFloat(easeOut(t / 0.5))
        return (1 + 1.1 * e, 0.7 * (1 - e))
    }
}

/// A color as sRGB components, for blending between two fills.
struct RGBA: Equatable {
    var r: CGFloat, g: CGFloat, b: CGFloat, a: CGFloat

    init(r: CGFloat, g: CGFloat, b: CGFloat, a: CGFloat) { self.r = r; self.g = g; self.b = b; self.a = a }
    init(_ color: CGColor) {
        let c = color.converted(to: CGColorSpace(name: CGColorSpace.sRGB)!, intent: .defaultIntent, options: nil)?.components ?? [0, 0, 0, 1]
        if c.count >= 4 { self.init(r: c[0], g: c[1], b: c[2], a: c[3]) } else { self.init(r: c[0], g: c[0], b: c[0], a: c.last ?? 1) }
    }

    func alpha(_ a: CGFloat) -> RGBA { RGBA(r: r, g: g, b: b, a: a) }
    func mix(_ o: RGBA, _ t: CGFloat) -> RGBA { RGBA(r: r + (o.r - r) * t, g: g + (o.g - g) * t, b: b + (o.b - b) * t, a: a + (o.a - a) * t) }
    var cgColor: CGColor { CGColor(srgbRed: r, green: g, blue: b, alpha: a) }
}

/// What Pill needs from its drawing, so the capsule and the orb are interchangeable: the enter/exit/mode contract,
/// rendering at a time, hit callbacks, snapshots.
@MainActor
protocol PillSurface: NSView {
    var onHit: (PillView.Hit) -> Void { get set }
    /// The whole surface's entrance/exit pose right now.
    var pose: PillMotion.Pose { get }
    /// true: the pose alpha is applied to the window (system glass cannot be faded by a layer), so Pill leaves
    /// `panel.alphaValue` to the surface while it is up.
    var ownsWindowAlpha: Bool { get }
    func setVisualizer(_ v: any PillVisualizer, reduceMotion: Bool)
    func enter(at t: TimeInterval, fresh: Bool)
    func exit(at t: TimeInterval)
    func exitFinished(at t: TimeInterval) -> Bool
    func apply(_ mode: Pill.Mode, at t: TimeInterval, animated: Bool)
    func render(time t: TimeInterval, level: Float)
    func snapshot() -> NSImage?
    func clearHover()
}

/// The entrance/exit state of a surface, as a function of time: start an entrance (from nothing, or from where
/// it is when re-shown during the exit), start an exit, evaluate the pose at `t`. Shared by both surfaces.
struct PillPoseTrack {
    private(set) var pose = PillMotion.Pose.rest
    private var enterAt: TimeInterval?, enterFrom = PillMotion.Pose.rest
    private var exitAt: TimeInterval?, exitFrom = PillMotion.Pose.rest

    mutating func enter(at t: TimeInterval, fresh: Bool, reduce: Bool) {
        enterFrom = fresh ? (reduce ? PillMotion.Pose(scale: 1, alpha: 0, rise: 0) : .hidden) : pose
        enterAt = t
        exitAt = nil
    }

    mutating func exit(at t: TimeInterval) {
        exitFrom = pose
        exitAt = t
    }

    func exitFinished(at t: TimeInterval) -> Bool { exitAt.map { t - $0 >= PillMotion.exitDuration } ?? false }
    var exiting: Bool { exitAt != nil }

    /// The pose at `t`. A settled entrance (~0.8 s) snaps to rest, so the spring's last sub-pixel wobble stops costing frames.
    mutating func pose(at t: TimeInterval, reduce: Bool) -> PillMotion.Pose {
        var p = PillMotion.Pose.rest
        if let enterAt {
            if t - enterAt < PillMotion.enterSettle { p = PillMotion.entrance(from: enterFrom, t: t - enterAt, reduce: reduce) } else { self.enterAt = nil }
        }
        if let exitAt { p = PillMotion.exit(from: exitFrom, t: t - exitAt, reduce: reduce) }
        pose = p
        return p
    }
}

/// The capsule as a layer tree (no per-frame redraw: a frame moves a few small layers). Hit-tests its two buttons
/// itself. Layer-hosting so it renders the same on screen and into a snapshot. Everything that moves is a function
/// of the time passed to render(time:), so it can be stepped without a run loop.
final class PillView: NSView, PillSurface {
    enum Hit: Equatable { case cancel, finish }
    var onHit: (Hit) -> Void = { _ in }
    var ownsWindowAlpha: Bool { false }

    static let height: CGFloat = 40
    /// Room around the capsule for its shadow, the entrance overshoot and the done ring.
    static let inset: CGFloat = 20
    static let controlsWidth: CGFloat = 172
    static let button: CGFloat = 26
    /// Button distance from the capsule edge, and the gap between a button and the voice.
    static let edge: CGFloat = 7
    static let gap: CGFloat = 4
    static let capsuleFill = CGColor(gray: 0.09, alpha: 0.96)
    static let capsuleBorder = CGColor(gray: 1, alpha: 0.08)

    private(set) var visualizer: any PillVisualizer = PillClassic()
    private(set) var reduceMotion = false

    /// The whole pill: entrance/exit scale, fade and rise.
    private let body = CALayer()
    private let capsule = CALayer()
    /// Buttons + voice, crossfaded against `message`.
    private let controls = CALayer()
    private let message = CALayer()
    private let cancelDisk = CALayer(), cancelGlyph = CALayer()
    private let finishDisk = CALayer(), finishGlyph = CALayer()
    private let ring = CALayer()
    private let dot = CALayer(), text = CATextLayer()

    private var mode: Pill.Mode = .recording(latched: false)
    private var finishEnabled = true
    private var hover: Hit?
    private var pressed: Hit?
    private var cancelRect = CGRect.zero, finishRect = CGRect.zero

    // Motion state: (from, to, start time) per property; render(time:) evaluates them.
    private var track = PillPoseTrack()
    /// The pose last written to the layers.
    private var shown = PillMotion.Pose.rest
    var pose: PillMotion.Pose { track.pose }
    private var widthFrom = controlsWidth, widthTo = controlsWidth, morphAt: TimeInterval?
    private var showsControls = true, crossfadeAt: TimeInterval?
    private var fillFrom = RGBA(CGColor(gray: 1, alpha: 0.18)), fillTo = RGBA(CGColor(gray: 1, alpha: 0.18))
    private var glyphFrom: CGFloat = 1, glyphTo: CGFloat = 1, recolorAt: TimeInterval?
    private var popAt: TimeInterval?, ringAt: TimeInterval?
    /// What the check shows now, before hover.
    private var fill = RGBA(CGColor(gray: 1, alpha: 0.18)), glyphAlpha: CGFloat = 1

    init() {
        super.init(frame: NSRect(x: 0, y: 0, width: Self.controlsWidth + 2 * Self.inset, height: Self.height + 2 * Self.inset))
        let root = CALayer()
        root.contentsScale = 2
        layer = root
        wantsLayer = true
        root.addSublayer(body)
        capsule.backgroundColor = Self.capsuleFill
        capsule.cornerRadius = Self.height / 2
        capsule.borderWidth = 1
        capsule.borderColor = Self.capsuleBorder
        capsule.shadowColor = CGColor(gray: 0, alpha: 1)
        capsule.shadowOpacity = 0.45
        capsule.shadowRadius = 10
        capsule.shadowOffset = CGSize(width: 0, height: -3)
        body.addSublayer(capsule)
        capsule.addSublayer(controls)
        capsule.addSublayer(message)
        for disk in [cancelDisk, finishDisk] {
            disk.cornerRadius = Self.button / 2
            disk.bounds = CGRect(x: 0, y: 0, width: Self.button, height: Self.button)
            controls.addSublayer(disk)
        }
        ring.bounds = CGRect(x: 0, y: 0, width: Self.button, height: Self.button)
        ring.cornerRadius = Self.button / 2
        ring.borderWidth = 1.5
        ring.isHidden = true
        controls.addSublayer(ring)
        cancelGlyph.contents = Self.glyph("xmark", size: 10, weight: .semibold)
        finishGlyph.contents = Self.glyph("checkmark", size: 10, weight: .bold)
        for glyph in [cancelGlyph, finishGlyph] {
            glyph.contentsScale = 2
            glyph.contentsGravity = .resizeAspect
            controls.addSublayer(glyph)
        }
        dot.bounds = CGRect(x: 0, y: 0, width: 8, height: 8)
        dot.cornerRadius = 4
        message.addSublayer(dot)
        text.contentsScale = 2
        text.truncationMode = .end
        text.isWrapped = false
        text.alignmentMode = .left
        message.addSublayer(text)
        setVisualizer(visualizer, reduceMotion: false)
        apply(.recording(latched: false), at: 0, animated: false)
        render(time: 0, level: 0)
    }

    required init?(coder: NSCoder) { nil }

    /// Puts `v` between the buttons (replacing the current one).
    func setVisualizer(_ v: any PillVisualizer, reduceMotion: Bool) {
        if v !== visualizer { visualizer.layer.removeFromSuperlayer() }
        visualizer = v
        self.reduceMotion = reduceMotion
        v.reduceMotion(reduceMotion)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let inner = v.width - 2 * (Self.edge + Self.button + Self.gap)
        v.layer.bounds = CGRect(x: 0, y: 0, width: inner, height: Self.height)
        v.layer.position = CGPoint(x: capsule.bounds.width / 2, y: Self.height / 2)
        controls.insertSublayer(v.layer, at: 0)
        v.layout(in: v.layer.bounds)
        CATransaction.commit()
    }

    /// Starts the entrance at `t`: from nothing (`fresh`) or, when re-shown during the exit, from where it is.
    func enter(at t: TimeInterval, fresh: Bool) { track.enter(at: t, fresh: fresh, reduce: reduceMotion) }

    func exit(at t: TimeInterval) { track.exit(at: t) }

    func exitFinished(at t: TimeInterval) -> Bool { track.exitFinished(at: t) }

    /// Sets the targets for `mode`; `animated` morphs from what is shown at `t`, otherwise it snaps.
    /// While a width morph runs, the frame (and so the panel) is as wide as its widest moment.
    func apply(_ mode: Pill.Mode, at t: TimeInterval, animated: Bool) {
        let old = self.mode
        self.mode = mode
        let accent = RGBA(visualizer.tint.accent ?? NSColor.systemGreen.cgColor)
        var buttons = true
        var fill = RGBA(CGColor(gray: 1, alpha: 0.18)), glyph: CGFloat = 1
        switch mode {
        case .recording(let latched):
            finishEnabled = true
            if latched { fill = accent.alpha(0.35) }
        case .transcribing:
            finishEnabled = false
            fill = RGBA(CGColor(gray: 1, alpha: 0.08))
            glyph = 0.35
        case .done:
            finishEnabled = false
            fill = accent.alpha(0.9)
        case .message(let string, let tint):
            buttons = false
            finishEnabled = false
            fill = fillTo; glyph = glyphTo
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            dot.backgroundColor = tint.cgColor
            text.string = NSAttributedString(string: string, attributes: [
                .font: NSFont.systemFont(ofSize: 13, weight: .medium),
                .foregroundColor: NSColor(white: 1, alpha: 0.92),
            ])
            CATransaction.commit()
        }
        let width: CGFloat
        if buttons {
            width = visualizer.width
        } else {
            let measured = (text.string as? NSAttributedString)?.size().width ?? 0
            width = max(100, min(420, (14 + 8 + 8 + measured + 16).rounded(.up)))
        }
        if animated {
            if width != widthTo { widthFrom = capsule.bounds.width; morphAt = reduceMotion ? nil : t }
            if buttons != showsControls { crossfadeAt = t }
            fillFrom = self.fill; glyphFrom = glyphAlpha; recolorAt = t
            let latchedNow = old == .recording(latched: false) && mode == .recording(latched: true)
            let doneNow = old != .done && mode == .done
            if !reduceMotion && (latchedNow || doneNow) { popAt = t }
            if !reduceMotion && doneNow { ringAt = t }
        } else {
            widthFrom = width; morphAt = nil; crossfadeAt = nil; recolorAt = nil; popAt = nil; ringAt = nil
        }
        widthTo = width
        showsControls = buttons
        fillTo = fill; glyphTo = glyph
    }

    /// Draws the frame at `t` (seconds since the pill appeared): pose, width, crossfade, check, then the voice.
    func render(time t: TimeInterval, level: Float) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }

        let p = track.pose(at: t, reduce: reduceMotion)
        if body.opacity != Float(p.alpha) || p != shown {
            shown = p
            body.opacity = Float(p.alpha)
            body.transform = CATransform3DScale(CATransform3DMakeTranslation(0, p.rise, 0), p.scale, p.scale, 1)
        }

        // Width: a spring between the two, inside a frame as wide as the wider one until it settles.
        var w = widthTo, frameWidth = widthTo
        if let morphAt {
            if t - morphAt < PillMotion.morphSettle {
                w = widthFrom + (widthTo - widthFrom) * CGFloat(PillMotion.spring(t - morphAt, response: 0.3, damping: 0.86))
                frameWidth = max(widthFrom, widthTo)
            } else {
                self.morphAt = nil
            }
        }
        let size = NSSize(width: frameWidth + 2 * Self.inset, height: Self.height + 2 * Self.inset)
        if frame.size != size || body.bounds.size != size {
            frame = NSRect(origin: .zero, size: size)
            body.bounds = CGRect(origin: .zero, size: size)
            body.position = CGPoint(x: size.width / 2, y: size.height / 2)
        }
        if capsule.bounds.width != w || capsule.position.x != size.width / 2 { layoutCapsule(width: w, in: size) }

        // Crossfade buttons + voice <-> message: the old side fades out quickly, the new one comes in under it.
        var c: CGFloat = showsControls ? 1 : 0, m: CGFloat = 1 - c
        if let crossfadeAt {
            let q = (t - crossfadeAt) / PillMotion.crossfade
            if q >= 1 {
                self.crossfadeAt = nil
            } else {
                let out = 1 - CGFloat(PillMotion.easeOut(q / 0.45)), come = CGFloat(PillMotion.easeOut((q - 0.3) / 0.7))
                c = showsControls ? come : out
                m = showsControls ? out : come
            }
        }
        controls.opacity = Float(c)
        message.opacity = Float(m)

        // The check: color/alpha blend, pop, ring.
        if let recolorAt {
            let e = CGFloat(PillMotion.easeOut((t - recolorAt) / PillMotion.recolor))
            fill = fillFrom.mix(fillTo, e)
            glyphAlpha = glyphFrom + (glyphTo - glyphFrom) * e
            if e >= 1 { self.recolorAt = nil }
        } else {
            fill = fillTo; glyphAlpha = glyphTo
        }
        let kick = popAt.map { PillMotion.pop(t - $0) } ?? 0
        if let popAt, t - popAt >= 0.6 { self.popAt = nil }
        finishGlyph.transform = CATransform3DMakeScale(1 + kick, 1 + kick, 1)
        finishDisk.transform = CATransform3DMakeScale(1 + kick * 0.4, 1 + kick * 0.4, 1)
        if let ringAt, let r = PillMotion.ring(t - ringAt) {
            ring.isHidden = false
            ring.borderColor = fillTo.alpha(1).cgColor
            ring.opacity = Float(r.alpha)
            ring.transform = CATransform3DMakeScale(r.scale, r.scale, 1)
        } else {
            ringAt = nil
            ring.isHidden = true
        }
        paintButtons()

        let tint = visualizer.tint
        let capsuleFill = tint.capsule ?? Self.capsuleFill, border = tint.border ?? Self.capsuleBorder
        if capsule.backgroundColor != capsuleFill { capsule.backgroundColor = capsuleFill }
        if capsule.borderColor != border { capsule.borderColor = border }
        if c > 0 { visualizer.update(mode: mode, level: level, time: t) }
    }

    /// Capsule `w` wide, centered in a view of `size`; buttons follow its edges, the voice stays centered.
    private func layoutCapsule(width w: CGFloat, in size: NSSize) {
        let h = Self.height, mid = h / 2
        capsule.bounds = CGRect(x: 0, y: 0, width: w, height: h)
        capsule.position = CGPoint(x: size.width / 2, y: Self.inset + mid)
        // An explicit shadow path: without it the shadow is re-derived from the sublayers every frame.
        capsule.shadowPath = CGPath(roundedRect: capsule.bounds, cornerWidth: mid, cornerHeight: mid, transform: nil)
        for l in [controls, message] { l.frame = capsule.bounds }
        cancelRect = CGRect(x: Self.edge, y: mid - Self.button / 2, width: Self.button, height: Self.button)
        finishRect = CGRect(x: w - Self.edge - Self.button, y: mid - Self.button / 2, width: Self.button, height: Self.button)
        cancelDisk.position = CGPoint(x: cancelRect.midX, y: cancelRect.midY)
        finishDisk.position = CGPoint(x: finishRect.midX, y: finishRect.midY)
        ring.position = finishDisk.position
        cancelGlyph.frame = Self.glyphRect(cancelGlyph, in: cancelRect)
        // bounds + position, not frame: the check carries a scale transform (the pop).
        finishGlyph.bounds = CGRect(origin: .zero, size: Self.glyphRect(finishGlyph, in: finishRect).size)
        finishGlyph.position = CGPoint(x: finishRect.midX, y: finishRect.midY)
        visualizer.layer.position = CGPoint(x: w / 2, y: mid)
        dot.position = CGPoint(x: 14 + 4, y: mid)
        let lineHeight: CGFloat = 16
        text.frame = CGRect(x: 14 + 8 + 8, y: (h - lineHeight) / 2 - 0.5, width: max(0, w - (14 + 8 + 8) - 16), height: lineHeight)
        text.fontSize = 13
    }

    private func paintButtons() {
        let hoverCancel = hover == .cancel || pressed == .cancel
        cancelGlyph.opacity = hoverCancel ? 0.9 : 0.55
        cancelDisk.backgroundColor = CGColor(gray: 1, alpha: hoverCancel ? 0.1 : 0)
        let hoverFinish = finishEnabled && (hover == .finish || pressed == .finish)
        finishDisk.backgroundColor = (hoverFinish ? fill.alpha(min(1, fill.a * 1.6)) : fill).cgColor
        finishGlyph.opacity = Float(glyphAlpha)
    }

    private func restyleButtons() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        paintButtons()
        CATransaction.commit()
    }

    func clearHover() { hover = nil; pressed = nil; restyleButtons() }

    /// The content drawn into a 2x image, panel or not.
    func snapshot() -> NSImage? {
        let size = bounds.size
        guard let layer,
              let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(size.width * 2), pixelsHigh: Int(size.height * 2), bitsPerSample: 8,
                                         samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0),
              let ctx = NSGraphicsContext(bitmapImageRep: rep) else { return nil }
        rep.size = size
        ctx.cgContext.scaleBy(x: 2, y: 2)
        layer.render(in: ctx.cgContext)
        let image = NSImage(size: size)
        image.addRepresentation(rep)
        return image
    }

    // MARK: mouse

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        for area in trackingAreas { removeTrackingArea(area) }
        addTrackingArea(NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .mouseMoved, .activeAlways], owner: self, userInfo: nil))
    }

    private func hit(_ event: NSEvent) -> Hit? {
        guard showsControls else { return nil }
        let p = capsule.convert(convert(event.locationInWindow, from: nil), from: layer)
        if cancelRect.contains(p) { return .cancel }
        if finishRect.contains(p) && finishEnabled { return .finish }
        return nil
    }

    override func mouseMoved(with event: NSEvent) { hover = hit(event); restyleButtons() }
    override func mouseEntered(with event: NSEvent) { hover = hit(event); restyleButtons() }
    override func mouseExited(with event: NSEvent) { hover = nil; restyleButtons() }
    override func mouseDown(with event: NSEvent) { pressed = hit(event); restyleButtons() }
    override func mouseUp(with event: NSEvent) {
        let was = pressed
        pressed = nil
        hover = hit(event)
        restyleButtons()
        if let was, was == hover { onHit(was) }
    }

    // MARK: drawing helpers

    /// An SF Symbol rasterized white at 2x.
    static func glyph(_ name: String, size: CGFloat, weight: NSFont.Weight) -> CGImage? {
        let config = NSImage.SymbolConfiguration(pointSize: size, weight: weight)
        guard let symbol = NSImage(systemSymbolName: name, accessibilityDescription: nil)?.withSymbolConfiguration(config) else { return nil }
        let s = symbol.size
        guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(ceil(s.width * 2)), pixelsHigh: Int(ceil(s.height * 2)), bitsPerSample: 8,
                                         samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0),
              let ctx = NSGraphicsContext(bitmapImageRep: rep) else { return nil }
        rep.size = s
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = ctx
        ctx.cgContext.scaleBy(x: 2, y: 2)
        let rect = NSRect(origin: .zero, size: s)
        symbol.draw(in: rect)
        NSColor.white.set()
        rect.fill(using: .sourceAtop)
        NSGraphicsContext.restoreGraphicsState()
        return rep.cgImage
    }

    private static func glyphRect(_ glyph: CALayer, in button: CGRect) -> CGRect {
        guard let image = glyph.contents as! CGImage? else { return button }
        let w = CGFloat(image.width) / 2, h = CGFloat(image.height) / 2
        return CGRect(x: button.midX - w / 2, y: button.midY - h / 2, width: w, height: h)
    }
}

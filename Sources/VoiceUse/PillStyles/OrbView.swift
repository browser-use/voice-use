import AppKit
import QuartzCore

/// The Orb pill's own motion as pure functions of time, so it can be stepped and tested.
enum OrbMotion {
    /// The sphere, the two satellites (X and check), and how far their centres sit from the orb's at rest
    /// (edge gap 8 pt). The controls span 128 pt; the view adds `PillView.inset` all round for shadow and overshoot.
    static let orb: CGFloat = 56
    static let satellite: CGFloat = 28
    static let offset: CGFloat = 50
    static let controlsWidth: CGFloat = 2 * offset + satellite
    static let lozengeHeight: CGFloat = 36
    static let travelDelay = 0.10
    static let meltDelay = 0.14
    /// Reduce motion: the satellites fade instead of melting back, over this window after `meltDelay`.
    static let meltFade = 0.2

    /// How far out the satellites are after a fresh appearance: 0 = inside the orb, 1 = at rest, a touch of
    /// overshoot on the way (so the glass bridge snaps). Reduce motion: out at once.
    static func travel(_ t: Double, reduce: Bool) -> CGFloat {
        if reduce { return 1 }
        return CGFloat(min(1.08, max(0, PillMotion.spring(t - travelDelay, response: 0.42, damping: 0.72))))
    }

    /// Done: how far the satellites have melted back into the orb, 0...1. Reduce motion: 0 (they fade).
    static func melt(_ t: Double, reduce: Bool) -> CGFloat {
        if reduce || t < meltDelay { return 0 }
        return CGFloat(min(1, max(0, PillMotion.spring(t - meltDelay, response: 0.26, damping: 0.9))))
    }

    /// Siri-like breathing at silence: -1...1 on a 4.2 s period, scaled by `idle` (0 while the voice is heard).
    static func breath(_ t: Double, idle: Double, reduce: Bool) -> CGFloat {
        reduce ? 0 : CGFloat(sin(2 * .pi * t / 4.2) * idle)
    }

    /// The rainbow rim's brightness from the voice: faint at silence, nearly full at a shout.
    static func rim(loud: Double) -> CGFloat { CGFloat(0.35 + 0.65 * min(1, max(0, loud))) }

    /// Where the satellites' centres are for a travel (or 1 - melt) of `out`.
    static func satellites(center: CGPoint, out: CGFloat) -> (cancel: CGPoint, finish: CGPoint) {
        (CGPoint(x: center.x - offset * out, y: center.y), CGPoint(x: center.x + offset * out, y: center.y))
    }

    /// Satellite size while coming out: half size inside the orb, full once out.
    static func satelliteScale(out: CGFloat) -> CGFloat { 0.5 + 0.5 * min(1, max(0, out)) }
}

/// The Orb: a Liquid Glass sphere with the Aurora lights inside, a rainbow caustic on its lower-left rim that
/// brightens with the voice, and the X and the check as small glass satellites that pull out of the sphere
/// (the glass container merges them while they travel) and melt back when done.
///
/// Two drawings, one motion model. On screen (macOS 26+) the sphere and the satellites are real system glass
/// (`NSGlassEffectView`s in an `NSGlassEffectContainerView`); the lights, the dark interior and the button
/// fills sit UNDER the glass (lensed by it), the rim, the glyphs and the text ABOVE it. Off screen (`--demo`,
/// tests) and on older systems the same layers draw a frosted sphere instead: dark interior, inner shadow,
/// specular, hairline rim. Glass never gets a layer transform or an alpha: the entrance/exit pose scales and
/// moves the glass *frames* (only while a transition runs) and fades the whole window.
final class OrbView: NSView, PillSurface {
    var onHit: (PillView.Hit) -> Void = { _ in }
    static let inset = PillView.inset
    static let height = OrbMotion.orb + 2 * inset
    /// System glass wanted (macOS 26+), unless `defaults write com.browser-use.voice-use pillGlass -bool NO` or
    /// `--preview ... frost`: then the orb draws its layer-made frost on screen too (parity shots).
    static var glassAvailable: Bool {
        if forceFrost { return false }
        #if compiler(>=6.2)     // the macOS 26 SDK (Xcode 26); older toolchains have no NSGlassEffectView to link
        if #available(macOS 26.0, *) { return UserDefaults.standard.object(forKey: "pillGlass") == nil || UserDefaults.standard.bool(forKey: "pillGlass") }
        #endif
        return false
    }
    static var forceFrost = false
    var ownsWindowAlpha: Bool { glassHost != nil }

    private(set) var visualizer: any PillVisualizer = PillAurora(shape: .orb)
    private(set) var reduceMotion = false
    private var track = PillPoseTrack()
    var pose: PillMotion.Pose { track.pose }

    // Under the glass (layer-hosting view): shadow disk, interior, haze, the lights, the button fills.
    private let lightsHost = NSView()
    /// Each host's own root (the view's backing layer only attaches them in a window); `under`/`over` carry the pose.
    private let underRoot = CALayer(), overRoot = CALayer()
    private let under = CALayer()
    private let controlsUnder = CALayer(), lozengeUnder = CALayer()
    private let orbDisk = CALayer(), interior = CAGradientLayer(), haze = CAGradientLayer()
    private let cancelUnder = CALayer(), finishUnder = CALayer()
    private let lozengeDisk = CALayer()
    // Above the glass: the rim, the glyphs, the done ring, the message, the frost (fallback only).
    private let overlayHost = NSView()
    private let over = CALayer()
    private let controlsOver = CALayer(), lozengeOver = CALayer()
    private let rimArc = CAGradientLayer(), rimMask = CAShapeLayer(), caustic = CAGradientLayer(), causticMask = CAShapeLayer()
    private let cancelGlyph = CALayer(), finishGlyph = CALayer(), ring = CALayer()
    private let dot = CALayer(), text = CATextLayer()
    private let innerShadow = CAGradientLayer(), specular = CAGradientLayer(), glassRim = CAShapeLayer()
    private let horizon = CAGradientLayer(), horizonMask = CAShapeLayer()
    private let cancelRim = CALayer(), finishRim = CALayer(), lozengeRim = CALayer()
    /// The fallback's glass look (hidden under the real glass).
    private var frost: [CALayer] { [interior, innerShadow, specular, glassRim, horizon, cancelRim, finishRim, lozengeRim] }
    // System glass (on screen, macOS 26+). Typed as NSView so the class compiles for macOS 14.
    private var glassHost: NSView?
    private var orbGlass: NSView?, cancelGlass: NSView?, finishGlass: NSView?, lozengeGlass: NSView?
    private var glassFrames: [CGRect] = []

    private var mode: Pill.Mode = .recording(latched: false)
    private var finishEnabled = true
    private var hover: PillView.Hit?
    private var pressed: PillView.Hit?
    /// The orb's centre in view coordinates, and where the satellites are right now.
    private var center = CGPoint(x: OrbMotion.controlsWidth / 2 + inset, y: height / 2)
    private var cancelCenter = CGPoint.zero, finishCenter = CGPoint.zero
    private var out: CGFloat = 1, melted: CGFloat = 0, travelFrom: CGFloat = 0
    private var shown = PillMotion.Pose.rest
    /// What the last frame wrote, so steady frames write nothing: button fills, glyph fade, kick, breath, sway.
    private var paintedCancel = RGBA(r: 0, g: 0, b: 0, a: 0), paintedFinish = RGBA(r: 0, g: 0, b: 0, a: 0)
    private var glyphFade: CGFloat = 1, lastKick: CGFloat = 0, lastBreath: CGFloat = 0, lastSway = 0.0
    private var ringColor: CGColor?
    private var lastGlassPressed: PillView.Hit?

    // Motion state: (from, to, start time) per property; render(time:) evaluates them.
    private var travelAt: TimeInterval?, doneAt: TimeInterval?
    private var widthFrom = OrbMotion.controlsWidth, widthTo = OrbMotion.controlsWidth, morphAt: TimeInterval?
    private var showsControls = true, crossfadeAt: TimeInterval?
    private var fillFrom = OrbView.restFill, fillTo = OrbView.restFill, fill = OrbView.restFill
    private var glyphFrom: CGFloat = 1, glyphTo: CGFloat = 1, glyphAlpha: CGFloat = 1, recolorAt: TimeInterval?
    private var tintFrom = OrbView.orbFill, tintTo = OrbView.orbFill, tint = OrbView.orbFill
    private var popAt: TimeInterval?, ringAt: TimeInterval?
    private var loud = PillFollower(attack: 0.03, release: 0.25)
    private var heardAt: TimeInterval = 0
    private var lastRim: CGFloat = -1, lastCaustic: CGFloat = -1
    private var paintedTint = RGBA(r: 0, g: 0, b: 0, a: 0)

    private static let restFill = RGBA(r: 1, g: 1, b: 1, a: 0.18)
    private static let orbFill = RGBA(r: 0.05, g: 0.05, b: 0.05, a: 0.92)
    private static let mint = RGBA(r: 0.32, g: 1.0, b: 0.80, a: 1), green = RGBA(r: 0.20, g: 0.90, b: 0.45, a: 1)
    private static let cancelFill = RGBA(r: 0.10, g: 0.10, b: 0.10, a: 0.72), cancelHover = RGBA(r: 0.24, g: 0.24, b: 0.24, a: 0.80)
    /// The caustic's colours over the arc (clear at both ends), parked at the lower-left like the Siri sphere.
    private static let rainbow: [RGBA] = [
        RGBA(r: 1, g: 0.54, b: 0.24, a: 1), RGBA(r: 1, g: 0.88, b: 0.40, a: 1), RGBA(r: 0.49, g: 0.96, b: 0.78, a: 1),
        RGBA(r: 0.35, g: 0.72, b: 1, a: 1), RGBA(r: 0.70, g: 0.53, b: 1, a: 1),
    ]
    private static let arcCenter = 205.0, arcSpan = 0.26
    private static let falloff: [(CGFloat, NSNumber)] = [(1, 0), (0.86, 0.2), (0.58, 0.4), (0.29, 0.6), (0.1, 0.8), (0, 1)]

    init() {
        super.init(frame: NSRect(x: 0, y: 0, width: OrbMotion.controlsWidth + 2 * Self.inset, height: Self.height))
        wantsLayer = true
        layer?.contentsScale = 2
        for host in [lightsHost, overlayHost] {
            host.frame = bounds
            host.autoresizingMask = [.width, .height]
        }
        lightsHost.layer = underRoot
        lightsHost.wantsLayer = true
        overlayHost.layer = overRoot
        overlayHost.wantsLayer = true
        addSubview(lightsHost)
        addSubview(overlayHost)
        underRoot.addSublayer(under)
        overRoot.addSublayer(over)
        for root in [underRoot, overRoot, under, over] { root.contentsScale = 2 }
        under.addSublayer(controlsUnder); under.addSublayer(lozengeUnder)
        over.addSublayer(controlsOver); over.addSublayer(lozengeOver)

        // Under: the sphere's body, then its lights, then the buttons' fills.
        orbDisk.bounds = CGRect(x: 0, y: 0, width: OrbMotion.orb, height: OrbMotion.orb)
        orbDisk.cornerRadius = OrbMotion.orb / 2
        orbDisk.backgroundColor = Self.orbFill.cgColor
        orbDisk.shadowColor = CGColor(gray: 0, alpha: 1)
        orbDisk.shadowOpacity = 0.45
        orbDisk.shadowRadius = 12
        orbDisk.shadowOffset = CGSize(width: 0, height: -4)
        orbDisk.shadowPath = CGPath(ellipseIn: orbDisk.bounds, transform: nil)
        controlsUnder.addSublayer(orbDisk)
        interior.type = .radial
        interior.startPoint = CGPoint(x: 0.5, y: 0.58)
        interior.endPoint = CGPoint(x: 1.0, y: 1.08)
        interior.colors = [CGColor(gray: 0.17, alpha: 1), CGColor(gray: 0.09, alpha: 1), CGColor(gray: 0.04, alpha: 1)]
        interior.locations = [0, 0.55, 1]
        interior.bounds = orbDisk.bounds
        interior.cornerRadius = OrbMotion.orb / 2
        interior.masksToBounds = true
        controlsUnder.addSublayer(interior)
        haze.type = .radial
        haze.startPoint = CGPoint(x: 0.5, y: 0.5)
        haze.endPoint = CGPoint(x: 1, y: 1)
        haze.colors = Self.falloff.map { CGColor(gray: 1, alpha: $0.0) }
        haze.locations = Self.falloff.map(\.1)
        haze.bounds = orbDisk.bounds
        haze.opacity = 0.05
        controlsUnder.addSublayer(haze)
        for disk in [cancelUnder, finishUnder] {
            disk.bounds = CGRect(x: 0, y: 0, width: OrbMotion.satellite, height: OrbMotion.satellite)
            disk.cornerRadius = OrbMotion.satellite / 2
            controlsUnder.addSublayer(disk)
        }
        cancelUnder.backgroundColor = Self.cancelFill.cgColor
        lozengeDisk.backgroundColor = CGColor(gray: 0.09, alpha: 0.94)
        lozengeDisk.cornerRadius = OrbMotion.lozengeHeight / 2
        lozengeUnder.addSublayer(lozengeDisk)

        // Over: the rainbow rim (a conic gradient seen through a ring), the glyphs, the done ring, the message.
        for (grad, mask, width) in [(rimArc, rimMask, 1.5), (caustic, causticMask, 6.0)] as [(CAGradientLayer, CAShapeLayer, CGFloat)] {
            grad.type = .conic
            grad.startPoint = CGPoint(x: 0.5, y: 0.5)
            grad.endPoint = Self.direction(degrees: Self.arcCenter + 180)
            grad.bounds = orbDisk.bounds
            mask.fillColor = nil
            mask.strokeColor = CGColor(gray: 1, alpha: 1)
            mask.lineWidth = width
            mask.frame = orbDisk.bounds
            let inset = width == 1.5 ? 0.75 : 4.0
            mask.path = CGPath(ellipseIn: orbDisk.bounds.insetBy(dx: inset, dy: inset), transform: nil)
            grad.mask = mask
            controlsOver.addSublayer(grad)
        }
        let span = Self.arcSpan
        var stops: [NSNumber] = [0, NSNumber(value: 0.5 - span / 2)]
        for i in 0..<Self.rainbow.count { stops.append(NSNumber(value: 0.5 - span / 2 + span * (Double(i) + 1) / Double(Self.rainbow.count + 1))) }
        stops += [NSNumber(value: 0.5 + span / 2), 1]
        let clear = RGBA(r: 1, g: 1, b: 1, a: 0)
        let arc = [clear, clear] + Self.rainbow + [clear, clear]
        rimArc.colors = arc.map(\.cgColor)
        rimArc.locations = stops
        caustic.colors = arc.map { $0.alpha($0.a * 0.55).cgColor }
        caustic.locations = stops
        cancelGlyph.contents = PillView.glyph("xmark", size: 10, weight: .semibold)
        finishGlyph.contents = PillView.glyph("checkmark", size: 10, weight: .bold)
        for glyph in [cancelGlyph, finishGlyph] {
            glyph.contentsScale = 2
            glyph.contentsGravity = .resizeAspect
            if let image = glyph.contents as! CGImage? { glyph.bounds = CGRect(x: 0, y: 0, width: CGFloat(image.width) / 2, height: CGFloat(image.height) / 2) }
            controlsOver.addSublayer(glyph)
        }
        ring.bounds = CGRect(x: 0, y: 0, width: OrbMotion.satellite, height: OrbMotion.satellite)
        ring.cornerRadius = OrbMotion.satellite / 2
        ring.borderWidth = 1.5
        ring.isHidden = true
        controlsOver.addSublayer(ring)
        dot.bounds = CGRect(x: 0, y: 0, width: 8, height: 8)
        dot.cornerRadius = 4
        lozengeOver.addSublayer(dot)
        text.contentsScale = 2
        text.truncationMode = .end
        text.isWrapped = false
        text.alignmentMode = .left
        lozengeOver.addSublayer(text)

        // Frost: what makes the fallback read as glass. Hidden when the real glass is up.
        innerShadow.type = .radial
        innerShadow.startPoint = CGPoint(x: 0.5, y: 0.5)
        innerShadow.endPoint = CGPoint(x: 1, y: 1)
        innerShadow.colors = [CGColor(gray: 0, alpha: 0), CGColor(gray: 0, alpha: 0), CGColor(gray: 0, alpha: 0.45), CGColor(gray: 0, alpha: 0.7)]
        innerShadow.locations = [0, 0.78, 0.93, 1]
        innerShadow.bounds = orbDisk.bounds
        innerShadow.cornerRadius = OrbMotion.orb / 2
        innerShadow.masksToBounds = true
        controlsOver.addSublayer(innerShadow)
        specular.type = .radial
        specular.startPoint = CGPoint(x: 0.5, y: 0.5)
        specular.endPoint = CGPoint(x: 1, y: 1)
        specular.colors = [CGColor(gray: 1, alpha: 0.42), CGColor(gray: 1, alpha: 0.14), CGColor(gray: 1, alpha: 0)]
        specular.locations = [0, 0.45, 1]
        specular.bounds = CGRect(x: 0, y: 0, width: 30, height: 13)
        controlsOver.addSublayer(specular)
        glassRim.fillColor = nil
        glassRim.strokeColor = CGColor(gray: 1, alpha: 0.22)
        glassRim.lineWidth = 1
        glassRim.frame = orbDisk.bounds
        glassRim.path = CGPath(ellipseIn: orbDisk.bounds.insetBy(dx: 0.5, dy: 0.5), transform: nil)
        controlsOver.addSublayer(glassRim)
        horizon.type = .conic
        horizon.startPoint = CGPoint(x: 0.5, y: 0.5)
        horizon.endPoint = Self.direction(degrees: 245 + 180)
        horizon.bounds = orbDisk.bounds
        let h = 110.0 / 360
        horizon.colors = [CGColor(gray: 1, alpha: 0), CGColor(gray: 1, alpha: 0), CGColor(gray: 1, alpha: 0.4), CGColor(gray: 1, alpha: 0), CGColor(gray: 1, alpha: 0)]
        horizon.locations = [0, NSNumber(value: 0.5 - h / 2), 0.5, NSNumber(value: 0.5 + h / 2), 1]
        horizonMask.fillColor = nil
        horizonMask.strokeColor = CGColor(gray: 1, alpha: 1)
        horizonMask.lineWidth = 2
        horizonMask.frame = orbDisk.bounds
        horizonMask.path = CGPath(ellipseIn: orbDisk.bounds.insetBy(dx: 1, dy: 1), transform: nil)
        horizon.mask = horizonMask
        controlsOver.addSublayer(horizon)
        for rim in [cancelRim, finishRim] {
            rim.bounds = CGRect(x: 0, y: 0, width: OrbMotion.satellite, height: OrbMotion.satellite)
            rim.cornerRadius = OrbMotion.satellite / 2
            rim.borderWidth = 1
            rim.borderColor = CGColor(gray: 1, alpha: 0.18)
            controlsOver.addSublayer(rim)
        }
        lozengeRim.borderWidth = 1
        lozengeRim.borderColor = CGColor(gray: 1, alpha: 0.08)
        lozengeRim.cornerRadius = OrbMotion.lozengeHeight / 2
        lozengeOver.addSublayer(lozengeRim)

        setVisualizer(visualizer, reduceMotion: false)
        apply(.recording(latched: false), at: 0, animated: false)
        render(time: 0, level: 0)
    }

    required init?(coder: NSCoder) { nil }

    /// The glass exists only in a window on macOS 26+: made when the view lands in one.
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard window != nil, glassHost == nil, Self.glassAvailable else { return }
        #if compiler(>=6.2)
        if #available(macOS 26.0, *) { makeGlass() }
        #endif
    }

    #if compiler(>=6.2)
    @available(macOS 26.0, *)
    private func makeGlass() {
        let container = NSGlassEffectContainerView(frame: bounds)
        container.autoresizingMask = [.width, .height]
        container.spacing = 6
        let stage = NSView(frame: bounds)
        stage.autoresizingMask = [.width, .height]
        container.contentView = stage
        // All three identical (clear, untinted, not interactive: our fills and glyphs are the feedback), so the
        // container keeps merging them while they travel.
        func glass(_ size: CGFloat) -> NSGlassEffectView {
            let g = NSGlassEffectView(frame: CGRect(x: 0, y: 0, width: size, height: size))
            g.cornerRadius = size / 2
            g.style = .clear
            g.tintColor = nil
            return g
        }
        let orb = glass(OrbMotion.orb)
        let cancel = glass(OrbMotion.satellite)
        let finish = glass(OrbMotion.satellite)
        for g in [orb, cancel, finish] { stage.addSubview(g) }
        // The message lozenge: its own glass, outside the container (it never merges with anything).
        let lozenge = NSGlassEffectView(frame: CGRect(x: 0, y: 0, width: 100, height: OrbMotion.lozengeHeight))
        lozenge.cornerRadius = OrbMotion.lozengeHeight / 2
        lozenge.style = .clear
        lozenge.isHidden = true
        addSubview(container, positioned: .above, relativeTo: lightsHost)
        addSubview(lozenge, positioned: .above, relativeTo: container)
        glassHost = container
        orbGlass = orb; cancelGlass = cancel; finishGlass = finish; lozengeGlass = lozenge
        glassFrames = []
        for l in frost { l.isHidden = true }
        // Everything the glass replaces is redrawn for it at once.
        shown = PillMotion.Pose(scale: -1, alpha: -1, rise: 0)
        restyleButtons()
    }
    #endif

    /// Puts `v` inside the sphere (replacing the current one).
    func setVisualizer(_ v: any PillVisualizer, reduceMotion: Bool) {
        if v !== visualizer { visualizer.layer.removeFromSuperlayer() }
        visualizer = v
        self.reduceMotion = reduceMotion
        v.reduceMotion(reduceMotion)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        v.layer.bounds = CGRect(x: 0, y: 0, width: OrbMotion.orb, height: OrbMotion.orb)
        v.layer.position = center
        controlsUnder.insertSublayer(v.layer, above: haze)
        v.layout(in: v.layer.bounds)
        CATransaction.commit()
    }

    /// A fresh appearance starts the clock over: the satellites inside the orb, nothing heard yet, the followers
    /// and the "last written" caches cleared (the view itself lives on across appearances).
    func enter(at t: TimeInterval, fresh: Bool) {
        track.enter(at: t, fresh: fresh, reduce: reduceMotion)
        guard fresh else { return }
        travelAt = t; travelFrom = 0; out = 0; doneAt = nil; melted = 0
        heardAt = t
        loud = PillFollower(attack: 0.03, release: 0.25)
        lastRim = -1; lastCaustic = -1; lastSway = 0; lastBreath = 0; lastKick = 0
        glassFrames = []
    }

    func exit(at t: TimeInterval) { track.exit(at: t) }

    func exitFinished(at t: TimeInterval) -> Bool { track.exitFinished(at: t) }

    /// Sets the targets for `mode`; `animated` morphs from what is shown at `t`, otherwise it snaps.
    func apply(_ mode: Pill.Mode, at t: TimeInterval, animated: Bool) {
        let old = self.mode
        self.mode = mode
        var buttons = true
        var fill = Self.restFill, glyph: CGFloat = 1, orb = Self.orbFill
        switch mode {
        case .recording(let latched):
            finishEnabled = true
            if latched { fill = Self.mint.alpha(0.30); orb = Self.orbFill.mix(Self.mint.alpha(0.92), 0.12) }
        case .transcribing:
            finishEnabled = false
            fill = RGBA(r: 1, g: 1, b: 1, a: 0.08)
            glyph = 0.35
            if hover == .finish { hover = nil }
            if pressed == .finish { pressed = nil }
        case .done:
            finishEnabled = false
            fill = Self.green.alpha(0.9)
            orb = Self.orbFill.mix(Self.green.alpha(0.92), 0.35)
            hover = nil; pressed = nil
        case .message(let string, let color):
            buttons = false
            finishEnabled = false
            fill = fillTo; glyph = glyphTo; orb = tintTo
            hover = nil; pressed = nil
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            dot.backgroundColor = color.cgColor
            text.string = NSAttributedString(string: string, attributes: [
                .font: NSFont.systemFont(ofSize: 13, weight: .medium),
                .foregroundColor: NSColor(white: 1, alpha: 0.92),
            ])
            CATransaction.commit()
        }
        let width: CGFloat
        if buttons {
            width = OrbMotion.controlsWidth
        } else {
            let measured = (text.string as? NSAttributedString)?.size().width ?? 0
            width = max(100, min(420, (14 + 8 + 8 + measured + 16).rounded(.up)))
        }
        if animated {
            if width != widthTo { widthFrom = currentWidth; morphAt = reduceMotion ? nil : t }
            if buttons != showsControls { crossfadeAt = t }
            fillFrom = self.fill; glyphFrom = glyphAlpha; tintFrom = tint; recolorAt = t
            let latchedNow = old == .recording(latched: false) && mode == .recording(latched: true)
            let doneNow = old != .done && mode == .done
            if !reduceMotion && (latchedNow || doneNow) { popAt = t }
            if !reduceMotion && doneNow { ringAt = t }
            if doneNow { doneAt = t }
            // Back from done (a new dictation while the last one leaves): the satellites come out again, from
            // wherever the melt had them.
            if old == .done, mode != .done { doneAt = nil; travelFrom = min(out, 1 - melted); melted = 0; travelAt = t }
        } else {
            widthFrom = width; morphAt = nil; crossfadeAt = nil; recolorAt = nil; popAt = nil; ringAt = nil
            doneAt = mode == .done ? t : nil
            if mode != .done { melted = 0 }
        }
        widthTo = width
        showsControls = buttons
        fillTo = fill; glyphTo = glyph; tintTo = orb
    }

    private var currentWidth: CGFloat { showsControls ? OrbMotion.controlsWidth : lozengeDisk.bounds.width }

    /// Draws the frame at `t` (seconds since the pill appeared).
    func render(time t: TimeInterval, level: Float) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }

        // The whole surface: entrance/exit pose. Glass fades with the window, layers with their opacity.
        let p = track.pose(at: t, reduce: reduceMotion)
        let poseChanged = p != shown
        if poseChanged {
            shown = p
            let alpha = Float(p.alpha)
            if glassHost != nil {
                if let window, window.alphaValue != p.alpha { window.alphaValue = p.alpha }
                under.opacity = 1; over.opacity = 1
            } else {
                under.opacity = alpha; over.opacity = alpha
            }
            let transform = CATransform3DScale(CATransform3DMakeTranslation(0, p.rise, 0), p.scale, p.scale, 1)
            under.transform = transform
            over.transform = transform
        }

        // Width: the controls (128) or the message lozenge, a spring between, inside a frame as wide as the wider.
        var w = widthTo, frameWidth = widthTo
        if let morphAt {
            if t - morphAt < PillMotion.morphSettle {
                w = widthFrom + (widthTo - widthFrom) * CGFloat(PillMotion.spring(t - morphAt, response: 0.3, damping: 0.86))
                frameWidth = max(widthFrom, widthTo)
            } else {
                self.morphAt = nil
            }
        }
        let size = NSSize(width: frameWidth + 2 * Self.inset, height: Self.height)
        if frame.size != size || under.bounds.size != size {
            frame = NSRect(origin: .zero, size: size)
            for root in [under, over] {
                root.bounds = CGRect(origin: .zero, size: size)
                root.position = CGPoint(x: size.width / 2, y: size.height / 2)
            }
            center = CGPoint(x: size.width / 2, y: size.height / 2)
            layoutOrb()
            glassFrames = []
        }
        if !showsControls || morphAt != nil { layoutLozenge(width: w) }

        // The satellites: out of the orb after a fresh appearance, back into it when done.
        if let travelAt {
            out = travelFrom + (1 - travelFrom) * OrbMotion.travel(t - travelAt, reduce: reduceMotion)
            // Settled (within 1 % after the overshoot): snap, so the spring's tail stops moving the glass.
            if t - travelAt > 1.2 || (t - travelAt > 0.6 && abs(out - 1) < 0.01) { self.travelAt = nil; out = 1 }
        }
        var fade: CGFloat = 1
        if let doneAt {
            melted = OrbMotion.melt(t - doneAt, reduce: reduceMotion)
            if reduceMotion { fade = 1 - CGFloat(PillMotion.easeOut((t - doneAt - OrbMotion.meltDelay) / OrbMotion.meltFade)) }
        }
        let outNow = min(out, 1 - melted)
        let sat = OrbMotion.satellites(center: center, out: outNow)
        cancelCenter = sat.cancel; finishCenter = sat.finish
        let satScale = OrbMotion.satelliteScale(out: outNow) * (1 - 0.5 * melted)
        glyphFade = min(1, max(0, (travelAt.map { CGFloat(PillMotion.easeOut((t - $0 - 0.2) / 0.2)) } ?? 1))) * (1 - min(1, melted * 2.5)) * fade
        let kick = popAt.map { PillMotion.pop(t - $0) } ?? 0
        if let popAt, t - popAt >= 0.6 { self.popAt = nil }
        let cancelScale = satScale * (pressed == .cancel ? 0.94 : 1)
        let finishScale = satScale * (pressed == .finish ? 0.94 : 1) * (1 + kick * 0.4)
        for (disk, rim, glyph, c, s) in [(cancelUnder, cancelRim, cancelGlyph, sat.cancel, cancelScale), (finishUnder, finishRim, finishGlyph, sat.finish, finishScale)] {
            disk.position = c
            rim.position = c
            glyph.position = c
            disk.transform = CATransform3DMakeScale(s, s, 1)
            rim.transform = disk.transform
            rim.opacity = Float(fade * (1 - melted))
            disk.opacity = Float(fade)
        }
        ring.position = sat.finish
        // Reduce motion: the satellites fade instead of melting; glass takes no alpha, so it goes when they are gone.
        let satellitesGone = fade < 0.5
        if cancelGlass?.isHidden != satellitesGone { cancelGlass?.isHidden = satellitesGone; finishGlass?.isHidden = satellitesGone }

        // Crossfade controls <-> message: the old side fades out quickly, the new one comes in under it.
        var c: CGFloat = showsControls ? 1 : 0, m: CGFloat = 1 - c
        if let crossfadeAt {
            let q = (t - crossfadeAt) / PillMotion.crossfade
            if q >= 1 {
                self.crossfadeAt = nil
            } else {
                let o = 1 - CGFloat(PillMotion.easeOut(q / 0.45)), come = CGFloat(PillMotion.easeOut((q - 0.3) / 0.7))
                c = showsControls ? come : o
                m = showsControls ? o : come
            }
        }
        controlsUnder.opacity = Float(c); controlsOver.opacity = Float(c)
        lozengeUnder.opacity = Float(m); lozengeOver.opacity = Float(m)
        // The glass swaps sides once, where the fading side drops under the coming one (never both, never neither).
        let lozengeUp = m > c
        if glassHost?.isHidden != lozengeUp { glassHost?.isHidden = lozengeUp }
        if lozengeGlass?.isHidden != !lozengeUp { lozengeGlass?.isHidden = !lozengeUp }

        // The check: colour/alpha blend, pop, ring; the orb's tint (mint when hands-free, green when done).
        if let recolorAt {
            let e = CGFloat(PillMotion.easeOut((t - recolorAt) / PillMotion.recolor))
            fill = fillFrom.mix(fillTo, e)
            glyphAlpha = glyphFrom + (glyphTo - glyphFrom) * e
            tint = tintFrom.mix(tintTo, e)
            if e >= 1 { self.recolorAt = nil }
        } else {
            fill = fillTo; glyphAlpha = glyphTo; tint = tintTo
        }
        if tint != paintedTint { paintedTint = tint; orbDisk.backgroundColor = tint.cgColor }
        if kick != lastKick { lastKick = kick; finishGlyph.transform = CATransform3DMakeScale(1 + kick, 1 + kick, 1) }
        if let ringAt, let r = PillMotion.ring(t - ringAt) {
            if ring.isHidden { ring.isHidden = false; ringColor = fillTo.alpha(1).cgColor; ring.borderColor = ringColor }
            ring.opacity = Float(r.alpha)
            ring.transform = CATransform3DMakeScale(r.scale, r.scale, 1)
        } else if !ring.isHidden {
            ringAt = nil
            ring.isHidden = true
        }
        paintButtons()

        // The voice: how loud, how long since anything was heard; breathing at silence; the rim.
        let speaking: Bool
        if case .recording = mode { speaking = true } else { speaking = false }
        let heard = speaking ? Double(PillAurora.shape(level)) : 0
        if heard > 0.04 { heardAt = t }
        let l = Double(loud.follow(Float(heard), time: t))
        let idle = speaking ? pillSmoothstep(1.5, 3.5, t - heardAt) : 0
        let b = OrbMotion.breath(t, idle: idle, reduce: reduceMotion)
        if b != lastBreath {
            lastBreath = b
            let breathe = 1 + 0.04 * b
            visualizer.layer.transform = CATransform3DMakeScale(breathe, breathe, 1)
            haze.opacity = Float(0.05 + 0.04 * b)
        }
        let working = mode == .transcribing || mode == .done
        let rimA = (working ? 0.45 : OrbMotion.rim(loud: l)) + 0.06 * b + (mode == .done ? 0.3 : 0)
        let causticA = working ? 0.25 : 0.15 + 0.6 * CGFloat(l)
        if rimA != lastRim { lastRim = rimA; rimArc.opacity = Float(rimA) }
        if causticA != lastCaustic { lastCaustic = causticA; caustic.opacity = Float(causticA) }
        // The caustic sways 10 degrees either way over 7 s: a rotation (composited), not a gradient rewrite.
        let sway = reduceMotion || c == 0 ? 0 : 10 * sin(2 * .pi * t / 7)
        if abs(sway - lastSway) > 0.1 {
            lastSway = sway
            let turn = CATransform3DMakeRotation(sway * .pi / 180, 0, 0, 1)
            rimArc.transform = turn
            caustic.transform = turn
        }

        if c > 0 { visualizer.update(mode: mode, level: level, time: t) }
        // Glass frames: only while something that moves them is running (at rest the frames never change).
        let glassMoving = poseChanged || travelAt != nil || doneAt != nil || morphAt != nil || crossfadeAt != nil || popAt != nil || pressed != lastGlassPressed || glassFrames.isEmpty
        if glassHost != nil, glassMoving {
            lastGlassPressed = pressed
            layoutGlass(pose: p, cancelScale: cancelScale, finishScale: finishScale, lozengeWidth: w)
        }
    }

    /// Everything that hangs off the orb's centre.
    private func layoutOrb() {
        for l in [orbDisk, interior, haze, rimArc, caustic, innerShadow, glassRim, horizon] { l.position = center }
        visualizer.layer.position = center
        specular.position = CGPoint(x: center.x - 4.5, y: center.y + 16.8)
    }

    private func layoutLozenge(width w: CGFloat) {
        let h = OrbMotion.lozengeHeight
        let rect = CGRect(x: center.x - w / 2, y: center.y - h / 2, width: w, height: h)
        lozengeDisk.frame = rect
        lozengeRim.frame = rect
        dot.position = CGPoint(x: rect.minX + 14 + 4, y: center.y)
        let lineHeight: CGFloat = 16
        text.frame = CGRect(x: rect.minX + 14 + 8 + 8, y: center.y - lineHeight / 2 - 0.5, width: max(0, w - (14 + 8 + 8) - 16), height: lineHeight)
        text.fontSize = 13
    }

    /// The glass frames follow the layers under them: the pose (scale about the centre, rise) and the satellites'
    /// own position and scale; written only when they change.
    private func layoutGlass(pose p: PillMotion.Pose, cancelScale: CGFloat, finishScale: CGFloat, lozengeWidth: CGFloat) {
        guard let orbGlass, let cancelGlass, let finishGlass, let lozengeGlass else { return }
        func square(_ d: CGFloat, at c: CGPoint) -> CGRect {
            let s = d * p.scale
            let x = center.x + (c.x - center.x) * p.scale, y = center.y + (c.y - center.y) * p.scale + p.rise
            return CGRect(x: x - s / 2, y: y - s / 2, width: s, height: s)
        }
        var frames = [square(OrbMotion.orb, at: center),
                      square(OrbMotion.satellite * cancelScale, at: cancelCenter),
                      square(OrbMotion.satellite * finishScale, at: finishCenter)]
        let lw = lozengeWidth * p.scale, lh = OrbMotion.lozengeHeight * p.scale
        frames.append(CGRect(x: center.x - lw / 2, y: center.y + p.rise - lh / 2, width: lw, height: lh))
        guard frames != glassFrames else { return }
        glassFrames = frames
        for (view, f) in zip([orbGlass, cancelGlass, finishGlass, lozengeGlass], frames) where view.frame != f { view.frame = f }
    }

    private func paintButtons() {
        let hoverCancel = hover == .cancel || pressed == .cancel
        let cancelAlpha = Float((hoverCancel ? 0.92 : 0.55) * glyphFade)
        if cancelGlyph.opacity != cancelAlpha { cancelGlyph.opacity = cancelAlpha }
        let cancelColor = hoverCancel ? Self.cancelHover : Self.cancelFill
        if cancelColor != paintedCancel { paintedCancel = cancelColor; cancelUnder.backgroundColor = cancelColor.cgColor }
        let hoverFinish = finishEnabled && (hover == .finish || pressed == .finish)
        let finishColor = hoverFinish ? fill.alpha(min(1, fill.a * 1.6)) : fill
        if finishColor != paintedFinish { paintedFinish = finishColor; finishUnder.backgroundColor = finishColor.cgColor }
        let finishAlpha = Float(glyphAlpha * glyphFade)
        if finishGlyph.opacity != finishAlpha { finishGlyph.opacity = finishAlpha }
    }

    private func restyleButtons() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        paintButtons()
        CATransaction.commit()
    }

    func clearHover() { hover = nil; pressed = nil; restyleButtons() }

    /// The content drawn into a 2x image, panel or not (off screen: the frosted sphere; the glass, if any, is not
    /// in it).
    func snapshot() -> NSImage? {
        let size = bounds.size
        guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(size.width * 2), pixelsHigh: Int(size.height * 2), bitsPerSample: 8,
                                         samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0),
              let ctx = NSGraphicsContext(bitmapImageRep: rep) else { return nil }
        rep.size = size
        ctx.cgContext.scaleBy(x: 2, y: 2)
        underRoot.render(in: ctx.cgContext)
        overRoot.render(in: ctx.cgContext)
        let image = NSImage(size: size)
        image.addRepresentation(rep)
        return image
    }

    // MARK: mouse

    /// Every event in our bounds is ours: the glass views (and whatever they host) never see the mouse.
    override func hitTest(_ point: NSPoint) -> NSView? { super.hitTest(point) == nil ? nil : self }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        for area in trackingAreas { removeTrackingArea(area) }
        addTrackingArea(NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .mouseMoved, .activeAlways], owner: self, userInfo: nil))
    }

    /// Which button is under `p` (view coordinates): the satellites once they are out, a 16 pt radius each.
    func hit(at p: CGPoint) -> PillView.Hit? {
        guard showsControls, out >= 0.6, melted == 0, doneAt == nil else { return nil }
        if hypot(p.x - cancelCenter.x, p.y - cancelCenter.y) <= 16 { return .cancel }
        if finishEnabled, hypot(p.x - finishCenter.x, p.y - finishCenter.y) <= 16 { return .finish }
        return nil
    }

    private func hit(_ event: NSEvent) -> PillView.Hit? { hit(at: convert(event.locationInWindow, from: nil)) }

    /// For tests: where the satellites are and how visible their fills are.
    var satelliteCenters: (cancel: CGPoint, finish: CGPoint) { (cancelCenter, finishCenter) }
    var satelliteOpacity: Float { cancelUnder.opacity }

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

    /// A conic gradient's direction (unit-square end point) for an angle in degrees, y up.
    static func direction(degrees: Double) -> CGPoint {
        let a = degrees * .pi / 180
        return CGPoint(x: 0.5 + 0.5 * cos(a), y: 0.5 + 0.5 * sin(a))
    }
}

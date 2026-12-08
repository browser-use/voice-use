import AppKit
import QuartzCore

/// Aurora: soft colored light living inside the capsule. Three lights (radial gradients, no filters) drift slowly
/// at silence. With the voice the middle light swells first and the outer two answer each syllable's onset a beat
/// later, so a word blooms from the middle outward; a thin bright filament marks exactly when the mic hears speech.
/// Hands-free washes the palette cool from the check leftward. Transcribing turns the lights into a spinning ring
/// with a comet running round the rim. Done flies the lights into the check, which flashes green.
///
/// Everything stays inside the capsule (a rounded clip). Cost per frame: 3 lights + core + filament (position,
/// scale, opacity: fixed bounds, no redraw) and the rim gradient's direction; colors are rewritten only while a
/// palette change is blending, the comet's 8 short strokes only while transcribing.
final class PillAurora: PillVisualizer {
    static let displayName = "Aurora"
    /// Where the lights live: the 172 x 40 capsule between the buttons, or the 56 pt sphere of the Orb pill
    /// (a circular clip, tighter travel, no rim of its own: the orb draws the rim).
    enum Shape { case capsule, orb }
    let shape: Shape
    var surface: PillSurfaceKind { shape == .orb ? .orb : .capsule }
    let layer = CALayer()

    private let clip = CALayer()
    /// Left, middle, right.
    private let lights: [CAGradientLayer] = (0..<3).map { _ in CAGradientLayer() }
    private let core = CAGradientLayer()
    private let filament = CAGradientLayer()
    /// Hands-free: a mint light that sweeps once from the check to the left.
    private let wake = CAGradientLayer()
    private let cometHead = CAGradientLayer()
    private let rim = CALayer(), rimMask = CAShapeLayer(), rimGlow = CAGradientLayer()
    private let comet: [CAShapeLayer] = (0..<8).map { _ in CAShapeLayer() }

    private var slow = PillFollower(attack: 0.06, release: 0.3)
    private var quick = PillFollower(attack: 0.015, release: 0.08)
    private var springs = [PillSpring](repeating: PillSpring(), count: 3)
    private var last: TimeInterval?
    private var drift: [Double] = [0, 0, 0], breath = 0.0, spin = 0.0, orbit = 0.0, lap = 0.0
    /// 0 = free lights (recording), 1 = gathered into the ring (transcribing / done).
    private var gather = 0.0
    private var lastMode: Pill.Mode?, modeAt: TimeInterval = 0, latchAt: TimeInterval?
    private var heardAt: TimeInterval = 0
    private var colors: [RGBA] = Palette.held, painted: [RGBA] = []
    private var reduce = false
    private var mid = CGPoint(x: 49, y: 20), checkX: CGFloat = 115
    private var capsule = CGRect(x: -37, y: 0, width: 172, height: 40)

    /// Lights are ellipses, wider than tall: a band of light. Smaller in the orb.
    private var lightSize: CGSize { shape == .orb ? CGSize(width: 60, height: 40) : CGSize(width: 84, height: 54) }
    private static let coreSize: CGFloat = 32
    private var isOrb: Bool { shape == .orb }
    /// Gaussian falloff (sigma ~0.38 of the radius): soft like a blur, but just a gradient.
    private static let falloff: [(CGFloat, NSNumber)] = [(1, 0), (0.86, 0.2), (0.58, 0.4), (0.29, 0.6), (0.1, 0.8), (0, 1)]
    private static let white = RGBA(r: 1, g: 1, b: 1, a: 1)
    /// How much of the rim the comet's tail covers.
    private static let tail = 0.16

    private enum Palette {
        static let pink = RGBA(r: 0.98, g: 0.36, b: 0.66, a: 1), violet = RGBA(r: 0.58, g: 0.4, b: 1.0, a: 1)
        static let azure = RGBA(r: 0.18, g: 0.6, b: 1.0, a: 1)
        static let indigo = RGBA(r: 0.38, g: 0.44, b: 1.0, a: 1), mint = RGBA(r: 0.32, g: 1.0, b: 0.8, a: 1)
        static let green = RGBA(r: 0.2, g: 0.9, b: 0.45, a: 1), lime = RGBA(r: 0.5, g: 1.0, b: 0.55, a: 1)
        // Light order: left, middle, right. The rim uses the same three.
        static let held = [pink, violet, azure]
        static let latched = [indigo, azure, mint]
        // Neighbours of both the held and the hands-free colors, so the change into the ring never passes through grey.
        static let working = [violet, azure, mint]
        static let done = [green, lime, green]
    }

    convenience init() { self.init(shape: .capsule) }

    init(shape: Shape) {
        self.shape = shape
        clip.masksToBounds = true
        layer.addSublayer(clip)
        for light in lights + [core, wake, cometHead] {
            light.type = .radial
            light.startPoint = CGPoint(x: 0.5, y: 0.5)
            light.endPoint = CGPoint(x: 1, y: 1)
            light.locations = Self.falloff.map(\.1)
            clip.addSublayer(light)
        }
        for light in lights { light.bounds = CGRect(origin: .zero, size: lightSize) }
        core.bounds = CGRect(x: 0, y: 0, width: Self.coreSize, height: Self.coreSize)
        core.opacity = 0
        wake.bounds = CGRect(x: 0, y: 0, width: 60, height: 46)
        wake.colors = Self.falloff.map { Palette.mint.alpha($0.0).cgColor }
        wake.isHidden = true
        cometHead.bounds = CGRect(x: 0, y: 0, width: 12, height: 12)
        cometHead.colors = Self.falloff.map { Self.white.alpha(0.6 * $0.0).cgColor }
        cometHead.isHidden = true

        filament.startPoint = CGPoint(x: 0, y: 0.5)
        filament.endPoint = CGPoint(x: 1, y: 0.5)
        filament.bounds = CGRect(x: 0, y: 0, width: 64, height: 1.5)
        filament.cornerRadius = 0.75
        filament.opacity = 0
        clip.addSublayer(filament)

        rimGlow.type = .conic
        rimGlow.startPoint = CGPoint(x: 0.5, y: 0.5)
        rim.addSublayer(rimGlow)
        for seg in comet {
            seg.fillColor = nil
            seg.lineWidth = 1.5
            seg.isHidden = true
            rim.addSublayer(seg)
        }
        rimMask.fillColor = nil
        rimMask.strokeColor = CGColor(gray: 1, alpha: 1)
        rimMask.lineWidth = 1.25
        rim.mask = rimMask
        layer.addSublayer(rim)
    }

    func layout(in bounds: CGRect) {
        mid = CGPoint(x: bounds.midX, y: bounds.midY)
        if isOrb {
            // The sphere: a circular clip, the lights land in the middle when done, the rim is the orb's.
            checkX = mid.x
            capsule = bounds
            clip.bounds = bounds
            clip.position = mid
            clip.cornerRadius = bounds.width / 2
            rim.isHidden = true
            return
        }
        checkX = bounds.maxX + PillView.gap + PillView.button / 2
        capsule = CGRect(x: bounds.midX - width / 2, y: bounds.midY - PillView.height / 2, width: width, height: PillView.height)
        // The clip's bounds are the capsule in our coordinates, so the lights inside keep our coordinates.
        clip.bounds = capsule
        clip.position = CGPoint(x: capsule.midX, y: capsule.midY)
        clip.cornerRadius = capsule.height / 2
        rim.frame = capsule
        rimGlow.frame = rim.bounds
        rimMask.frame = rim.bounds
        rimMask.path = Self.loop(rim.bounds.insetBy(dx: 0.625, dy: 0.625), times: 1)
        let twice = Self.loop(rim.bounds.insetBy(dx: 0.75, dy: 0.75), times: 2)
        for seg in comet { seg.frame = rim.bounds; seg.path = twice }
    }

    func reduceMotion(_ on: Bool) { reduce = on }

    func update(mode: Pill.Mode, level: Float, time: TimeInterval) {
        let dt = min(0.1, max(0, time - (last ?? time)))
        last = time
        if mode != lastMode {
            if mode == .recording(latched: true), lastMode == .recording(latched: false) { latchAt = time }
            lastMode = mode
            modeAt = time
        }
        let since = time - modeAt
        let speaking: Bool
        let target: [RGBA]
        switch mode {
        case .recording(let latched): speaking = true; target = latched ? Palette.latched : Palette.held
        case .transcribing: speaking = false; target = Palette.working
        case .done: speaking = false; target = Palette.done
        case .message: return
        }

        // The voice. The middle light follows its body and rings a little; the outer lights answer onsets
        // (the quick level running ahead of the slow one) on slower, firmer springs: a syllable blooms outward.
        let heard = speaking ? Self.shape(level) : 0
        if heard > 0.04 { heardAt = time }
        let s = Double(slow.follow(heard, time: time)), q = Double(quick.follow(heard, time: time))
        let onset = max(0, min(1, (q - s) * 1.8))
        let goals = [0.6 * s + 0.95 * onset, max(s, 0.85 * q), 0.6 * s + 0.8 * onset]
        for i in springs.indices {
            springs[i].step(to: Float(goals[i]), dt: dt, response: i == 1 ? 0.16 : 0.24, damping: reduce ? 1 : (i == 1 ? 0.55 : 0.8))
        }
        let v = springs.map { Double(max(0, min(1.15, $0.x))) }
        let loud = min(1, v.reduce(0, +) / 3)
        // A long pause: everything slows and dims a little, so the pill goes nearly still while the user types.
        let idle = speaking ? pillSmoothstep(1.5, 3.5, time - heardAt) : 0

        // Palette: blend toward the mode's colors (fast into green). Going hands-free washes in from the check:
        // the right light turns first, the left last. Gradients are rewritten only while a color moves.
        let k = CGFloat(1 - exp(-dt / (mode == .done ? 0.06 : 0.14)))
        let wait = [0.16, 0.08, 0.0]
        for i in colors.indices {
            if let latchAt, !reduce, mode == .recording(latched: true), time - latchAt < wait[i] { continue }
            colors[i] = colors[i].mix(target[i], k)
        }
        if painted.isEmpty || zip(colors, painted).contains(where: { abs($0.r - $1.r) + abs($0.g - $1.g) + abs($0.b - $1.b) > 0.004 }) {
            painted = colors
            paint()
        }

        // Clocks (phases accumulate, so a speed change never jumps).
        let still = reduce ? 0.0 : 1.0
        let pace = 1 - 0.55 * idle
        for i in drift.indices { drift[i] += dt * still * pace * (0.5 + 1.6 * v[i]) * [1.0, 1.37, 0.81][i] }
        breath += dt * pace * still
        spin += dt * still * (mode == .transcribing ? 0.9 : 0.05 + 0.22 * loud)
        orbit += dt * still * 2 * .pi * 0.8
        gather += ((speaking ? 0 : 1) - gather) * (1 - exp(-dt / 0.07))
        let g = CGFloat(gather)

        // Done: the lights fly into the check (right one first), the core flashes there as they land, then a
        // green afterglow sits behind the check until the pill leaves.
        let doneT = mode == .done ? since : -1
        let land = doneT < 0 ? 0 : (doneT < 0.12 ? doneT / 0.12 : exp(-(doneT - 0.12) / 0.2))
        let fold: (Int) -> CGFloat = { i in
            doneT < 0 || self.reduce ? 0 : CGFloat(PillMotion.spring(doneT - [0.06, 0.03, 0][i], response: 0.26, damping: 0.86))
        }
        let fadeInPlace = doneT < 0 || !reduce ? 1 : 1 - PillMotion.easeOut(doneT / 0.25)

        for (i, light) in lights.enumerated() {
            let lane = CGFloat(i - 1)
            let phase = drift[i] + Double(i) * 2.1
            // Free: a dim band at silence; with the voice the lights swell, spread, brighten and wander faster.
            let spread = isOrb ? (reduce ? 10 : 7 + 9 * CGFloat(v[i])) : (reduce ? 18 : 12 + 17 * CGFloat(v[i]))
            let wander = still * (isOrb ? 2.5 + 3 * v[i] : 3.5 + 5 * v[i])
            var x = mid.x + lane * spread + CGFloat(wander * sin(phase))
            let bob = isOrb ? 1 + 1.6 * v[i] : 1.2 + 2.2 * v[i]
            var y = mid.y + CGFloat(still * bob * sin(phase * 1.31 + Double(i)))
            let b = 0.09 * (1 - min(1, v[i])) * sin(breath * [1.1, 0.83, 1.37][i] + Double(i) * 1.9)
            var scale = (0.52 + 0.55 * CGFloat(v[i]) + (i == 1 ? 0.06 : 0)) * (1 + CGFloat(b) * 0.6)
            var a = (0.3 + 0.5 * v[i] + b) * (1 - 0.2 * idle)
            // Gathered: three lights on a ring seen edge-on, spinning (the back one smaller and dimmer).
            let angle = orbit + Double(i) * 2 * .pi / 3
            let depth = reduce ? 0 : CGFloat(sin(angle))
            let ox = mid.x + (reduce ? lane * (isOrb ? 11 : 16) : (isOrb ? 14 : 20) * CGFloat(cos(angle)))
            let oy = mid.y - (isOrb ? 7 : 4) * depth
            let pulse = reduce && mode == .transcribing ? 0.22 * sin(since * 2 * .pi * 0.9 + Double(i)) : 0
            x += (ox - x) * g
            y += (oy - y) * g
            scale += (0.5 + 0.12 * depth - scale) * g
            a += (0.62 + 0.2 * Double(depth) + pulse - a) * gather
            // The hand-off into the ring dips through dark instead of smearing the colors together.
            a *= 1 - 0.6 * sin(.pi * gather)
            let f = fold(i)
            x += (checkX - x) * f
            y += (mid.y - y) * f
            scale += (0.34 - scale) * f
            a *= (1 - 0.7 * Double(f)) * fadeInPlace
            light.position = CGPoint(x: x, y: y)
            light.transform = CATransform3DMakeScale(scale, scale, 1)
            light.opacity = Float(a)
        }

        // The core: white heat on loud syllables; a soft hub while working; the flash and afterglow at the check.
        var coreAlpha = 0.45 * pow(q, 1.8)
        var coreD = 14 + 20 * CGFloat(q)
        coreAlpha += (0.26 - coreAlpha) * gather
        coreD += (32 - coreD) * g
        var corePos = CGPoint(x: mid.x + CGFloat(still * 3 * sin(drift[1] * 0.7)), y: mid.y)
        if doneT >= 0 {
            // The landing spot sits just left of the check, so the afterglow haloes it instead of hiding under it.
            let f = reduce ? 0 : fold(2)
            corePos.x += (checkX - (isOrb ? 0 : 6) - corePos.x) * f
            coreAlpha = max(coreAlpha * (1 - Double(f)), 0.9 * land, 0.4 * exp(-doneT / 0.9)) * fadeInPlace
            coreD = (isOrb ? 28 : 36) + 14 * CGFloat(land) + 10 * CGFloat(min(1, doneT / 0.3))
        }
        core.position = corePos
        core.transform = CATransform3DMakeScale(coreD / Self.coreSize, coreD / Self.coreSize, 1)
        core.opacity = Float(coreAlpha)

        // The filament: a crisp line that lights up only while the mic hears speech (pauses read as pauses).
        let voiced = speaking ? min(1, q * 1.6) : 0
        filament.position = CGPoint(x: mid.x, y: mid.y)
        filament.transform = CATransform3DMakeScale((isOrb ? 0.25 : 0.35) + (isOrb ? 0.5 : 0.75) * CGFloat(voiced), 1, 1)
        filament.opacity = Float((0.04 + 0.55 * voiced) * (1 - gather))

        // Hands-free: a mint light sweeps once from the check to the left edge (reduce motion: the colors only).
        let wakeP = latchAt.map { (time - $0) / 0.5 } ?? 1
        wake.isHidden = reduce || wakeP >= 1 || !speaking
        if !wake.isHidden {
            let wakeFrom = isOrb ? capsule.maxX : checkX
            wake.position = CGPoint(x: wakeFrom + (capsule.minX + 14 - wakeFrom) * CGFloat(PillMotion.easeOut(wakeP)), y: mid.y)
            wake.opacity = Float(0.55 * min(1, wakeP / 0.08) * pow(1 - wakeP, 1.4))
        }

        // The rim: a faint colored hairline that wakes with the voice; a comet while working; green when done.
        // (The orb draws its own rim: nothing to do there.)
        if isOrb { return }
        let working = mode == .transcribing ? min(1, since / 0.25) : 0
        rimGlow.endPoint = Self.direction(spin * 0.4, in: capsule.size)
        let breathe = reduce ? working * 0.25 * (1 + sin(since * 2 * .pi * 0.9)) : 0
        let bloom = speaking ? max(0, 1 - wakeP) : 0
        let held = doneT >= 0 ? 0.35 : 0
        rimGlow.opacity = Float((0.18 + 0.45 * loud) * (1 - 0.6 * working) * (1 - 0.25 * idle) + breathe + 0.5 * bloom + 0.7 * land + held)

        // The comet: strokes along the rim path itself, so it runs at an even speed on the straights and the ends.
        let showComet = working > 0 && !reduce
        if showComet { lap += dt * 0.85 }
        let u = lap.truncatingRemainder(dividingBy: 1) + 1      // on the second lap of the doubled path
        for (j, seg) in comet.enumerated() {
            seg.isHidden = !showComet
            guard showComet else { continue }
            let n = Double(comet.count)
            seg.strokeEnd = CGFloat((u - Self.tail * Double(j) / n) / 2)
            seg.strokeStart = CGFloat((u - Self.tail * Double(j + 1) / n) / 2)
            seg.opacity = Float(working * pow(1 - Double(j) / n, 1.6))
        }
        cometHead.isHidden = !showComet
        if showComet {
            let p = Self.perimeterPoint(u - 1, in: capsule.size)
            cometHead.position = CGPoint(x: capsule.minX + p.x, y: capsule.minY + p.y)
            cometHead.opacity = Float(working * 0.5)
        }
    }

    private func paint() {
        for (light, c) in zip(lights, colors) { light.colors = Self.falloff.map { c.alpha($0.0).cgColor } }
        rimGlow.colors = [colors[0], colors[1], colors[2], colors[0]].map(\.cgColor)
        let warm = colors[1].mix(Self.white, 0.65)
        core.colors = Self.falloff.map { warm.alpha($0.0).cgColor }
        filament.colors = [colors[0].alpha(0), Self.white.alpha(0.95), colors[2].alpha(0)].map(\.cgColor)
        for (j, seg) in comet.enumerated() { seg.strokeColor = Self.white.mix(colors[1], CGFloat(j) / CGFloat(comet.count - 1)).cgColor }
    }

    /// Mic level -> 0...1: gated below room noise; real speech (0.2-0.6) spans most of the range, so soft and loud
    /// read differently.
    static func shape(_ level: Float) -> Float {
        let v = max(0, min(1, (level - 0.08) / 0.5))
        return pow(v, 1.2)
    }

    /// The capsule outline in `rect`, starting at the middle of the right end and going counterclockwise (y up),
    /// `times` laps: the comet strokes a window of the second lap so its tail can wrap past the start.
    static func loop(_ rect: CGRect, times: Int) -> CGPath {
        let r = rect.height / 2
        let path = CGMutablePath()
        path.move(to: CGPoint(x: rect.maxX, y: rect.midY))
        for _ in 0..<times {
            path.addArc(center: CGPoint(x: rect.maxX - r, y: rect.midY), radius: r, startAngle: 0, endAngle: .pi / 2, clockwise: false)
            path.addLine(to: CGPoint(x: rect.minX + r, y: rect.maxY))
            path.addArc(center: CGPoint(x: rect.minX + r, y: rect.midY), radius: r, startAngle: .pi / 2, endAngle: 3 * .pi / 2, clockwise: false)
            path.addLine(to: CGPoint(x: rect.maxX - r, y: rect.minY))
            path.addArc(center: CGPoint(x: rect.maxX - r, y: rect.midY), radius: r, startAngle: 3 * .pi / 2, endAngle: 2 * .pi, clockwise: false)
        }
        return path
    }

    /// The point `turns` of the way round a capsule of `size` (origin bottom-left), by arc length, on the same
    /// route as `loop`.
    static func perimeterPoint(_ turns: Double, in size: CGSize) -> CGPoint {
        let r = size.height / 2, straight = size.width - 2 * r
        let perimeter = 2 * straight + 2 * .pi * r
        var s = CGFloat(turns.truncatingRemainder(dividingBy: 1))
        if s < 0 { s += 1 }
        s *= perimeter
        let half = CGFloat.pi * r / 2
        let cx = size.width / 2, cy = size.height / 2
        func arc(_ center: CGFloat, _ a: CGFloat) -> CGPoint { CGPoint(x: center + r * cos(a), y: cy + r * sin(a)) }
        if s < half { return arc(cx + straight / 2, s / r) }
        if s < half + straight { return CGPoint(x: cx + straight / 2 - (s - half), y: cy + r) }
        if s < 3 * half + straight { return arc(cx - straight / 2, .pi / 2 + (s - half - straight) / r) }
        if s < 3 * half + 2 * straight { return CGPoint(x: cx - straight / 2 + (s - 3 * half - straight), y: cy - r) }
        return arc(cx + straight / 2, 3 * .pi / 2 + (s - 3 * half - 2 * straight) / r)
    }

    /// A conic gradient's start direction (in the layer's unit square) toward the point `turns` round the rim.
    static func direction(_ turns: Double, in size: CGSize) -> CGPoint {
        let p = perimeterPoint(turns, in: size)
        let ux = (p.x - size.width / 2) / size.width, uy = (p.y - size.height / 2) / size.height
        let n = max(1e-6, hypot(ux, uy))
        return CGPoint(x: 0.5 + 0.5 * ux / n, y: 0.5 + 0.5 * uy / n)
    }
}

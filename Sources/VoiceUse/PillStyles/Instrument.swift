import AppKit
import QuartzCore

/// "Instrument": a mirrored spectrum of thin capsule bars. One level comes in; eight fake frequency bands come out
/// (low bands in the middle follow the voice's body, high bands at the edges answer its onsets), each band a spring,
/// and the outline is always a hill. Silence: dots breathing in a slow ripple. Hands-free: the halves part for a
/// green dot (inside the same width). Transcribing: a bright pulse sweeps the dots. Done: the dots stream into the
/// check.
final class PillInstrument: PillVisualizer {
    static let displayName = "Instrument"
    let layer = CALayer()

    // Geometry (pt).
    static let bands = 8
    static let barWidth: CGFloat = 2.5
    static let pitch: CGFloat = 5
    static let maxHeight: CGFloat = 22
    /// Extra space the halves open for the hands-free dot; the outer bars stay put, the rest close up.
    static let latchGap: CGFloat = 7

    private var bars: [CALayer] = []
    private let lockDot = CALayer()
    private var mid = CGPoint.zero
    private var checkX: CGFloat = 0

    private var reduce = false
    private var last: TimeInterval?
    private var body = PillFollower(attack: 0.05, release: 0.22)
    private var fast = PillFollower(attack: 0.01, release: 0.05)
    private var activity = PillFollower(attack: 0.08, release: 0.6)
    private var springs = [PillSpring](repeating: PillSpring(), count: bands)
    private var latch = PillSpring(), wave = PillSpring()
    private var mode: Pill.Mode?
    private var modeAt: TimeInterval = 0

    init() {
        let n = Self.bands * 2
        for _ in 0..<n {
            let bar = CALayer()
            bar.backgroundColor = CGColor(gray: 1, alpha: 1)
            bar.cornerRadius = Self.barWidth / 2
            layer.addSublayer(bar)
            bars.append(bar)
        }
        lockDot.backgroundColor = NSColor.systemGreen.cgColor
        lockDot.bounds = CGRect(x: 0, y: 0, width: 5, height: 5)
        lockDot.cornerRadius = 2.5
        lockDot.opacity = 0
        layer.addSublayer(lockDot)
    }

    func layout(in bounds: CGRect) {
        mid = CGPoint(x: bounds.midX, y: bounds.midY)
        // The check's center, right of our frame: the gap and half a button away.
        checkX = bounds.maxX + PillView.gap + PillView.button / 2
        lockDot.position = mid
    }

    func reduceMotion(_ on: Bool) { reduce = on }

    func update(mode: Pill.Mode, level: Float, time: TimeInterval) {
        let dt = min(0.25, max(0, time - (last ?? time)))
        last = time
        if mode != self.mode { self.mode = mode; modeAt = time }
        let since = time - modeAt

        let speaking = { if case .recording = mode { return true } else { return false } }()
        let latched = mode == .recording(latched: true)
        // The meter: silence ~0, speech 0.2...0.6. Map speech onto 0...1 with headroom.
        let input = speaking ? pow(Self.clamp((level - 0.04) / 0.42), 0.85) : 0
        let slow = body.follow(input, time: time)
        let quick = fast.follow(input, time: time)
        let onset = Self.clamp((quick - slow) * 1.6)
        // The body jumps with the first syllable (the quick level), so the hill shape is there from frame one.
        let body = max(slow, 0.8 * quick)
        let active = activity.follow(input > 0.08 ? 1 : 0, time: time)

        // Band targets (height above the dot, 0...1).
        var targets = [Float](repeating: 0, count: Self.bands)
        for b in 0..<Self.bands {
            let f = Float(b) / Float(Self.bands - 1)            // 0 = low (center) ... 1 = high (edge)
            let tilt = 1 - 0.62 * f                             // speech has most energy low
            // Formant shimmer: incommensurate per-band wobble so bands never move in lockstep.
            let wobble = 0.72 + 0.28 * Float(sin(time * (5.3 + 2.9 * Double(b)) + Double(b) * 1.7) * sin(time * (2.1 + 0.7 * Double(b)) + Double(b)))
            let voiced = body * tilt * wobble
            // Onsets (consonants) splash the high bands, unevenly.
            let hiss = onset * (0.08 + 0.42 * f) * (0.45 + 0.55 * Float(abs(sin(time * 19.7 + Double(b) * 2.4))))
            // Keep the outline a hill: no band towers over the body of the voice, even on a hard onset.
            targets[b] = Self.clamp(min(voiced * (1 - 0.35 * f) + hiss, body * (1 - 0.5 * f)))
        }

        // Springs: the middle leads and rings a little, the edges follow a beat later, so every onset blooms
        // outward from the center. Reduce motion: no overshoot.
        for b in 0..<Self.bands {
            let f = Double(b) / Double(Self.bands - 1)
            springs[b].step(to: targets[b], dt: dt, response: 0.1 + 0.05 * f, damping: reduce ? 1 : 0.5 + 0.2 * f)
        }
        latch.step(to: latched ? 1 : 0, dt: dt, response: reduce ? 0.2 : 0.32, damping: reduce ? 1 : 0.62)
        let working = mode == .transcribing
        wave.step(to: working ? 1 : 0, dt: dt, response: 0.35, damping: 1)

        // Entrance: the dots settle out from the middle (a little), lighting up center-out.
        let unfold = reduce ? 1 : 0.86 + 0.14 * CGFloat(PillMotion.spring(time, response: 0.42, damping: 0.82))
        let fold: (Int) -> CGFloat = { i in   // done: 0 = in place, 1 = in the check
            guard mode == .done else { return 0 }
            if self.reduce { return 0 }
            return CGFloat(PillMotion.spring(since - Double(2 * Self.bands - 1 - i) * 0.008, response: 0.24, damping: 0.86))
        }
        let doneFade: CGFloat = mode == .done && reduce ? CGFloat(1 - PillMotion.easeOut(since / 0.2)) : 1

        // Reduce motion: the halves jump apart (no slide) and the dot only fades in.
        let gap = Self.latchGap * (reduce ? (latched ? 1 : 0) : CGFloat(latch.x))
        let n = Self.bands * 2
        for i in 0..<n {
            let b = i < Self.bands ? Self.bands - 1 - i : i - Self.bands   // mirrored: band 0 in the middle
            let side: CGFloat = i < Self.bands ? -1 : 1

            // Silence: a slow ripple out from the middle (2.8 s), fading out as the voice comes in.
            let breath = reduce ? 0 : (0.5 + 0.5 * sin(2 * .pi * (time / 2.8) - Double(b) * 0.6))
            let calm = CGFloat(1 - active) * CGFloat(speaking ? 1 : 1 - wave.x)
            // Transcribing: a bright crest sweeping left to right, 1.2 s per pass.
            var pulse: CGFloat = 0
            if wave.x > 0.001 {
                if reduce {
                    pulse = CGFloat(0.5 + 0.5 * sin(2 * .pi * since / 1.4)) * 0.6
                } else {
                    // A crest always on screen: a sharpened sine, a bit less than one period across.
                    let pos = Double(i) / Double(n - 1)
                    pulse = CGFloat(pow(0.5 + 0.5 * sin(2 * .pi * (since / 1.2 - pos * 0.8)), 4))
                }
                pulse *= CGFloat(min(1, max(0, wave.x)))
            }

            let dot = Self.barWidth
            let lift = CGFloat(max(0, springs[b].x)) * (Self.maxHeight - dot)
            let h = dot + lift + CGFloat(breath) * 1.2 * calm + (reduce ? 0 : pulse * 5.5)
            let alpha = 0.3 + 0.22 * CGFloat(breath) * calm + 0.6 * min(1, lift / 12) + 0.6 * pulse

            // Hands-free: the inner bars slide out by half the gap, the outer ones stay, so the width never changes.
            let outer = Self.pitch / 2 + CGFloat(Self.bands - 1) * Self.pitch
            let inner = Self.pitch / 2 + gap / 2
            let rest = side * (inner + CGFloat(b) * (outer - inner) / CGFloat(Self.bands - 1))
            let x0 = mid.x + rest * unfold
            let k = fold(i)
            let x = x0 + (checkX - x0) * k
            let s = 1 - 0.6 * k

            let bar = bars[i]
            bar.bounds = CGRect(x: 0, y: 0, width: Self.barWidth, height: max(dot, h * (1 - k) + dot * k))
            bar.position = CGPoint(x: x, y: mid.y)
            bar.transform = k > 0 ? CATransform3DMakeScale(s, s, 1) : CATransform3DIdentity
            let reveal = reduce ? 1 : CGFloat(PillMotion.easeOut((time - 0.025 * Double(b)) / 0.2))
            bar.opacity = Float(min(0.96, alpha) * (1 - k * k) * doneFade * reveal)
        }

        let l = CGFloat(min(1.2, max(0, latch.x)))
        lockDot.opacity = Float(min(1, l) * doneFade * (mode == .done ? 0 : 1))
        let size = reduce ? 1 : max(0.01, l)
        lockDot.transform = CATransform3DMakeScale(size, size, 1)
    }

    static func clamp(_ v: Float) -> Float { v.isNaN ? 0 : min(1, max(0, v)) }
}

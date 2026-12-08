import AppKit
import QuartzCore

/// "Waveform": a living voice timeline. Each moment of your voice is born as a bar at the right edge and flows left,
/// so the pill shows the last ~2 s, fading into the past. The tape only runs while you speak: a pause longer than
/// 0.3 s lets it glide to a stop, and silence is a still line of dots with a faint slow swell. Hands-free tints new
/// bars mint (the color boundary scrolls in from the right) and blooms the "now" edge once. Transcribing stops the
/// tape, turns it white and dim, and a shimmer reads across what was said; done folds the trail into the check.
///
/// Cost: ~24 small solid layers + one static gradient; a frame moves/resizes them (no drawing).
final class PillWaveform: PillVisualizer {
    static let displayName = "Waveform"
    let layer = CALayer()

    // Geometry (pt). One bar per 1/9 s of voice; the tape runs `speed` pt/s, ~0.7 pt per 60 Hz frame.
    static let barWidth: CGFloat = 2.2
    static let pitch: CGFloat = 4.8
    static var speed: CGFloat { pitch * 9 }
    /// Below this level the mic hears the room, not a voice: the tape stops and the dots stay dots.
    static let gate: Float = 0.1
    static let minHeight: CGFloat = 3
    static let maxHeight: CGFloat = 24
    /// Right margin of the newest bar, and how far the trail fades out on the left.
    static let headInset: CGFloat = 4
    static let fadeLength: CGFloat = 34

    private struct Sample { var value: Float; var latched: Bool; var born: CGFloat }

    private var bounds = CGRect.zero
    private var bars: [CALayer] = []
    private var colors: [CGColor?] = []
    private var samples: [Sample] = []
    private let glow = CAGradientLayer()
    private var voice = PillFollower(attack: 0.025, release: 0.09)
    private var scroll: CGFloat = 0, nextBirth: CGFloat = 0
    private var running: CGFloat = 0
    private var heardAt: TimeInterval = -1
    private var swell = 0.0
    private var last: TimeInterval?
    private var latched = false
    private var latchedAt: TimeInterval?
    private var stopAt: TimeInterval?, doneAt: TimeInterval?
    private var reduce = false

    static let white = CGColor(gray: 1, alpha: 1)
    /// As bright as the white bars at the same opacity.
    static let mint = CGColor(srgbRed: 0.7, green: 1, blue: 0.82, alpha: 1)
    /// Mint -> white in 8 steps: a stopped tape fades to neutral, so "working" never looks like "hands-free".
    static let fading: [CGColor] = (0...8).map { i in
        let k = CGFloat(i) / 8
        return CGColor(srgbRed: 0.7 + 0.3 * k, green: 1, blue: 0.82 + 0.18 * k, alpha: 1)
    }

    init() {
        glow.type = .radial
        glow.startPoint = CGPoint(x: 0.5, y: 0.5)
        glow.endPoint = CGPoint(x: 1, y: 1)
        glow.locations = [0, 0.45, 1]
        glow.colors = [Self.mint.copy(alpha: 0.22)!, Self.mint.copy(alpha: 0.08)!, Self.mint.copy(alpha: 0)!]
        glow.opacity = 0
        layer.addSublayer(glow)
    }

    func reduceMotion(_ on: Bool) { reduce = on }

    func layout(in bounds: CGRect) {
        self.bounds = bounds
        let count = Int((bounds.width / Self.pitch).rounded(.up)) + 2
        for bar in bars { bar.removeFromSuperlayer() }
        bars = (0..<count).map { _ in
            let bar = CALayer()
            bar.cornerRadius = Self.barWidth / 2
            bar.bounds = CGRect(x: 0, y: 0, width: Self.barWidth, height: Self.minHeight)
            bar.backgroundColor = Self.white
            layer.addSublayer(bar)
            return bar
        }
        colors = Array(repeating: Self.white, count: count)
        // The tape is already running when the pill appears: a full trail of silence.
        samples = (0..<count).reversed().map { Sample(value: 0, latched: false, born: -CGFloat($0) * Self.pitch) }
        nextBirth = Self.pitch
        glow.bounds = CGRect(x: 0, y: 0, width: 52, height: 34)
        glow.position = CGPoint(x: bounds.maxX - Self.headInset - 4, y: bounds.midY)
    }

    func update(mode: Pill.Mode, level: Float, time t: TimeInterval) {
        let dt = CGFloat(max(0, t - (last ?? t)))
        last = t
        var recording = false
        switch mode {
        case .recording(let l):
            recording = true
            stopAt = nil; doneAt = nil
            if l && !latched { latchedAt = t }
            latched = l
        case .transcribing:
            if stopAt == nil { stopAt = t }
        case .done:
            if stopAt == nil { stopAt = t }
            if doneAt == nil { doneAt = t }
        case .message:
            return
        }
        let live = voice.follow(recording ? level : 0, time: t)
        if recording && level > Self.gate { heardAt = t }

        // The tape: full speed while the voice is on, glides to a stop (~0.3 s) after a pause or when it ends.
        let talking = recording && heardAt >= 0 && t - heardAt < 0.3
        running += ((talking ? 1 : 0) - running) * (1 - exp(-dt / 0.12))
        // The silent swell slows further in a long pause, so an idle pill is nearly still.
        let idle = recording ? pillSmoothstep(1.5, 3.5, heardAt < 0 ? t : t - heardAt) : 0
        swell += Double(dt) * 0.3 * (1 - 0.6 * idle)
        if !reduce { scroll += Self.speed * running * dt }
        while scroll >= nextBirth {
            samples.append(Sample(value: 0, latched: latched, born: nextBirth))
            nextBirth += Self.pitch
            if samples.count > bars.count { samples.removeFirst(samples.count - bars.count) }
        }
        if talking, var head = samples.last {
            head.value = max(head.value, live)
            head.latched = latched
            samples[samples.count - 1] = head
        }

        if reduce { drawStill(mode: mode, live: live, time: t); return }

        let right = bounds.maxX - Self.headInset
        let stop = stopAt.map { CGFloat(PillMotion.easeOut((t - $0) / 0.35)) } ?? 0
        let breath = swell
        let target = CGPoint(x: bounds.maxX + PillView.gap + PillView.button / 2, y: bounds.midY)
        for (i, bar) in bars.enumerated() {
            let k = samples.count - bars.count + i
            guard k >= 0 else { bar.isHidden = true; continue }
            let s = samples[k]
            var x = right - (scroll - s.born)
            // A little per-bar grain so a held vowel reads as a voice, not a block.
            let v = Self.shape(s.value) * Self.grain(s.born)
            // Silence breathes: a slow, low swell travelling along the line, never identical dots.
            let swell = 0.5 + 0.5 * sin(2 * .pi * (Double(x) / 70 + breath))
            var h = Self.minHeight + (Self.maxHeight - Self.minHeight) * v + CGFloat(swell) * 1.2 * (1 - v)
            var a = 0.34 + 0.66 * v + CGFloat(swell) * 0.12 * (1 - v)
            a *= Self.smoothstep(bounds.minX, bounds.minX + Self.fadeLength, x)
            a *= Self.smoothstep(right + 3, right - 1, x)
            // Appear: the line lights up from the "now" edge back into the past (~0.3 s).
            let front = right + 4 - (bounds.width + 30) * CGFloat(PillMotion.easeOut(t / 0.32))
            a *= Self.smoothstep(0, 22, x - front)

            if let stopAt {
                // Transcribing: the trail settles to half height and dims; a shimmer reads across it, left to right.
                h = h + (Self.minHeight + (h - Self.minHeight) * 0.45 - h) * stop
                a *= 1 - 0.45 * stop
                let phase = ((t - stopAt - 0.12) / 1.05).truncatingRemainder(dividingBy: 1)
                let center = bounds.minX - 18 + (bounds.width + 36) * CGFloat(max(0, phase))
                let quit = doneAt.map { 1 - min(1, (t - $0) / 0.1) } ?? 1
                let band = t - stopAt > 0.12 ? exp(-pow((x - center) / 11, 2)) * quit : 0
                h += 6 * band * stop
                a = max(a, 0.92 * band * stop * Self.smoothstep(bounds.minX, bounds.minX + 12, x))
            }
            var y = bounds.midY
            if let doneAt {
                // Done: the trail folds into the check like a closing fan, nearest bars first, landing just as the
                // pill starts to leave (so the capsule never sits empty).
                let lag = 0.12 * Double((right - x) / max(1, bounds.width))
                let p = CGFloat(Self.easeInOut((t - doneAt - lag) / 0.28))
                x += (target.x - x) * p
                y += (target.y - y) * p
                h += (2 - h) * p
                a *= 1 - Self.smoothstep(0.6, 1, p)
            }
            bar.isHidden = a < 0.005
            if bar.isHidden { continue }
            bar.position = CGPoint(x: x, y: y)
            bar.bounds = CGRect(x: 0, y: 0, width: Self.barWidth, height: h)
            bar.opacity = Float(a)
            setColor(i, s.latched ? Self.fading[Int((stop * 8).rounded())] : Self.white)
        }

        // Going hands-free blooms the "now" edge mint once, even in silence.
        let bloom = latchedAt.map { CGFloat(max(0, 1 - (t - $0) / 0.6)) } ?? 0
        glow.opacity = Float(bloom * bloom * (1 - stop))
    }

    /// Reduce Motion: bars stand still; the level, color and opacity do the talking.
    private func drawStill(mode: Pill.Mode, live: Float, time t: TimeInterval) {
        let n = min(bars.count, 17)
        let span = CGFloat(n - 1) * Self.pitch
        let x0 = bounds.midX - span / 2
        let v = Self.shape(live)
        let fadeOut = doneAt.map { 1 - CGFloat(PillMotion.easeOut((t - $0) / 0.2)) } ?? 1
        let pulse = stopAt.map { 0.55 + 0.25 * CGFloat(sin((t - $0) * 2 * .pi * 0.9)) }
        let breath = 0.5 + 0.5 * CGFloat(sin(t * 2 * .pi * 0.3))
        for (i, bar) in bars.enumerated() {
            guard i < n else { bar.isHidden = true; continue }
            let u = Double(i) / Double(n - 1)
            let window = CGFloat(0.5 - 0.5 * cos(2 * .pi * u))
            let grain = CGFloat(0.65 + 0.35 * abs(sin(Double(i) * 2.3)))
            let h = Self.minHeight + (Self.maxHeight - Self.minHeight) * v * (0.25 + 0.75 * window) * grain
            let a = pulse ?? (0.38 + 0.62 * v + 0.12 * breath * (1 - v))
            bar.isHidden = false
            bar.position = CGPoint(x: x0 + CGFloat(i) * Self.pitch, y: bounds.midY)
            bar.bounds = CGRect(x: 0, y: 0, width: Self.barWidth, height: h)
            bar.opacity = Float(a * fadeOut)
            setColor(i, latched && stopAt == nil ? Self.mint : Self.white)
        }
        glow.opacity = 0
    }

    private func setColor(_ i: Int, _ c: CGColor) {
        if colors[i] !== c { colors[i] = c; bars[i].backgroundColor = c }
    }

    /// Mic level -> 0...1 visual size: gated below the room noise, speech (0.2-0.6) fills most of the range.
    static func shape(_ level: Float) -> CGFloat {
        let v = CGFloat(min(1, max(0, (level - 0.08) / 0.54)))
        return pow(v, 1.25)
    }

    /// Deterministic 0.74...1 per bar.
    static func grain(_ born: CGFloat) -> CGFloat {
        let n = Double((born / pitch).rounded())
        let f = sin(n * 12.9898 + 4.1) * 43758.5453
        return CGFloat(0.74 + 0.26 * (f - f.rounded(.down)))
    }

    static func smoothstep(_ a: CGFloat, _ b: CGFloat, _ x: CGFloat) -> CGFloat {
        let u = min(1, max(0, (x - a) / (b - a)))
        return u * u * (3 - 2 * u)
    }

    static func easeInOut(_ p: Double) -> Double {
        let q = min(1, max(0, p))
        return q < 0.5 ? 4 * q * q * q : 1 - pow(-2 * q + 2, 3) / 2
    }
}

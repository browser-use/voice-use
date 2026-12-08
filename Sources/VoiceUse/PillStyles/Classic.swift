import AppKit
import QuartzCore

/// The original look: 12 white bars over a smoothed level (taller in the middle, a little jitter), a sine wave
/// travelling right to left while transcribing, settling flat when done.
final class PillClassic: PillVisualizer {
    static let displayName = "Classic"
    let layer = CALayer()
    private let bars: [CALayer] = (0..<PillBars.count).map { _ in CALayer() }
    private var meter = PillBars()
    private var last: TimeInterval?
    private var waveStart: TimeInterval?

    init() {
        for bar in bars {
            bar.backgroundColor = CGColor(gray: 1, alpha: 1)
            bar.cornerRadius = PillBars.width / 2
            bar.bounds = CGRect(x: 0, y: 0, width: PillBars.width, height: PillBars.minHeight)
            layer.addSublayer(bar)
        }
    }

    func layout(in bounds: CGRect) {
        let x0 = bounds.midX - PillBars.span / 2 + PillBars.width / 2
        for (i, bar) in bars.enumerated() {
            bar.position = CGPoint(x: x0 + CGFloat(i) * (PillBars.width + PillBars.gap), y: bounds.midY)
        }
    }

    func update(mode: Pill.Mode, level: Float, time: TimeInterval) {
        let dt = max(0, time - (last ?? time))
        last = time
        let heights: [CGFloat]
        if mode == .transcribing {
            let start = waveStart ?? time
            waveStart = start
            heights = PillBars.wave(at: time - start)
        } else {
            waveStart = nil
            meter.tick(mode == .done ? 0 : level, dt: dt)
            // Jitter re-rolls 30 times a second, as when it ticked once per level().
            heights = PillBars.heights(level: meter.smoothed, frame: Int(time * 30))
        }
        for (bar, h) in zip(bars, heights) {
            bar.bounds = CGRect(x: 0, y: 0, width: PillBars.width, height: h)
        }
    }
}

/// The bars' math, pure so it can be tested: a hann window (center bars taller), per-bar jitter so it looks alive,
/// smoothing that rises fast and decays over ~150 ms, at any tick rate.
struct PillBars: Equatable {
    static let count = 12
    static let width: CGFloat = 4
    static let gap: CGFloat = 4
    static let minHeight: CGFloat = 4
    static let maxHeight: CGFloat = 22
    static let decaySeconds = 0.15
    static var span: CGFloat { CGFloat(count) * width + CGFloat(count - 1) * gap }

    private(set) var smoothed: Float = 0
    private(set) var frame = 0

    /// One tick of `dt` seconds toward the new level: rise 75 % per 1/30 s, fall exponentially.
    mutating func tick(_ target: Float, dt: Double = 1.0 / 30) {
        let t = Self.clamp(target)
        if t > smoothed {
            smoothed += (t - smoothed) * Float(1 - pow(0.25, dt * 30))
        } else {
            smoothed = max(t, smoothed * Float(exp(-dt / Self.decaySeconds)))
        }
        frame += 1
    }

    /// No smoothing: the next heights show exactly `target`.
    mutating func snap(_ target: Float) { smoothed = Self.clamp(target); frame += 1 }

    /// Bar heights for the current smoothed level.
    var heights: [CGFloat] { Self.heights(level: smoothed, frame: frame) }

    static func heights(level: Float, frame: Int) -> [CGFloat] {
        let l = CGFloat(clamp(level))
        return (0..<count).map { i in
            let shape = 0.3 + 0.7 * window(i)
            let h = minHeight + (maxHeight - minHeight) * l * CGFloat(shape) + CGFloat(jitter(frame: frame, bar: i)) * 2.5 * l
            return min(maxHeight, max(minHeight, h))
        }
    }

    /// Hann window over the bar index, 0 at the edges, 1 in the middle.
    static func window(_ i: Int) -> Double {
        0.5 - 0.5 * cos(2 * .pi * (Double(i) + 0.5) / Double(count))
    }

    /// Deterministic noise in -1...1 per (frame, bar).
    static func jitter(frame: Int, bar: Int) -> Double {
        sin(Double(frame) * 12.9898 + Double(bar) * 78.233 + Double(frame * bar) * 0.37)
    }

    /// Transcribing: a sine wave travelling right to left, 4...14 pt, one period across the bars.
    static func wave(at t: Double) -> [CGFloat] {
        (0..<count).map { i in
            let s = 0.5 + 0.5 * sin(2 * .pi * (1.2 * t - Double(i) / Double(count)))
            return minHeight + 10 * CGFloat(s)
        }
    }

    static func clamp(_ v: Float) -> Float { v.isNaN ? 0 : min(1, max(0, v)) }
}

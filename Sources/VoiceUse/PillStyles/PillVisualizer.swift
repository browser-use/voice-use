import AppKit
import QuartzCore

/// A pill style: everything drawn between the X and the check, plus optional colors for the capsule and the check.
///
/// The contract, so a style can be swapped without touching Pill:
/// - Pill owns `layer.frame` (between the buttons, full capsule height) and `layer.opacity` (mode crossfades).
///   Draw in sublayers. Sublayers may reach outside the frame (nothing clips), e.g. a glow.
/// - `update` is the only clock. It runs ~60 Hz on screen and at whatever steps `--demo` takes, always inside a
///   CATransaction with implicit animations off. Never read Date()/CACurrentMediaTime(), never add a CAAnimation or
///   a Timer: the demo renders the model tree at an explicit time, so anything not driven by `time` is invisible
///   there (and costs CPU on screen).
/// - Cheap per frame: move/scale/recolor a few dozen layers. No per-frame image drawing, no big blurs.
/// - A fresh instance is made for every appearance of the pill, so state starts clean each time.
@MainActor
protocol PillVisualizer: AnyObject {
    /// Shown in the menu bar's "Pill style" submenu.
    static var displayName: String { get }
    init()
    /// The root of the drawing. Pill adds it to the capsule and positions it.
    var layer: CALayer { get }
    /// Capsule width (pt) while recording / transcribing / done; the buttons take 2 x 33 pt of it. Default 172.
    var width: CGFloat { get }
    /// Colors for the capsule and the check (nil = default). Read every frame, so it may follow the voice.
    var tint: PillTint { get }
    /// `bounds` is the layer's own bounds (origin bottom-left, y up; about 98 x 40 pt at the default width).
    /// Called once after init, before the first update.
    func layout(in bounds: CGRect)
    /// One frame. `level`: the latest mic level 0...1 (speech ~0.3-0.8); it arrives ~30 Hz and repeats between
    /// samples, so smooth it (see PillFollower). `time`: seconds since the pill appeared, monotonic.
    /// `mode` is never `.message` for long: the layer is faded out then and update stops.
    func update(mode: Pill.Mode, level: Float, time: TimeInterval)
    /// System "Reduce motion": no travelling, bouncing or spinning; level-driven size/opacity and fades only.
    func reduceMotion(_ on: Bool)
    /// Which drawing hosts the style: the capsule with X and check at its ends (default), or the glass orb with
    /// the buttons as satellites (`OrbView`; `bounds` in layout(in:) is then the 56 pt sphere).
    var surface: PillSurfaceKind { get }
}

extension PillVisualizer {
    var width: CGFloat { PillView.controlsWidth }
    var tint: PillTint { PillTint() }
    func reduceMotion(_ on: Bool) {}
    var surface: PillSurfaceKind { .capsule }
}

enum PillSurfaceKind: Equatable { case capsule, orb }

/// Optional colors a style gives the pill. nil keeps the default.
struct PillTint: Equatable {
    /// Capsule fill. Default near-black, 96 % opaque.
    var capsule: CGColor? = nil
    /// Capsule hairline. Default white at 8 %.
    var border: CGColor? = nil
    /// The check's fill when hands-free (drawn at 35 % alpha) and when done (90 %). Default system green.
    var accent: CGColor? = nil
}

/// The registry: menu name <-> type, in menu order. Each style lives in its own file under PillStyles/.
/// Raw values are what UserDefaults "pillStyle" stores.
enum PillStyle: String, CaseIterable {
    case orb, aurora, waveform, instrument, classic

    /// What someone who never picked a style gets.
    static let standard = PillStyle.orb

    @MainActor var type: any PillVisualizer.Type {
        switch self {
        case .orb, .aurora: return PillAurora.self
        case .waveform: return PillWaveform.self
        case .instrument: return PillInstrument.self
        case .classic: return PillClassic.self
        }
    }

    @MainActor var displayName: String { self == .orb ? "Orb" : type.displayName }

    /// Orb: the Aurora lights inside a Liquid Glass sphere (macOS 26+); on older macOS the Aurora capsule.
    @MainActor func make() -> any PillVisualizer {
        if self == .orb, #available(macOS 26.0, *) { return PillAurora(shape: .orb) }
        return type.init()
    }

    /// The menu choice, UserDefaults "pillStyle"; unknown or unset = `standard`.
    static var saved: PillStyle {
        get { UserDefaults.standard.string(forKey: "pillStyle").flatMap(PillStyle.init(rawValue:)) ?? standard }
        set { UserDefaults.standard.set(newValue.rawValue, forKey: "pillStyle") }
    }
}

/// Level smoothing for visualizers, frame-rate independent: follows a rise within `attack` seconds and a fall
/// within `release` seconds (time constants). Feed it every update.
struct PillFollower {
    var attack: TimeInterval = 0.03
    var release: TimeInterval = 0.15
    private(set) var value: Float = 0
    private var last: TimeInterval?

    init(attack: TimeInterval = 0.03, release: TimeInterval = 0.15) { self.attack = attack; self.release = release }

    @discardableResult
    mutating func follow(_ target: Float, time: TimeInterval) -> Float {
        let dt = max(0, time - (last ?? time))
        last = time
        let tau = target > value ? attack : release
        value += (target - value) * Float(1 - exp(-dt / max(tau, 1e-6)))
        return value
    }
}

/// A damped spring (SwiftUI-style response/damping) toward a moving target, stepped in small fixed slices so any
/// frame rate gives the same motion. damping < 1 overshoots a little.
struct PillSpring {
    var x: Float = 0, v: Float = 0
    mutating func step(to target: Float, dt: TimeInterval, response: Double, damping: Double) {
        let w = 2 * Double.pi / response
        let k = Float(w * w), c = Float(2 * damping * w)
        var left = dt
        while left > 1e-9 {
            let step = min(left, 1.0 / 240), h = Float(step)
            v += (-k * (x - target) - c * v) * h
            x += v * h
            left -= step
        }
    }
}

/// 0 below `a`, 1 above `b`, a smooth S between.
func pillSmoothstep(_ a: Double, _ b: Double, _ x: Double) -> Double {
    let u = min(1, max(0, (x - a) / (b - a)))
    return u * u * (3 - 2 * u)
}

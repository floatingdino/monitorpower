import Foundation

// T60: the menu-bar icon is a small analog VU meter while the correction runs. Everything here is pure (no AppKit,
// no timers): the scale (dBFS → VU → needle position → angle), the needle's mechanical ballistics, the peak-hold tick,
// the peak lamp, quantisation into a cacheable `MenuBarMeterFace`, and the engine state → icon kind mapping.
// `MenuBarIconView` drives it from a main-run-loop timer and draws the faces as template images.

/// What the menu-bar icon shows.
public enum MenuBarIconKind: Equatable, Sendable {
    /// Correction running, not bypassed: the live meter (animated).
    case metering
    /// Correction running with Reduce Motion on: a static dial, needle at mid-scale.
    case meteringStill
    /// Running and bypassed: dimmed dial, needle parked, struck through.
    case bypassed
    /// Stopped (first-run intro), starting, or waiting for an output device: dial with no needle.
    case waiting
    /// The engine failed: warning triangle.
    case failed
    /// `MP_APP_SAFE_MODE=1`: dimmed dial with no needle.
    case safeMode

    /// The icon's kind for an engine state (T53: when the app runs, the correction is active or bypassed).
    public static func make(phase: EnginePhase, bypassed: Bool, safeMode: Bool, reduceMotion: Bool) -> MenuBarIconKind {
        if safeMode { return .safeMode }
        switch phase {
        case .failed(.safeMode): return .safeMode
        case .failed: return .failed
        case .running:
            if bypassed { return .bypassed }
            return reduceMotion ? .meteringStill : .metering
        case .stopped, .starting, .waitingForDevice: return .waiting
        }
    }

    /// Only `.metering` needs a timer.
    public var animates: Bool { self == .metering }

    /// Spoken value next to the "MonitorPower" accessibility label.
    public var accessibilityValue: String {
        switch self {
        case .metering, .meteringStill: return "correcting"
        case .bypassed: return "bypassed"
        case .waiting: return "starting"
        case .failed: return "failed"
        case .safeMode: return "safe mode"
        }
    }
}

/// The dial's scale. The needle reads RMS on a VU scale; like a real VU meter its deflection is proportional to
/// amplitude (not dB), so 0 VU sits at ~71 % and −20 VU at ~7 % of the sweep.
public enum VUScale {
    /// RMS level read as 0 VU. Finished masters played on the Mac: loudness-normalised streaming (≈ −14 dBFS RMS)
    /// reads ≈ −4 VU, a loud unnormalised master (≈ −8 dBFS RMS) ≈ +2 VU, just into the heavy zone. (−18 dBFS, the
    /// studio line-up level, would pin the needle on most music.)
    public static let referenceDBFS = -10.0
    /// Right stop, VU (the scale runs −20…+3 VU; the needle pins beyond it).
    public static let maxVU = 3.0
    public static let minVU = -20.0
    /// Needle sweep either side of vertical, degrees.
    public static let halfSweepDegrees = 45.0

    public static func vu(rmsDBFS: Double) -> Double { rmsDBFS - referenceDBFS }

    /// Needle position 0 (left stop) … 1 (right stop) for a VU reading (amplitude-proportional, clamped).
    public static func position(vu: Double) -> Double {
        guard vu.isFinite else { return 0 }
        return min(1, max(0, pow(10, (vu - maxVU) / 20)))
    }

    /// Position for an RMS level in dBFS (nil / −∞ = silence = left stop).
    public static func position(rmsDBFS: Double?) -> Double {
        guard let d = rmsDBFS, d.isFinite else { return 0 }
        return position(vu: vu(rmsDBFS: d))
    }

    /// Position of the peak tick: sample peak where the right stop is 0 dBFS, so the tick enters the heavy
    /// "red zone" (right of 0 VU) when peaks come within 3 dB of full scale.
    public static func position(peakDBFS: Double?) -> Double {
        guard let d = peakDBFS, d.isFinite else { return 0 }
        return min(1, max(0, pow(10, d / 20)))
    }

    /// Needle angle in degrees from vertical (negative = left) for a position.
    public static func angle(position: Double) -> Double {
        (min(1, max(0, position)) * 2 - 1) * halfSweepDegrees
    }

    /// Tick marks: −10, −5, 0 and +3 VU (−20 VU would sit almost on the left stop).
    public static let tickVUs: [Double] = [-10, -5, 0, 3]
    /// The heavy segment runs from 0 VU to the right stop.
    public static var redZoneStart: Double { position(vu: 0) }
}

/// A VU needle: a damped second-order movement (ζ = 0.8, ω₀ = 13.1 rad/s) driven by the amplitude-proportional
/// position. It rises to 99 % of a step in ≈ 300 ms with ≈ 1.5 % overshoot and falls with the same timing, like
/// the IEC 60268-17 movement. The stops are inelastic: the needle pins at 0 and 1.
public struct VUNeedle: Equatable, Sendable {
    public static let dampingRatio = 0.8
    public static let naturalFrequency = 13.1
    /// Integration step (s); `advance` sub-steps longer intervals, so any tick rate gives the same motion.
    static let step = 0.002
    /// Longer gaps (app stalled, timer resumed) are treated as this long; the needle has settled by then anyway.
    static let maxInterval = 1.0

    public private(set) var position: Double = 0
    public private(set) var velocity: Double = 0

    public init(position: Double = 0) { self.position = min(1, max(0, position)) }

    /// Move the needle towards `target` (0…1) for `dt` seconds.
    public mutating func advance(toward target: Double, dt: Double) {
        let u = min(1, max(0, target.isFinite ? target : 0))
        var remaining = min(max(0, dt), Self.maxInterval)
        let w = Self.naturalFrequency, z = Self.dampingRatio
        while remaining > 1e-9 {
            let h = min(Self.step, remaining)
            let a = w * w * (u - position) - 2 * z * w * velocity
            velocity += a * h                       // semi-implicit Euler: stable at this step size
            position += velocity * h
            if position <= 0 { position = 0; velocity = max(0, velocity) }
            if position >= 1 { position = 1; velocity = min(0, velocity) }
            remaining -= h
        }
    }

    /// At the left stop and still.
    public var isAtRest: Bool { position < 0.002 && abs(velocity) < 0.01 }
}

/// Peak-hold tick: jumps up instantly, holds for 1 s, then falls (in dB) and glides into the left stop. (T72: it
/// used to vanish at −24 dBFS, still ≈ 3° clear of the stop, which read as the marker popping out.)
public struct PeakHold: Equatable, Sendable {
    public static let holdSeconds = 1.0
    /// Fall rate after the hold, dB/s (from 0 dBFS to the left stop, −36 dBFS, in ≈ 1.8 s).
    public static let fallDBPerSecond = 20.0
    /// Below this the level is dropped; the tick is already drawn at (merged into) the left stop well above it.
    public static let floorDBFS = -40.0

    public private(set) var levelDBFS: Double = -.infinity
    private var held: Double = 0

    public init() {}

    public mutating func advance(peakDBFS: Double?, dt: Double) {
        let p = peakDBFS.flatMap { $0.isFinite ? $0 : nil } ?? -.infinity
        if p >= levelDBFS {
            levelDBFS = p; held = 0
            return
        }
        held += max(0, dt)
        let falling = max(0, held - Self.holdSeconds)
        if falling > 0 {
            levelDBFS = max(p, levelDBFS - Self.fallDBPerSecond * min(falling, max(0, dt)))
        }
        if levelDBFS < Self.floorDBFS { levelDBFS = -.infinity }
    }

    public var isVisible: Bool { levelDBFS >= Self.floorDBFS }
}

/// One quantised icon: everything the renderer needs, `Hashable` so images can be cached per face.
public struct MenuBarMeterFace: Hashable, Sendable {
    /// Needle angle step, degrees.
    public static let needleStepDegrees = 1.5
    /// Peak tick angle step, degrees.
    public static let peakStepDegrees = 3.0

    public var kind: MenuBarIconKind
    /// Needle angle in `needleStepDegrees` steps from the left stop (0 … 60); nil = no needle.
    public var needleStep: Int?
    /// Peak tick in `peakStepDegrees` steps from the left stop (0 … 30); nil = no tick.
    public var peakStep: Int?
    /// Peak lamp lit (limiter engaged or peak at/near 0 dBFS).
    public var lamp: Bool

    public init(kind: MenuBarIconKind, needleStep: Int? = nil, peakStep: Int? = nil, lamp: Bool = false) {
        self.kind = kind; self.needleStep = needleStep; self.peakStep = peakStep; self.lamp = lamp
    }

    public var needleAngle: Double? { needleStep.map { -VUScale.halfSweepDegrees + Double($0) * Self.needleStepDegrees } }
    public var peakAngle: Double? { peakStep.map { -VUScale.halfSweepDegrees + Double($0) * Self.peakStepDegrees } }

    static func needleStep(position: Double) -> Int {
        Int(((VUScale.angle(position: position) + VUScale.halfSweepDegrees) / needleStepDegrees).rounded())
    }
    static func peakStep(position: Double) -> Int {
        Int(((VUScale.angle(position: position) + VUScale.halfSweepDegrees) / peakStepDegrees).rounded())
    }

    /// The static face for a non-animating kind (and the resting meter).
    public static func still(_ kind: MenuBarIconKind) -> MenuBarMeterFace {
        switch kind {
        case .metering, .bypassed: return .init(kind: kind, needleStep: 0)
        case .meteringStill: return .init(kind: kind, needleStep: needleStep(position: 0.5))
        case .waiting, .failed, .safeMode: return .init(kind: kind)
        }
    }
}

/// The live meter: feed it engine readings at the tick rate, read back the quantised face.
public struct MenuBarMeterModel: Equatable, Sendable {
    /// Animation rate while anything on the face moves (T72: was 12 fps). Only changed faces are redrawn.
    public static let framesPerSecond = 30.0
    /// Rate of the level probe while the face is at rest (no redraws happen at this rate); bounds the delay before
    /// the needle starts moving when audio begins (T72: was 2 Hz, up to 500 ms).
    public static let restProbePerSecond = 10.0
    /// RMS below this is silence (the needle's target is the left stop; −20 VU is −30 dBFS).
    public static let silenceDBFS = -60.0
    /// Peak at or above this lights the lamp.
    public static let lampPeakDBFS = -1.0
    /// How long the lamp stays lit after the last trigger.
    public static let lampHoldSeconds = 1.0

    public private(set) var needle = VUNeedle()
    public private(set) var peak = PeakHold()
    public private(set) var lampRemaining: Double = 0
    private var lastLimitedFrames: Int?

    public init() {}

    /// The needle's target: RMS on the VU scale, or the left stop for silence / no reading.
    public static func target(rmsDBFS: Double?) -> Double {
        guard let r = rmsDBFS, r.isFinite, r > silenceDBFS else { return 0 }
        return VUScale.position(rmsDBFS: r)
    }

    /// Advance by `dt` seconds with the engine's latest readings. `limitedFrames` is the engine's running count of
    /// frames the safety limiter reduced; an increase lights the lamp.
    public mutating func advance(rmsDBFS: Double?, peakDBFS: Double?, limitedFrames: Int?, dt: Double) {
        needle.advance(toward: Self.target(rmsDBFS: rmsDBFS), dt: dt)
        peak.advance(peakDBFS: peakDBFS, dt: dt)
        var trigger = false
        if let p = peakDBFS, p.isFinite, p >= Self.lampPeakDBFS { trigger = true }
        if let n = limitedFrames {
            if let last = lastLimitedFrames, n > last { trigger = true }
            lastLimitedFrames = n
        }
        lampRemaining = trigger ? Self.lampHoldSeconds : max(0, lampRemaining - max(0, dt))
    }

    /// Forget the limiter baseline (e.g. after the engine restarted and its counter went back to zero).
    public mutating func resetLimiterBaseline() { lastLimitedFrames = nil }

    /// The face shows the resting meter and the input would keep it there: the timer can drop to the slow probe.
    /// Judged on the quantised face, so a faint signal that cannot lift the needle off the stop (or a peak level
    /// still decaying inside the stop's step) does not keep the fast timer running.
    public func isAtRest(rmsDBFS: Double?) -> Bool {
        face == .still(.metering) && abs(needle.velocity) < 0.01
            && MenuBarMeterFace.needleStep(position: Self.target(rmsDBFS: rmsDBFS)) == 0
    }

    /// The quantised face to draw. The peak tick is drawn wherever it is (T72: it used to be hidden when within
    /// 4.5° of the needle or left of it, which with loud or compressed music hid it most of the time); it sits just
    /// outside the arc, so it never covers the needle. At the left stop it merges into the stop.
    public var face: MenuBarMeterFace {
        let n = MenuBarMeterFace.needleStep(position: needle.position)
        var p: Int? = nil
        if peak.isVisible {
            let s = MenuBarMeterFace.peakStep(position: VUScale.position(peakDBFS: peak.levelDBFS))
            if s > 0 { p = s }
        }
        return MenuBarMeterFace(kind: .metering, needleStep: n, peakStep: p, lamp: lampRemaining > 0)
    }
}

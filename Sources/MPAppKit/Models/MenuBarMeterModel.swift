import Foundation

// T60: the menu-bar icon is a small analog meter while the correction runs. T76 (user): the needle reads the true peak
// of the corrected output (dBTP, ITU-R BS.1770-4 Annex 2) with peak-meter ballistics (instant rise, 20 dB/s fall), and
// the tick outside the arc marks the integrated loudness (LUFS-I, T75). Everything here is pure (no AppKit, no
// timers): the scale (dB → needle position → angle), the needle's ballistics, the LUFS-I tick, the peak lamp,
// quantisation into a cacheable `MenuBarMeterFace`, and the engine state → icon kind mapping. `MenuBarIconView`
// drives it from a main-run-loop timer and draws the faces as template images.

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

/// The dial's scale (T76): dB across the arc, piecewise linear so the top (where peaks live) gets more room — −40 at
/// the left stop, −20 at 30 %, −10 at 60 %, −3 at 85 % and 0 at the right stop. The needle reads true peak in dBTP;
/// the LUFS-I tick uses the same numbers in LUFS (−14 LUFS sits where −14 dBTP would), which reads naturally because a
/// full-scale stereo sine is ≈ 0 LUFS and 0 dBTP. The heavy segment runs from −1 dBTP (the usual true-peak ceiling of
/// streaming and broadcast deliveries) to the right stop.
public enum DialScale {
    /// Left and right stop, dB.
    public static let minDB = -40.0
    public static let maxDB = 0.0
    /// (dB, position) breakpoints, ascending.
    static let breakpoints: [(db: Double, position: Double)] = [(-40, 0), (-20, 0.3), (-10, 0.6), (-3, 0.85), (0, 1)]
    /// Needle sweep either side of vertical, degrees.
    public static let halfSweepDegrees = 45.0
    /// The heavy segment starts here (dBTP).
    public static let redZoneFromDB = -1.0

    /// Position 0 (left stop) … 1 (right stop) for a level in dB (dBTP or LUFS); nil / −∞ / below −40 = left stop.
    public static func position(db: Double?) -> Double {
        guard let d = db, d.isFinite else { return 0 }
        if d <= minDB { return 0 }
        if d >= maxDB { return 1 }
        for (a, b) in zip(breakpoints, breakpoints.dropFirst()) where d <= b.db {
            return a.position + (d - a.db) / (b.db - a.db) * (b.position - a.position)
        }
        return 1
    }

    /// Needle angle in degrees from vertical (negative = left) for a position.
    public static func angle(position: Double) -> Double {
        (min(1, max(0, position)) * 2 - 1) * halfSweepDegrees
    }

    /// Tick marks, dB.
    public static let tickDBs: [Double] = [-30, -20, -10, -3]
    public static var redZoneStart: Double { position(db: redZoneFromDB) }
}

/// The needle: a peak-programme movement in dB — rises at once (the engine's true peak is already a maximum over each
/// ≤ 10.7 ms IO buffer, so the attack is the poll interval at most), falls at 20 dB/s (like the old peak-hold tick),
/// and rests on the left stop below −40 dBTP. No hold, no overshoot.
public struct PeakNeedle: Equatable, Sendable {
    public static let fallDBPerSecond = 20.0
    /// Longer gaps (app stalled, timer resumed) count as this long.
    static let maxInterval = 1.0

    public private(set) var levelDB: Double = -.infinity

    public init(levelDB: Double = -.infinity) { self.levelDB = levelDB }

    public mutating func advance(toward db: Double?, dt: Double) {
        let t = db.flatMap { $0.isFinite ? $0 : nil } ?? -.infinity
        if t >= levelDB {
            levelDB = t
        } else {
            levelDB = max(t, levelDB - Self.fallDBPerSecond * min(max(0, dt), Self.maxInterval))
        }
        if levelDB < DialScale.minDB { levelDB = -.infinity }
    }

    public var position: Double { DialScale.position(db: levelDB) }
    public var isAtRest: Bool { levelDB == -.infinity }
}

/// One quantised icon: everything the renderer needs, `Hashable` so images can be cached per face.
public struct MenuBarMeterFace: Hashable, Sendable {
    /// Needle angle step, degrees.
    public static let needleStepDegrees = 1.5
    /// LUFS-I tick angle step, degrees.
    public static let loudnessStepDegrees = 3.0

    public var kind: MenuBarIconKind
    /// Needle angle in `needleStepDegrees` steps from the left stop (0 … 60); nil = no needle.
    public var needleStep: Int?
    /// LUFS-I tick in `loudnessStepDegrees` steps from the left stop (0 … 30); nil = no integrated value yet.
    public var loudnessStep: Int?
    /// Peak lamp lit (limiter engaged or true peak at/above −1 dBTP).
    public var lamp: Bool

    public init(kind: MenuBarIconKind, needleStep: Int? = nil, loudnessStep: Int? = nil, lamp: Bool = false) {
        self.kind = kind; self.needleStep = needleStep; self.loudnessStep = loudnessStep; self.lamp = lamp
    }

    public var needleAngle: Double? { needleStep.map { -DialScale.halfSweepDegrees + Double($0) * Self.needleStepDegrees } }
    public var loudnessAngle: Double? { loudnessStep.map { -DialScale.halfSweepDegrees + Double($0) * Self.loudnessStepDegrees } }

    static func needleStep(position: Double) -> Int {
        Int(((DialScale.angle(position: position) + DialScale.halfSweepDegrees) / needleStepDegrees).rounded())
    }
    static func loudnessStep(position: Double) -> Int {
        Int(((DialScale.angle(position: position) + DialScale.halfSweepDegrees) / loudnessStepDegrees).rounded())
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
    /// Animation rate while the needle moves (T72: was 12 fps). Only changed faces are redrawn.
    public static let framesPerSecond = 30.0
    /// Rate of the level probe while the needle rests (no redraws happen at this rate unless the LUFS-I tick moves a
    /// step); bounds the delay before the needle starts moving when audio begins.
    public static let restProbePerSecond = 10.0
    /// True peak at or above this lights the lamp, dBTP.
    public static let lampPeakDB = -1.0
    /// How long the lamp stays lit after the last trigger.
    public static let lampHoldSeconds = 1.0

    public private(set) var needle = PeakNeedle()
    /// Latest integrated loudness (LUFS-I), nil = none yet.
    public private(set) var integratedLUFS: Double?
    public private(set) var lampRemaining: Double = 0
    private var lastLimitedFrames: Int?

    public init() {}

    /// Advance by `dt` seconds with the engine's latest readings: true peak (dBTP; sample peak when the engine has no
    /// true peak), integrated loudness and the limiter's running frame count (an increase lights the lamp).
    public mutating func advance(truePeakDB: Double?, integratedLUFS: Double?, limitedFrames: Int?, dt: Double) {
        needle.advance(toward: truePeakDB, dt: dt)
        self.integratedLUFS = integratedLUFS.flatMap { $0.isFinite ? $0 : nil }
        var trigger = false
        if let p = truePeakDB, p.isFinite, p >= Self.lampPeakDB { trigger = true }
        if let n = limitedFrames {
            if let last = lastLimitedFrames, n > last { trigger = true }
            lastLimitedFrames = n
        }
        lampRemaining = trigger ? Self.lampHoldSeconds : max(0, lampRemaining - max(0, dt))
    }

    /// Forget the limiter baseline (e.g. after the engine restarted and its counter went back to zero).
    public mutating func resetLimiterBaseline() { lastLimitedFrames = nil }

    /// The needle rests on the left stop (lamp out) and the input would keep it there: the timer can drop to the
    /// slow probe. Judged on the quantised needle, so a faint signal that cannot lift it off the stop does not keep
    /// the fast timer running. The LUFS-I tick does not count: it moves slowly and the probe redraws it when it steps.
    public func isAtRest(truePeakDB: Double?) -> Bool {
        face.needleStep == 0 && !face.lamp
            && MenuBarMeterFace.needleStep(position: DialScale.position(db: truePeakDB)) == 0
    }

    /// The quantised face to draw. The LUFS-I tick sits just outside the arc, so it never covers the needle.
    public var face: MenuBarMeterFace {
        MenuBarMeterFace(kind: .metering, needleStep: MenuBarMeterFace.needleStep(position: needle.position),
                         loudnessStep: integratedLUFS.map { MenuBarMeterFace.loudnessStep(position: DialScale.position(db: $0)) },
                         lamp: lampRemaining > 0)
    }
}

import Foundation

/// Shape of one side of an IR window, from the reference (weight 1) to the outer edge (weight 0).
public enum WindowShape: Sendable, Equatable, Codable {
    /// Weight 1 up to the edge.
    case rectangular
    /// Half-Hann taper across the whole side.
    case halfHann
    /// Flat for (1 − taper) of the side, then a raised-cosine taper over the last `taper` fraction.
    case tukey(taper: Double)

    /// Weight at normalised distance `u` from the reference (0 = reference, 1 = edge).
    public func weight(_ u: Double) -> Double {
        if u <= 0 { return 1 }
        if u > 1 { return 0 }
        switch self {
        case .rectangular: return 1
        case .halfHann: return 0.5 * (1 + cos(Double.pi * u))
        case .tukey(let a):
            let a = max(0, min(1, a))
            if a == 0 || u <= 1 - a { return 1 }
            return 0.5 * (1 + cos(Double.pi * (u - (1 - a)) / a))
        }
    }
}

/// Fixed time gate around the IR reference: `leftWidth` before and `rightWidth` after.
///
/// `FixedGate()` is the recommended gate for room measurements that feed the fitter (see `init`).
public struct FixedGate: Sendable, Equatable, Codable {
    /// Seconds before the reference.
    public var leftWidth: Double
    /// Seconds after the reference.
    public var rightWidth: Double
    /// Shape of the left side.
    public var leftShape: WindowShape
    /// Shape of the right side.
    public var rightShape: WindowShape

    /// Defaults are the recommended room-measurement gate (T10 windowing study, see
    /// `docs/conformance.md`): 125 ms half-Hann left side, 500 ms right side that stays flat for
    /// the first 250 ms and tapers over the last 250 ms (`.tukey(taper: 0.5)`).
    ///
    /// Changed in T20: the right side used to be a full half-Hann, which attenuates the room's
    /// decay from the first sample and smooths high-Q low-frequency modes (up to 2.6 dB error
    /// below 300 Hz in a boomy room). The Tukey tail keeps modal decay intact while still
    /// rejecting late noise. Pass `rightShape: .halfHann` for the old gate.
    /// A short right side (e.g. 3–5 ms) gives a quasi-anechoic response.
    public init(leftWidth: Double = 0.125, rightWidth: Double = 0.5,
                leftShape: WindowShape = .halfHann, rightShape: WindowShape = .tukey(taper: 0.5)) {
        self.leftWidth = leftWidth
        self.rightWidth = rightWidth
        self.leftShape = leftShape
        self.rightShape = rightShape
    }

    /// The recommended room-measurement gate (same as `FixedGate()`): 125 ms half-Hann left,
    /// 500 ms Tukey(0.5) right.
    public static let room = FixedGate()

    /// The pre-T20 default: 125 ms left, 500 ms right, half-Hann on both sides.
    public static let legacyHalfHann = FixedGate(rightShape: .halfHann)

    /// Window weight for sample offset `d` (samples relative to the reference) at `sampleRate`.
    public func weight(offset d: Double, sampleRate: Double) -> Double {
        if d < 0 {
            let w = leftWidth * sampleRate
            return w > 0 ? leftShape.weight(-d / w) : 0
        }
        let w = rightWidth * sampleRate
        return w > 0 ? rightShape.weight(d / w) : (d == 0 ? 1 : 0)
    }

    /// Returns the gated IR (samples outside the gate removed, the rest weighted).
    public func apply(to ir: ImpulseResponse) -> ImpulseResponse {
        let fs = ir.sampleRate
        let lo = max(0, ir.referenceIndex - Int((leftWidth * fs).rounded(.up)))
        let hi = min(ir.samples.count, ir.referenceIndex + Int((rightWidth * fs).rounded(.up)) + 1)
        guard lo < hi else { return ImpulseResponse(samples: [], sampleRate: fs, referenceIndex: 0) }
        var out = [Double](repeating: 0, count: hi - lo)
        for i in lo..<hi {
            out[i - lo] = ir.samples[i] * weight(offset: Double(i - ir.referenceIndex), sampleRate: fs)
        }
        return ImpulseResponse(samples: out, sampleRate: fs, referenceIndex: ir.referenceIndex - lo)
    }
}

/// Frequency-dependent window: at frequency f the right side of the window is
/// `cycles / f` seconds long (clamped to [minimumWidth, maximumWidth]) so that low frequencies
/// keep the room contribution while high frequencies are gated to the direct sound.
/// The left side is `min(maximumLeftWidth, leftRatio × right width)` with a half-Hann taper.
public struct FrequencyDependentWindow: Sendable, Equatable, Codable {
    /// Window length in cycles of the frequency being evaluated.
    public var cycles: Double
    /// Lower clamp for the right width, seconds.
    public var minimumWidth: Double
    /// Upper clamp for the right width, seconds.
    public var maximumWidth: Double
    /// Shape of the right side.
    public var rightShape: WindowShape
    /// Left width as a fraction of the right width.
    public var leftRatio: Double
    /// Upper clamp for the left width, seconds.
    public var maximumLeftWidth: Double

    /// Defaults: 15 cycles, 1 ms … 500 ms, Tukey(0.5) right side, left = right (≤ 125 ms).
    /// A generous left side matters: it keeps the band-limit pre-ringing near f2, otherwise the
    /// top octave droops when the window is only ~1 ms long.
    public init(cycles: Double = 15, minimumWidth: Double = 0.001, maximumWidth: Double = 0.5,
                rightShape: WindowShape = .tukey(taper: 0.5), leftRatio: Double = 1.0,
                maximumLeftWidth: Double = 0.125) {
        self.cycles = cycles
        self.minimumWidth = minimumWidth
        self.maximumWidth = maximumWidth
        self.rightShape = rightShape
        self.leftRatio = leftRatio
        self.maximumLeftWidth = maximumLeftWidth
    }

    /// The equivalent fixed gate used at frequency `f`.
    public func gate(at f: Double) -> FixedGate {
        let right = min(maximumWidth, max(minimumWidth, cycles / max(f, 1e-9)))
        return FixedGate(leftWidth: min(maximumLeftWidth, leftRatio * right), rightWidth: right,
                         leftShape: .halfHann, rightShape: rightShape)
    }
}

/// How the IR is windowed before transforming to a frequency response.
public enum IRWindowing: Sendable, Equatable, Codable {
    /// Use the whole IR as is (rectangular).
    case none
    /// One fixed gate for all frequencies.
    case gate(FixedGate)
    /// A per-frequency gate (see `FrequencyDependentWindow`).
    case frequencyDependent(FrequencyDependentWindow)
}

import Foundation
import MPCore

/// Smoothing applied to the measurement before fitting (Codable mirror of `MPCore.Smoothing`).
public enum FitSmoothing: Codable, Equatable, Sendable {
    /// No smoothing.
    case none
    /// 1/N-octave power smoothing.
    case fractionalOctave(Int)
    /// REW-style variable smoothing (1/48 oct at low frequencies widening to 1/3 oct at 10 kHz).
    case variable

    /// The equivalent `MPCore.Smoothing`.
    public var smoothing: Smoothing {
        switch self {
        case .none: return .none
        case .fractionalOctave(let n): return .fractionalOctave(n)
        case .variable: return .variable
        }
    }
}

/// How target and measurement are aligned in level before the error is computed.
///
/// Measurements have an arbitrary absolute level, so the target is shifted by an offset
/// (reported as `FitResult.targetOffsetDB`) before `error = alignedTarget − measurement`.
public enum LevelAlignment: Codable, Equatable, Sendable {
    /// Use the target as given (no offset).
    case none
    /// Shift the target so its mean dB level over `fmin...fmax` equals the measurement's.
    case mean(fmin: Double, fmax: Double)
    /// Shift the target so that, within `fmin...fmax`, a fraction `quantile` (e.g. 0.9) of the
    /// grid points need a cut or nothing: the correction becomes cut-dominant. Because the whole
    /// target moves down, regions that already matched receive a broad cut (realised with low-Q
    /// filters); prefer moderate quantiles (0.7–0.9) or combine `.mean` with a small `maxBoostDB`.
    case cutDominant(fmin: Double, fmax: Double, quantile: Double)
}

/// Limits applied to filters centred above a transition frequency (e.g. the room's Schroeder
/// frequency): above it only broad, gentle corrections — or none — are made.
public struct TransitionLimits: Codable, Equatable, Sendable {
    /// Transition frequency in Hz.
    public var frequency: Double
    /// Maximum boost (dB, ≥ 0) for filters centred above `frequency`.
    public var maxBoostDB: Double
    /// Maximum cut (dB, ≥ 0, a magnitude) for filters centred above `frequency`.
    public var maxCutDB: Double
    /// Maximum Q for filters centred above `frequency`.
    public var maxQ: Double
    /// Above `frequency` the error is additionally averaged over this many octaves (moving
    /// average in dB) so only broad trends are corrected. 0 disables.
    public var errorSmoothingOctaves: Double

    /// True when any correction is allowed above the transition. When false, filter centres are
    /// kept at or below `frequency` and the response above it is asked to stay unchanged.
    public var allowsCorrection: Bool { maxBoostDB > 0 || maxCutDB > 0 }

    /// Creates transition limits (defaults: gentle cuts only, ≤ 3 dB, Q ≤ 1.5, 1/3-oct error averaging).
    public init(frequency: Double, maxBoostDB: Double = 0, maxCutDB: Double = 3, maxQ: Double = 1.5,
                errorSmoothingOctaves: Double = 1.0 / 3) {
        self.frequency = frequency; self.maxBoostDB = maxBoostDB; self.maxCutDB = maxCutDB
        self.maxQ = maxQ; self.errorSmoothingOctaves = errorSmoothingOctaves
    }

    /// No correction at all above `frequency`.
    public static func none(above frequency: Double) -> TransitionLimits {
        TransitionLimits(frequency: frequency, maxBoostDB: 0, maxCutDB: 0, maxQ: 1, errorSmoothingOctaves: 0)
    }
}

/// Protection against boosting narrow, deep dips (typically room nulls, which EQ cannot fill
/// and which only waste headroom).
///
/// A dip is a contiguous region where the lightly smoothed measurement lies more than
/// `minDepthDB / 2` below its local running median (±1/3 octave); it is protected when its
/// deepest point is at least `minDepthDB` down and the region is narrower than `maxWidthOctaves`.
/// Inside a protected region the requested correction is limited to `maxBoostDB`.
public struct NullProtection: Codable, Equatable, Sendable {
    /// Dips narrower than this (octaves) are protected.
    public var maxWidthOctaves: Double
    /// Minimum depth (dB below the local median) for a dip to count as a null.
    public var minDepthDB: Double
    /// Boost allowed inside a protected null (dB, usually 0).
    public var maxBoostDB: Double

    /// Creates null protection (defaults: dips < 1/3 oct and ≥ 6 dB deep are not boosted).
    public init(maxWidthOctaves: Double = 1.0 / 3, minDepthDB: Double = 6, maxBoostDB: Double = 0) {
        self.maxWidthOctaves = maxWidthOctaves; self.minDepthDB = minDepthDB; self.maxBoostDB = maxBoostDB
    }
}

/// Protection against boosting a natural roll-off at either end of the correction band
/// (e.g. a loudspeaker's bass extension limit).
///
/// Detection uses the **measurement's own shape only** (never the target, so a target's bass
/// shelf cannot trigger it):
/// 1. The measurement is smoothed to 1/6 octave and passed through a ±1/3-octave running median
///    (the "trend"), which removes room modes and dips narrower than ~1/3 octave but follows a
///    monotonic roll-off exactly.
/// 2. The passband reference is the trend's mean over `referenceMin...referenceMax` (∩ the band).
/// 3. At each band edge where the trend is more than `thresholdDB` below the reference, the
///    roll-off extends inward up to the corner: the first frequency from which the trend stays
///    within `thresholdDB` of the reference for at least 1/3 octave. A mode in the knee therefore
///    does not end the region early.
/// 4. If an edge shows no roll-off but the measurement does not extend `unverifiedEdgeOctaves`
///    beyond it, nothing is known about what happens just outside the band, so the outermost
///    `unverifiedEdgeOctaves` of the band are treated like a roll-off region too (edge guard).
///
/// The protected region runs from the edge (continuing one octave outside the band, so filter
/// skirts there are covered) to the corner plus `marginOctaves` (measurement uncertainty). In it
/// the requested correction is clamped and the **realised cascade gain** of all filters together
/// (including skirts of boosts placed just outside) is held at or below `maxGainDB`: penalised
/// stiffly during optimisation and trimmed afterwards. Beyond the margin the allowed realised
/// gain rises by `rampDBPerOctave` (nil: no ramp, the limit simply ends), so a boost the target
/// asks for right above the knee fades in instead of being forced into a steep step. A warning
/// names the corner.
public struct RolloffProtection: Codable, Equatable, Sendable {
    /// Drop (dB) below the measurement's passband reference that defines the roll-off corner
    /// (3 dB = the usual −3 dB point). Also the drop at a band edge that triggers protection.
    public var thresholdDB: Double
    /// Hard-limited width (octaves) beyond the detected corner, towards the band centre.
    public var marginOctaves: Double
    /// Maximum realised cascade gain (dB, filters only, preamp excluded) inside the region.
    public var maxGainDB: Double
    /// Rate (dB/octave) at which the allowed realised gain rises beyond the margin; nil = none.
    public var rampDBPerOctave: Double?
    /// Edge-guard width (octaves; 0 disables), see step 4.
    public var unverifiedEdgeOctaves: Double
    /// Lower edge (Hz) of the band whose mean trend level is the passband reference.
    public var referenceMin: Double
    /// Upper edge (Hz) of the passband reference band.
    public var referenceMax: Double

    /// Creates roll-off protection (defaults: −3 dB corner, 1/12-oct hard margin, no realised
    /// boost there, then an 18 dB/oct ramp, no edge guard (the `.room` preset uses 1/6 oct), passband reference 200 Hz–2 kHz).
    public init(thresholdDB: Double = 3, marginOctaves: Double = 1.0 / 12, maxGainDB: Double = 0,
                rampDBPerOctave: Double? = 18, unverifiedEdgeOctaves: Double = 0,
                referenceMin: Double = 200, referenceMax: Double = 2_000) {
        self.thresholdDB = thresholdDB; self.marginOctaves = marginOctaves; self.maxGainDB = maxGainDB
        self.rampDBPerOctave = rampDBPerOctave; self.unverifiedEdgeOctaves = unverifiedEdgeOctaves
        self.referenceMin = referenceMin; self.referenceMax = referenceMax
    }

    private enum CodingKeys: String, CodingKey {
        case thresholdDB, marginOctaves, maxGainDB, rampDBPerOctave, unverifiedEdgeOctaves, referenceMin, referenceMax
    }

    /// Decodes; fields added after the first release fall back to their defaults.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = RolloffProtection()
        thresholdDB = try c.decodeIfPresent(Double.self, forKey: .thresholdDB) ?? d.thresholdDB
        marginOctaves = try c.decodeIfPresent(Double.self, forKey: .marginOctaves) ?? d.marginOctaves
        maxGainDB = try c.decodeIfPresent(Double.self, forKey: .maxGainDB) ?? d.maxGainDB
        rampDBPerOctave = c.contains(.rampDBPerOctave)
            ? try c.decodeIfPresent(Double.self, forKey: .rampDBPerOctave) : d.rampDBPerOctave
        unverifiedEdgeOctaves = try c.decodeIfPresent(Double.self, forKey: .unverifiedEdgeOctaves) ?? d.unverifiedEdgeOctaves
        referenceMin = try c.decodeIfPresent(Double.self, forKey: .referenceMin) ?? d.referenceMin
        referenceMax = try c.decodeIfPresent(Double.self, forKey: .referenceMax) ?? d.referenceMax
    }

    /// Encodes every field (an explicit null for a disabled ramp).
    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(thresholdDB, forKey: .thresholdDB)
        try c.encode(marginOctaves, forKey: .marginOctaves)
        try c.encode(maxGainDB, forKey: .maxGainDB)
        try c.encode(rampDBPerOctave, forKey: .rampDBPerOctave)
        try c.encode(unverifiedEdgeOctaves, forKey: .unverifiedEdgeOctaves)
        try c.encode(referenceMin, forKey: .referenceMin)
        try c.encode(referenceMax, forKey: .referenceMax)
    }
}

/// All parameters of a PEQ auto-fit. Gains are in dB; `maxCutDB` is a positive magnitude.
public struct FitConfig: Codable, Equatable, Sendable {
    /// Lower edge of the correction band (Hz).
    public var fmin: Double
    /// Upper edge of the correction band (Hz).
    public var fmax: Double
    /// Maximum number of filters.
    public var maxFilters: Int
    /// Maximum boost per filter (dB, ≥ 0).
    public var maxBoostDB: Double
    /// Maximum cut per filter (dB, ≥ 0, a magnitude).
    public var maxCutDB: Double
    /// Minimum Q for peaking filters.
    public var minQ: Double
    /// Maximum Q for peaking filters.
    public var maxQ: Double
    /// Minimum Q for shelving filters (RBJ Q form; 0.707 is the steepest without overshoot).
    public var shelfMinQ: Double
    /// Maximum Q for shelving filters.
    public var shelfMaxQ: Double
    /// Filter kinds the fitter may use. Supported: `.peaking`, `.lowShelf`, `.highShelf`, `.tilt` (T77: at most one
    /// broad tilt, Q 0.3–0.6, half its gain held to the per-filter boost and cut limits on either side of the pivot;
    /// off in every preset — add it to turn it on).
    public var allowedKinds: [PEQFilter.Kind]
    /// Smoothing applied to the measurement before fitting.
    public var smoothing: FitSmoothing
    /// Sample rate the filters are designed for (Hz).
    public var sampleRate: Double
    /// Resolution of the log-frequency fit grid.
    public var gridPointsPerOctave: Double
    /// Level alignment of target vs measurement.
    public var levelAlignment: LevelAlignment
    /// Optional transition-frequency limits (room mode: gentle or no correction above Schroeder).
    public var transition: TransitionLimits?
    /// Optional null (narrow deep dip) protection.
    public var nullProtection: NullProtection?
    /// Optional roll-off protection at the band edges.
    public var rolloffProtection: RolloffProtection?
    /// Optional limit on the cascade's total maximum gain (dB) anywhere in the audio band.
    public var maxTotalBoostDB: Double?
    /// Extra safety margin (dB, ≥ 0) applied when computing the preamp (see
    /// `PEQFitter.preamp(for:sampleRate:marginDB:)` for the method and its limit).
    public var preampMarginDB: Double
    /// Stop adding filters once the weighted RMS error falls below this (dB).
    public var stopResidualDB: Double
    /// Filters with |gain| below this (dB) are pruned.
    public var minFilterGainDB: Double

    /// Creates a configuration; defaults are a generic peaking-only fit (see `.room`, `.headphone`).
    public init(fmin: Double = 20, fmax: Double = 20_000, maxFilters: Int = 10,
                maxBoostDB: Double = 6, maxCutDB: Double = 12,
                minQ: Double = 0.5, maxQ: Double = 10, shelfMinQ: Double = 0.5, shelfMaxQ: Double = 0.9,
                allowedKinds: [PEQFilter.Kind] = [.peaking],
                smoothing: FitSmoothing = .fractionalOctave(12), sampleRate: Double = 48_000,
                gridPointsPerOctave: Double = 24,
                levelAlignment: LevelAlignment = .mean(fmin: 200, fmax: 2000),
                transition: TransitionLimits? = nil, nullProtection: NullProtection? = nil,
                rolloffProtection: RolloffProtection? = nil, maxTotalBoostDB: Double? = nil,
                preampMarginDB: Double = 0.5, stopResidualDB: Double = 0.2, minFilterGainDB: Double = 0.25) {
        self.fmin = fmin; self.fmax = fmax; self.maxFilters = maxFilters
        self.maxBoostDB = maxBoostDB; self.maxCutDB = maxCutDB
        self.minQ = minQ; self.maxQ = maxQ; self.shelfMinQ = shelfMinQ; self.shelfMaxQ = shelfMaxQ
        self.allowedKinds = allowedKinds; self.smoothing = smoothing; self.sampleRate = sampleRate
        self.gridPointsPerOctave = gridPointsPerOctave; self.levelAlignment = levelAlignment
        self.transition = transition; self.nullProtection = nullProtection
        self.rolloffProtection = rolloffProtection; self.maxTotalBoostDB = maxTotalBoostDB
        self.preampMarginDB = preampMarginDB; self.stopResidualDB = stopResidualDB
        self.minFilterGainDB = minFilterGainDB
    }

    /// This configuration with the correction band narrowed to `range` (intersected with the
    /// current `fmin...fmax`), e.g. a measurement's trustworthy band
    /// (`MPMeasure.QualityReport.usableRange`): noise-limited parts of a measurement must not be
    /// "corrected". When `range` does not overlap the current band the result has `fmin == fmax`
    /// and `PEQFitter.fit` returns no filters with a warning.
    public func restricted(to range: ClosedRange<Double>) -> FitConfig {
        var c = self
        let lo = max(fmin, range.lowerBound), hi = min(fmax, range.upperBound)
        if hi >= lo { c.fmin = lo; c.fmax = hi } else { c.fmin = lo; c.fmax = lo }
        return c
    }

    /// Loudspeakers in a room: peaking filters only, cut-biased (max +3 / −15 dB), Q 0.5–10,
    /// 1/12-oct smoothing, mean level alignment over 200 Hz–2 kHz, only gentle broad cuts above a
    /// 300 Hz transition, narrow nulls (< 1/3 oct, ≥ 6 dB) never boosted, no realised boost at or
    /// below the measured −3 dB roll-off corner (+1/12 oct, then ≤ 18 dB/oct) nor in the bottom
    /// 1/6 octave when the measurement does not reach below the band, total boost ≤ 6 dB.
    public static let room = FitConfig(
        fmin: 20, fmax: 20_000, maxFilters: 10, maxBoostDB: 3, maxCutDB: 15,
        minQ: 0.5, maxQ: 10, allowedKinds: [.peaking], smoothing: .fractionalOctave(12),
        levelAlignment: .mean(fmin: 200, fmax: 2000),
        transition: TransitionLimits(frequency: 300, maxBoostDB: 0, maxCutDB: 3, maxQ: 1.5,
                                     errorSmoothingOctaves: 1.0 / 3),
        nullProtection: NullProtection(maxWidthOctaves: 1.0 / 3, minDepthDB: 6, maxBoostDB: 0),
        rolloffProtection: RolloffProtection(thresholdDB: 3, marginOctaves: 1.0 / 12, maxGainDB: 0,
                                             rampDBPerOctave: 18, unverifiedEdgeOctaves: 1.0 / 6),
        maxTotalBoostDB: 6, preampMarginDB: 0.5, stopResidualDB: 0.5, minFilterGainDB: 0.3)

    /// Headphones fitted to a headphone target (AutoEq-like): peaking plus low/high shelves,
    /// ±12 dB, Q 0.3–6, 20 Hz–16 kHz, 1/12-oct smoothing, mean alignment over 200 Hz–2 kHz,
    /// narrow (< 1/6 oct) deep notches not boosted.
    public static let headphone = FitConfig(
        fmin: 20, fmax: 16_000, maxFilters: 10, maxBoostDB: 12, maxCutDB: 12,
        minQ: 0.3, maxQ: 6, shelfMinQ: 0.4, shelfMaxQ: 0.9,
        allowedKinds: [.peaking, .lowShelf, .highShelf], smoothing: .fractionalOctave(12),
        levelAlignment: .mean(fmin: 200, fmax: 2000),
        transition: nil,
        nullProtection: NullProtection(maxWidthOctaves: 1.0 / 6, minDepthDB: 8, maxBoostDB: 0),
        rolloffProtection: nil, maxTotalBoostDB: 12, preampMarginDB: 0.5,
        stopResidualDB: 0.2, minFilterGainDB: 0.25)
}

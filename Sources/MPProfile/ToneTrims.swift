import Foundation
import MPCore

// T35: preference ("tone") trims. Two shelves and a tilt layered on top of a profile's fitted correction, applied live and
// stored per profile, never part of a fit: retargeting (T28) replaces the fitted filters and keeps the trims.
//
// * Bass: low shelf at 160 Hz, Q 0.71, ±6 dB.
// * Treble: high shelf at 2.5 kHz, Q 0.71, ±3 dB. A shelf this low acts like a gentle tilt of the top two octaves
//   and a half (half its gain at 2.5 kHz, full gain from ~8 kHz) rather than an "air" control.
// * Tilt: one tilt filter (T77) pivoting at 1 kHz, Q 0.4, ±6 dB from the low end to the high end (positive =
//   brighter): ∓3 dB below the pivot, ±3 dB above, 0 dB at 1 kHz. Once the preamp has taken the headroom, a darker
//   tilt is a treble cut with the bass where it was, so it needs no roll-off protection.
//
// The effective EQ the engine plays and the exports write = fitted filters + trim shelves, with the preamp lowered
// by exactly the extra headroom the shelves need (`ToneTrimComposer.effective`), so the result never clips more
// than the fitted correction did. A bass cut never raises the preamp (turning bass down must not turn the rest up).

/// Per-profile bass/treble/tilt trims (JSON key `trims` in a profile; absent = zero).
public struct ToneTrims: Codable, Equatable, Sendable {
    /// Bass shelf gain, dB (clamped to `bassRange`).
    public var bassDB: Double { didSet { bassDB = Self.clamp(bassDB, Self.bassRange) } }
    /// Treble shelf gain, dB (clamped to `trebleRange`).
    public var trebleDB: Double { didSet { trebleDB = Self.clamp(trebleDB, Self.trebleRange) } }
    /// Tilt gain, dB: total change from the low end to the high end, positive = brighter (clamped to `tiltRange`).
    public var tiltDB: Double { didSet { tiltDB = Self.clamp(tiltDB, Self.tiltRange) } }
    /// Upper edge (Hz) of the profile's protected low roll-off region (`MPFit.FitRegion` `.rolloffLow` /
    /// `.edgeGuardLow`, from the stored measurement) when the trims were set; nil = none known (imports, profiles
    /// without a measurement). A positive bass trim is kept out of this region (see `ToneTrimComposer.shelves`).
    /// It depends only on the measurement, never on the target, so it stays valid across retargets.
    public var bassProtectionEdgeHz: Double?

    public static let bassRange: ClosedRange<Double> = -6...6
    public static let trebleRange: ClosedRange<Double> = -3...3
    public static let tiltRange: ClosedRange<Double> = -6...6
    /// Bass low shelf corner (Hz) and Q.
    public static let bassFrequency = 160.0
    public static let bassQ = 0.71
    /// Treble high shelf corner (Hz) and Q.
    public static let trebleFrequency = 2_500.0
    public static let trebleQ = 0.71
    /// Tilt pivot (Hz) and Q.
    public static let tiltFrequency = 1_000.0
    public static let tiltQ = 0.4
    /// Most a positive bass trim may raise the response inside the protected roll-off region, dB.
    public static let rolloffAllowanceDB = 1.0

    public static let zero = ToneTrims()

    public init(bassDB: Double = 0, trebleDB: Double = 0, bassProtectionEdgeHz: Double? = nil) {
        self.init(bassDB: bassDB, trebleDB: trebleDB, tiltDB: 0, bassProtectionEdgeHz: bassProtectionEdgeHz)
    }

    /// With a tilt. `tiltDB` has no default so that calls without it keep resolving to the initializer above.
    public init(bassDB: Double = 0, trebleDB: Double = 0, tiltDB: Double, bassProtectionEdgeHz: Double? = nil) {
        self.bassDB = Self.clamp(bassDB, Self.bassRange)
        self.trebleDB = Self.clamp(trebleDB, Self.trebleRange)
        self.tiltDB = Self.clamp(tiltDB, Self.tiltRange)
        self.bassProtectionEdgeHz = bassProtectionEdgeHz.flatMap { $0.isFinite && $0 > 0 ? $0 : nil }
    }

    /// Every gain is 0: the trims change nothing.
    public var isZero: Bool { bassDB == 0 && trebleDB == 0 && tiltDB == 0 }

    /// The same gains with the protection edge replaced.
    public func withProtectionEdge(_ hz: Double?) -> ToneTrims { 
        ToneTrims(bassDB: bassDB, trebleDB: trebleDB, tiltDB: tiltDB, bassProtectionEdgeHz: hz)
    }

    static func clamp(_ v: Double, _ r: ClosedRange<Double>) -> Double {
        guard v.isFinite else { return 0 }
        return min(max(v, r.lowerBound), r.upperBound)
    }

    private enum CodingKeys: String, CodingKey { case bassDB, trebleDB, tiltDB, bassProtectionEdgeHz }

    /// Lenient: missing gains are 0, out-of-range gains are clamped.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(bassDB: try c.decodeIfPresent(Double.self, forKey: .bassDB) ?? 0,
                  trebleDB: try c.decodeIfPresent(Double.self, forKey: .trebleDB) ?? 0,
                  tiltDB: try c.decodeIfPresent(Double.self, forKey: .tiltDB) ?? 0,
                  bassProtectionEdgeHz: try c.decodeIfPresent(Double.self, forKey: .bassProtectionEdgeHz))
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(bassDB, forKey: .bassDB)
        try c.encode(trebleDB, forKey: .trebleDB)
        if tiltDB != 0 { try c.encode(tiltDB, forKey: .tiltDB) }
        try c.encodeIfPresent(bassProtectionEdgeHz, forKey: .bassProtectionEdgeHz)
    }
}

/// Builds the trim shelves and composes them onto an EQ (pure functions).
public enum ToneTrimComposer {
    /// Preamp (dB, ≤ 0) a filter cascade needs to stay below full scale. The app and `mpcal` pass
    /// `MPFit.PEQFitter.preamp(for:sampleRate:)`; `steadyStateHeadroom(sampleRate:)` is the dependency-free fallback.
    public typealias Headroom = ([PEQFilter]) -> Double

    /// The shelves for a set of trims and what the roll-off protection did to the bass.
    public struct Shelves: Equatable, Sendable {
        /// Filters to append after the fitted EQ (empty for zero trims).
        public var filters: [PEQFilter]
        /// A positive bass trim was kept out of the protected roll-off region (a cancelling shelf was added).
        public var bassLimitedByRolloff: Bool
        /// Largest boost (dB) the bass part actually adds between 20 and 500 Hz (= `bassDB` for an unlimited boost).
        public var deliveredBassDB: Double
        /// One line for the UI when the bass was limited, nil otherwise.
        public var note: String?
    }

    /// Grid the roll-off check and the delivered-boost figure use.
    static let checkSampleRate = 48_000.0

    /// The trim filters: a low shelf (`bassDB`, 160 Hz), a high shelf (`trebleDB`, 2.5 kHz) and a tilt (`tiltDB`,
    /// 1 kHz), zero-gain ones left out. With a protected low roll-off edge E and a positive bass trim, a second low shelf of −`bassDB` is added at
    /// the lowest corner in [E, 160 Hz] that holds the trim's own gain at or below `rolloffAllowanceDB` everywhere
    /// below E: the boost then fades out above the speaker's natural roll-off instead of feeding it (the same rule the
    /// fitter applies to its own boosts, T32). When E is at or above the bass corner nothing of the boost is left and
    /// the bass shelf is dropped.
    public static func shelves(for trims: ToneTrims) -> Shelves {
        var filters: [PEQFilter] = []
        var limited = false
        var delivered = trims.bassDB
        var note: String?
        if trims.bassDB != 0 {
            let bass = PEQFilter(kind: .lowShelf, frequency: ToneTrims.bassFrequency, gainDB: trims.bassDB, q: ToneTrims.bassQ)
            if trims.bassDB > 0, let edge = trims.bassProtectionEdgeHz,
               maxGain([bass], in: lowCheckGrid(edge)) > ToneTrims.rolloffAllowanceDB {
                limited = true
                if let fc = cancellingCorner(gainDB: trims.bassDB, edge: edge) {
                    let cancel = PEQFilter(kind: .lowShelf, frequency: fc, gainDB: -trims.bassDB, q: ToneTrims.bassQ)
                    filters += [bass, cancel]
                    delivered = maxGain([bass, cancel], in: FrequencyGrid.logSpaced(fmin: 20, fmax: 500, pointsPerOctave: 48))
                } else {
                    delivered = 0
                }
                note = String(format: "Bass boost kept above %@ (the speaker's natural roll-off): adds up to %.1f dB.",
                              hzText(edge), delivered)
            } else {
                filters.append(bass)
            }
        }
        if trims.trebleDB != 0 {
            filters.append(PEQFilter(kind: .highShelf, frequency: ToneTrims.trebleFrequency, gainDB: trims.trebleDB, q: ToneTrims.trebleQ))
        }
        if trims.tiltDB != 0 {
            filters.append(PEQFilter(kind: .tilt, frequency: ToneTrims.tiltFrequency, gainDB: trims.tiltDB, q: ToneTrims.tiltQ))
        }
        return Shelves(filters: filters, bassLimitedByRolloff: limited, deliveredBassDB: delivered, note: note)
    }

    /// `eq` followed by `shelves`, with the preamp lowered by the extra headroom the shelves need:
    /// `preamp − max(0, headroom(fitted) − headroom(fitted + shelves))`. Empty `shelves` return `eq` unchanged.
    public static func effective(_ eq: EQSettings, shelves: [PEQFilter], headroom: Headroom) -> EQSettings {
        guard !shelves.isEmpty else { return eq }
        let combined = eq.filters + shelves
        let before = headroom(eq.filters), after = headroom(combined)
        let extra = (before - after).isFinite ? max(0, before - after) : 0
        return EQSettings(preampDB: eq.preampDB - extra, filters: combined)
    }

    /// Fallback headroom without MPFit: −max(0, steady-state peak of the cascade on a 1/48-octave grid from 2 Hz to
    /// Nyquist). It ignores transient (sweep) overshoot, which MPFit's helper also covers; used only by the codecs
    /// when a caller exports a profile with trims it has not composed itself.
    public static func steadyStateHeadroom(sampleRate: Double = 48_000) -> Headroom {
        { filters in
            let active = filters.filter(\.enabled)
            guard !active.isEmpty, sampleRate > 0 else { return 0 }
            let grid = FrequencyGrid.logSpaced(fmin: 2, fmax: 0.499 * sampleRate, pointsPerOctave: 48)
            let peak = FilterCascade.response(filters: active, frequencies: grid, sampleRate: sampleRate).magnitudeDB.max() ?? 0
            return min(0, -peak)
        }
    }

    // MARK: Roll-off helpers

    static func lowCheckGrid(_ edge: Double) -> [Double] {
        FrequencyGrid.logSpaced(fmin: max(2, edge / 16), fmax: edge, pointsPerOctave: 48)
    }

    static func maxGain(_ filters: [PEQFilter], in grid: [Double]) -> Double {
        FilterCascade.response(filters: filters, frequencies: grid, sampleRate: checkSampleRate).magnitudeDB.max() ?? 0
    }

    /// Lowest cancelling-shelf corner in [edge, bass corner) that satisfies the allowance (bisection on log f; the
    /// gain below the edge falls monotonically as the corner rises). nil = the boost cannot survive (edge too high).
    static func cancellingCorner(gainDB g: Double, edge: Double) -> Double? {
        let fb = ToneTrims.bassFrequency
        guard edge < fb * 0.97 else { return nil }
        let grid = lowCheckGrid(edge)
        let bass = PEQFilter(kind: .lowShelf, frequency: fb, gainDB: g, q: ToneTrims.bassQ)
        func ok(_ fc: Double) -> Bool {
            maxGain([bass, PEQFilter(kind: .lowShelf, frequency: fc, gainDB: -g, q: ToneTrims.bassQ)], in: grid)
                <= ToneTrims.rolloffAllowanceDB
        }
        var lo = log(edge), hi = log(fb)
        if ok(edge) { return edge }
        for _ in 0..<40 {
            let mid = (lo + hi) / 2
            if ok(exp(mid)) { hi = mid } else { lo = mid }
        }
        let fc = exp(hi)
        return fc >= fb * 0.97 ? nil : (fc * 10).rounded() / 10
    }

    static func hzText(_ f: Double) -> String {
        f >= 1000 ? String(format: "%.1f kHz", f / 1000) : String(format: "%.0f Hz", f)
    }
}

extension Profile {
    /// The trim shelves for this profile's trims (empty when zero).
    public var trimShelves: ToneTrimComposer.Shelves { ToneTrimComposer.shelves(for: trims) }

    /// The profile as played: every channel's EQ (base and overrides) = fitted EQ + trim shelves with the preamp
    /// recomputed by `headroom`, trims reset to zero (so applying it again is a no-op). Zero trims return `self`
    /// unchanged (exact no-op). Identity, target, measurements and fits are kept; this is a render/export copy,
    /// never what the store saves.
    public func applyingTrims(headroom: ToneTrimComposer.Headroom) -> Profile {
        guard !trims.isZero else { return self }
        let shelves = trimShelves.filters
        var p = self
        p.trims = .zero
        guard !shelves.isEmpty else { return p }
        p.baseEQ = ToneTrimComposer.effective(baseEQ, shelves: shelves, headroom: headroom)
        if var o = channelOverrides {
            o.left = o.left.map { ToneTrimComposer.effective($0, shelves: shelves, headroom: headroom) }
            o.right = o.right.map { ToneTrimComposer.effective($0, shelves: shelves, headroom: headroom) }
            p.channelOverrides = o
        }
        return p
    }

    /// `applyingTrims` with the dependency-free steady-state headroom at the recipe's sample rate (48 kHz without one).
    /// What the codecs export when handed a profile whose trims were not composed by the caller.
    public var trimsAppliedForExport: Profile {
        applyingTrims(headroom: ToneTrimComposer.steadyStateHeadroom(sampleRate: fitRecipe?.sampleRate ?? 48_000))
    }
}

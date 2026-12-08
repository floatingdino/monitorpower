import Foundation
import MPCore

/// T51: spans inside the band that the fit left below the target because a boost limit was used up there.
///
/// The rule (pure, see ``PEQFitter/boostLimitedRegions(measurement:alignedTarget:predicted:filters:config:)``), on a
/// 1/48-octave grid over the correction band:
///
/// - **Shortfall** `S(f) = alignedTarget(f) − predicted(f)`. Only `S > boostLimitedThresholdDB` (1 dB) counts: the
///   response is still clearly *below* the target. A residual peak (`S < 0`) is never marked — cuts have their own,
///   much wider limits — and a residual under 1 dB is within the repeatability of a re-measurement.
/// - **Allowance** `A(f)`: the smallest boost the constraints allow at `f` — `FitConfig.maxBoostDB` (per filter; the
///   fitter does not stack near-duplicate boosts, so it is the practical limit at one frequency — unless overlapping
///   boosts already realise more than it there, in which case the remaining constraints decide), `maxTotalBoostDB`,
///   the roll-off protection's ceiling (`maxGainDB`, then rising by `rampDBPerOctave` above the margin),
///   `NullProtection.maxBoostDB` around a protected null. `TransitionLimits.maxBoostDB` is deliberately *not* an
///   allowance: above the room transition the preset makes only gentle broad changes by design, and treating every
///   treble dip there as boost-limited would hide real problems (speaker or mic placement) from the verdict. The
///   constraint giving the minimum is the region's `boostLimit` (taken at the worst point; next to a roll-off where
///   the ramp binds, the ramp).
/// - **Explained by the limit** at `f`: with `B(f)` the realised boost of the correction (cascade gain, preamp
///   excluded), the allowance left unused `A(f) − B(f)` is at most `max(boostLimitedSlackDB, boostLimitedUnusedFraction
///   × S(f))` (0.5 dB, or a quarter of the shortfall). Equivalently: the allowance is used up (within 0.5 dB), or at
///   least three quarters of the shortfall would remain even with the whole allowance used (`target need − A ≥ ¾ S`),
///   i.e. the allowed boost is well below what the target needs. The fraction matters in the roll-off ramp zone, where
///   no peaking filter can follow an 18 dB/oct ceiling exactly; a fit that leaves half the allowance unused does not
///   qualify. Points within the bandwidth (own gain ≥ half its peak) of a boost filter that is itself limited — at
///   its per-filter limit within 0.1 dB (the transition's for a filter centred above it), or with a qualifying point
///   inside that bandwidth — qualify too: a single pinned filter cannot shape its skirts further.
///
/// Points with `S > 1 dB` that are exhausted, outside every protection region, form the spans; spans less than
/// `boostLimitedMergeOctaves` apart (and not separated by a protection) merge, spans narrower than
/// `boostLimitedMinimumOctaves` are dropped, and an edge next to a protection snaps to that region's edge so the list
/// stays non-overlapping. Because an exhausted point with `S > 1 dB` means the target needed more than `A(f)`, this
/// is the "allowed boost lower than what the target needs" case; a span where the fit simply left boost unused
/// (more than a quarter of the shortfall, and no limited filter covering it) stays assessable, so a poor fit still
/// fails.
///
/// The roll-off ramp zone (just above a protected roll-off, where boost may only fade in) is covered by this reason
/// rather than by widening the roll-off region: the roll-off regions depend only on the measurement (so
/// `PEQFitter.regions(measurement:config:)`, `rolloffProtectedBelowHz` and the tone-trim protection edge stay as they
/// were), while how far the ramp falls short depends on the target.
extension PEQFitter {
    /// Shortfall below the target (dB) beyond which an exhausted point counts as boost-limited.
    public static let boostLimitedThresholdDB = 1.0
    /// How close (dB) the realised boost must come to the allowance for the allowance to count as used up.
    public static let boostLimitedSlackDB = 0.5
    /// Unused allowance tolerated as a fraction of the shortfall (see the rule above).
    public static let boostLimitedUnusedFraction = 0.25
    /// A filter within this much (dB) of its per-filter boost limit counts as pinned at the limit.
    public static let boostLimitedPinnedDB = 0.1
    /// Narrowest boost-limited region reported (octaves).
    public static let boostLimitedMinimumOctaves = 1.0 / 12
    /// Boost-limited spans closer than this (octaves) merge into one region.
    public static let boostLimitedMergeOctaves = 1.0 / 12

    /// The `.boostLimited` regions for a fitted correction (pure, deterministic): see the rule above.
    ///
    /// - Parameters:
    ///   - measurement: the raw measurement the fit used (for the band and the roll-off / null protections).
    ///   - alignedTarget: the level-aligned target (`FitResult.alignedTarget`).
    ///   - predicted: the response after the correction (`FitResult.predicted`, or a re-measurement through it).
    ///   - filters: the correction's filters (`FitResult.filters`).
    ///   - config: the configuration of the fit.
    /// - Returns: regions sorted by `lowHz`, not overlapping the protections `regions(measurement:config:)` reports.
    ///   These need the fit (the target and the realised boost), so they appear only on `FitResult.regions`, never on
    ///   `regions(measurement:config:)`.
    public static func boostLimitedRegions(measurement: FrequencyResponse, alignedTarget: FrequencyResponse,
                                           predicted: FrequencyResponse, filters: [PEQFilter],
                                           config: FitConfig) -> [FitRegion] {
        guard let mr = measurement.range, config.sampleRate > 0 else { return [] }
        let lo = max(config.fmin, mr.lowerBound)
        let hi = min(config.fmax, mr.upperBound, 0.45 * config.sampleRate)
        guard hi > lo * 1.1 else { return [] }
        var rolloff = RolloffRegions()
        if let rp = config.rolloffProtection, FrequencyGrid.logSpaced(fmin: lo, fmax: hi,
                                                                     pointsPerOctave: max(config.gridPointsPerOctave, 1)).count > 2 {
            rolloff = detectProtectedRolloff(measurement: measurement, band: lo...hi, config: config, protection: rp)
        }
        let nulls = config.nullProtection.map {
            protectedNullRanges(measurement: measurement, band: lo...hi, config: config, protection: $0)
        } ?? []
        let protected = buildRegions(band: lo...hi, config: config, rolloff: rolloff, nulls: nulls)
        return boostLimitedRegions(band: lo...hi, alignedTarget: alignedTarget, predicted: predicted, filters: filters,
                                   config: config, rolloff: rolloff, nulls: nulls.map(\.range), protected: protected)
    }

    /// The allowed boost (dB) at `f` and the constraint that sets it.
    /// `realised` is the correction's boost at `f`: where overlapping boosts already exceed the per-filter limit,
    /// that limit does not bind and the other constraints decide.
    static func boostAllowance(at f: Double, realised: Double, config: FitConfig, rolloff: RolloffRegions,
                               nulls: [ClosedRange<Double>]) -> (db: Double, limit: FitRegion.BoostLimit) {
        var a = (db: Double.infinity, limit: FitRegion.BoostLimit.total)
        if realised <= max(config.maxBoostDB, 0) + boostLimitedSlackDB { a = (max(config.maxBoostDB, 0), .perFilter) }
        if let t = config.maxTotalBoostDB, t < a.db { a = (t, .total) }
        if let rp = config.rolloffProtection {
            let c = rolloff.ceiling(at: f, protection: rp)
            if c.isFinite, c < a.db { a = (c, .rolloffRamp) }
        }
        if let np = config.nullProtection, np.maxBoostDB < a.db, nulls.contains(where: { $0.contains(f) }) {
            a = (np.maxBoostDB, .null)
        }
        return a
    }

    static func boostLimitedRegions(band: ClosedRange<Double>, alignedTarget: FrequencyResponse,
                                    predicted: FrequencyResponse, filters: [PEQFilter], config: FitConfig,
                                    rolloff: RolloffRegions, nulls: [ClosedRange<Double>],
                                    protected: [FitRegion]) -> [FitRegion] {
        let lo = band.lowerBound, hi = band.upperBound
        let fs = config.sampleRate
        guard hi > lo, fs > 0, alignedTarget.count > 0, predicted.count > 0 else { return [] }
        let g = FrequencyGrid.logSpaced(fmin: lo, fmax: hi, pointsPerOctave: 48)
        let n = g.count
        guard n > 2 else { return [] }
        let shortfall = g.map { f -> Double in
            guard let t = alignedTarget.magnitude(at: f), let p = predicted.magnitude(at: f), t.isFinite, p.isFinite else { return 0 }
            return t - p
        }
        // A tilt (T77) is not a boost centred on its frequency: its pinned-ness is not judged here.
        let boosts = filters.filter { $0.enabled && $0.gainDB > 0 && $0.kind != .tilt }
        let active = filters.filter(\.enabled)
        let cascade = active.isEmpty ? [Double](repeating: 0, count: n)
                                     : FilterCascade.response(filters: active, frequencies: g, sampleRate: fs).magnitudeDB
        let allowance = (0..<n).map { boostAllowance(at: g[$0], realised: cascade[$0], config: config, rolloff: rolloff, nulls: nulls) }
        let pointwise = (0..<n).map { i in
            allowance[i].db - cascade[i] <= max(boostLimitedSlackDB, boostLimitedUnusedFraction * shortfall[i])
        }

        // Boost filters that are themselves limited, and the points within their bandwidth.
        var covered = [Bool](repeating: false, count: n)
        for f in boosts {
            let own = FilterCascade.response(filters: [f], frequencies: g, sampleRate: fs).magnitudeDB
            let inBW = (0..<n).filter { own[$0] >= f.gainDB / 2 }
            var cap = max(config.maxBoostDB, 0)
            if let tr = config.transition, f.frequency > tr.frequency { cap = min(cap, tr.maxBoostDB) }
            let pinned = f.gainDB >= cap - boostLimitedPinnedDB || inBW.contains { pointwise[$0] }
            if pinned { for i in inBW { covered[i] = true } }
        }

        func protection(containing f: Double) -> FitRegion? {
            protected.first { !$0.isOutsideBand && $0.lowHz <= f && f <= $0.highHz }
        }
        let mark = (0..<n).map { i in
            shortfall[i] > boostLimitedThresholdDB && (pointwise[i] || covered[i]) && protection(containing: g[i]) == nil
        }

        // Contiguous runs, merged across small gaps that are not protections.
        var runs = [ClosedRange<Int>]()
        var i = 0
        while i < n {
            guard mark[i] else { i += 1; continue }
            var j = i
            while j + 1 < n, mark[j + 1] { j += 1 }
            if let last = runs.last, log2(g[i] / g[last.upperBound]) < boostLimitedMergeOctaves,
               !((last.upperBound + 1)..<i).contains(where: { protection(containing: g[$0]) != nil }) {
                runs[runs.count - 1] = last.lowerBound...j
            } else {
                runs.append(i...j)
            }
            i = j + 1
        }

        var out = [FitRegion]()
        for r in runs {
            let a = r.lowerBound, b = r.upperBound
            var low = a == 0 ? lo : (g[a - 1] * g[a]).squareRoot()
            var high = b == n - 1 ? hi : (g[b] * g[b + 1]).squareRoot()
            // Snap to an adjacent protection so the regions tile without gaps or overlaps.
            if a > 0, let p = protection(containing: g[a - 1]) { low = min(max(p.highHz, g[a - 1]), g[a]) }
            if b < n - 1, let p = protection(containing: g[b + 1]) { high = max(min(p.lowHz, g[b + 1]), g[b]) }
            guard high > low, log2(high / low) >= boostLimitedMinimumOctaves - 1e-9 else { continue }
            let worst = r.max { shortfall[$0] != shortfall[$1] ? shortfall[$0] < shortfall[$1] : $0 > $1 } ?? a
            let applied = max(r.map { cascade[$0] }.max() ?? 0, 0)
            // Right next to a roll-off / edge guard where the ramp binds somewhere in the span, the ramp is the
            // reason the span is short (the per-filter limit only takes over further in).
            var limit = allowance[worst].limit, limitDB = allowance[worst].db
            let besideRolloff = [a > 0 ? protection(containing: g[a - 1]) : nil, b < n - 1 ? protection(containing: g[b + 1]) : nil]
                .contains { [.rolloffLow, .edgeGuardLow, .rolloffHigh, .edgeGuardHigh].contains($0?.reason) }
            if besideRolloff, let k = r.first(where: { allowance[$0].limit == .rolloffRamp && (pointwise[$0] || covered[$0]) }) {
                limit = .rolloffRamp; limitDB = allowance[k].db
            }
            out.append(FitRegion(reason: .boostLimited, lowHz: low, highHz: high, frequencyHz: g[worst],
                                 boostLimit: limit, boostLimitDB: limitDB,
                                 shortfallDB: shortfall[worst], appliedBoostDB: applied))
        }
        return out
    }
}

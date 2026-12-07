import Foundation
import MPCore

/// Automatic parametric-EQ fitting of a measured response to a target.
///
/// Algorithm (`fit`):
/// 1. The measurement is smoothed (`FitConfig.smoothing`) and both curves are resampled onto a
///    log grid spanning the correction band (intersected with the measurement range and Nyquist).
/// 2. The target is level-aligned (`FitConfig.levelAlignment`); the desired correction is
///    `alignedTarget − smoothedMeasurement`, then shaped by the protections: above the transition
///    frequency it is broadened (or zeroed), and inside detected nulls / edge roll-offs it is
///    clamped so they are never boosted. Roll-offs are detected from the measurement's own shape
///    (`RolloffProtection`), and inside them the *realised* cascade gain is constrained as well.
/// 3. Filters are placed greedily at the largest weighted error region (initial gain/Q from the
///    region's height and half-height width; shelves are tried at band edges when allowed, and one broad
///    tilt from the residual's overall slope when `.tilt` is allowed (T77)), each
///    addition followed by joint bounded Levenberg–Marquardt refinement of all filters over
///    (log f, gain, log Q) minimising RMS dB error. Negligible or redundant filters are pruned
///    and near-duplicates (same kind, nearly the same centre and Q) merged — and never generated.
/// 4. The roll-off ceiling and total-boost limit are enforced exactly, the preamp computed from
///    max(steady-state cascade peak up to Nyquist, full-scale sweep peak) (see `preamp(for:…)`),
///    and before/after statistics reported; the prediction is smooth(measurement + filters).
///
/// The procedure is deterministic: identical inputs give bit-identical results.
public enum PEQFitter {
    /// Fits a PEQ correction that moves `measurement` towards `target`.
    ///
    /// - Parameters:
    ///   - measurement: measured magnitude response (any grid, any absolute level).
    ///   - target: target curve (any grid; extended with constant edges where it is shorter).
    ///   - config: constraints and options; see `FitConfig`.
    /// - Returns: filters, preamp, predicted response, error statistics and warnings. Invalid
    ///   input (empty curves, band outside the measurement) yields an empty filter set and a warning.
    public static func fit(measurement: FrequencyResponse, target: FrequencyResponse,
                           config: FitConfig) -> FitResult {
        var warnings = [String]()
        let fs = config.sampleRate
        guard let mr = measurement.range, target.count > 0, fs > 0 else {
            return emptyResult(config: config, warning: "empty measurement or target; nothing fitted")
        }
        let lo = max(config.fmin, mr.lowerBound)
        let hi = min(config.fmax, mr.upperBound, 0.45 * fs)
        guard hi > lo * 1.1 else {
            return emptyResult(config: config, warning: "correction band does not overlap the measurement; nothing fitted")
        }
        if lo > config.fmin * 1.001 || hi < config.fmax * 0.999 {
            warnings.append("correction band limited to \(fmt(lo))–\(fmt(hi)) Hz (measurement range / Nyquist)")
        }

        let smoothed = measurement.smoothed(config.smoothing.smoothing)
        let gridF = FrequencyGrid.logSpaced(fmin: lo, fmax: hi, pointsPerOctave: max(config.gridPointsPerOctave, 1))
        let M = gridF.count
        guard let mRes = smoothed.resampled(to: gridF), let tRes = target.resampled(to: gridF) else {
            return emptyResult(config: config, warning: "could not resample inputs; nothing fitted")
        }
        let m = mRes.magnitudeDB, t = tRes.magnitudeDB

        // Level alignment.
        var offset = 0.0
        switch config.levelAlignment {
        case .none:
            break
        case let .mean(a, b):
            let band = max(a, lo)...max(min(b, hi), max(a, lo))
            if let mm = smoothed.meanLevel(in: band), let tm = target.meanLevel(in: band) {
                offset = mm - tm
            } else {
                warnings.append("level-alignment band does not overlap the data; target used as given")
            }
        case let .cutDominant(a, b, q):
            var e = [Double]()
            for i in 0..<M where gridF[i] >= a && gridF[i] <= b { e.append(t[i] - m[i]) }
            if e.isEmpty { for i in 0..<M { e.append(t[i] - m[i]) } }
            e.sort()
            let qi = Int((min(max(q, 0), 1) * Double(e.count - 1)).rounded(.down))
            offset = -e[qi]
        }

        var d = (0..<M).map { t[$0] + offset - m[$0] }

        // Transition handling.
        if let tr = config.transition {
            if !tr.allowsCorrection {
                for i in 0..<M where gridF[i] > tr.frequency { d[i] = 0 }
            } else if tr.errorSmoothingOctaves > 0 {
                let half = Int((tr.errorSmoothingOctaves / 2 * config.gridPointsPerOctave).rounded())
                let ds = movingAverage(d, halfWidth: half)
                for i in 0..<M where gridF[i] > tr.frequency { d[i] = ds[i] }
            }
        }

        // Roll-off protection (from the measurement's own shape, never the target).
        var gridCeiling: [Double]? = nil
        var extraF = [Double](), extraC = [Double]()
        var rolloff = RolloffRegions()
        // Inside the hard-limited part of a roll-off region the requirement is one-sided ("no
        // boost"); where the target asks for boost there only a tiny weight keeps the problem
        // well-posed, so the optimiser is free to cut there (e.g. to cancel the skirt of a boost
        // placed just above the region).
        var weights = [Double](repeating: 1, count: M)
        if let rp = config.rolloffProtection, M > 2 {
            rolloff = detectProtectedRolloff(measurement: measurement, band: lo...hi, config: config, protection: rp)
            if rolloff.isActive {
                var ceil = [Double](repeating: .infinity, count: M)
                for i in 0..<M {
                    let c = rolloff.ceiling(at: gridF[i], protection: rp)
                    guard c.isFinite else { continue }
                    ceil[i] = c
                    if d[i] > c {
                        d[i] = c
                        if c <= rp.maxGainDB + 1e-9 { weights[i] = 0.05 }
                    }
                }
                gridCeiling = ceil
                // Constraint-only points one octave outside the band: skirts of boosts count too.
                for f in rolloff.outsideGrid(band: lo...hi, sampleRate: fs) {
                    extraF.append(f); extraC.append(rolloff.ceiling(at: f, protection: rp))
                }
            }
            if let corner = rolloff.lowCorner, let end = rolloff.lowEnd {
                warnings.append(rolloff.lowIsEdgeGuard
                    ? "no measurement below \(fmt(lo)) Hz to rule out a roll-off; not boosting below \(fmt(end)) Hz"
                    : "response falls off below \(fmt(corner)) Hz (−\(fmt1(rp.thresholdDB)) dB); not boosting below \(fmt(end)) Hz")
            }
            if let corner = rolloff.highCorner, let start = rolloff.highStart {
                warnings.append(rolloff.highIsEdgeGuard
                    ? "no measurement above \(fmt(hi)) Hz to rule out a roll-off; not boosting above \(fmt(start)) Hz"
                    : "response falls off above \(fmt(corner)) Hz (−\(fmt1(rp.thresholdDB)) dB); not boosting above \(fmt(start)) Hz")
            }
        }

        // Null protection.
        var protectedNulls = [(null: Null, range: ClosedRange<Double>)]()
        if let np = config.nullProtection {
            protectedNulls = protectedNullRanges(measurement: measurement, band: lo...hi, config: config, protection: np)
            for (null, r) in protectedNulls {
                for i in 0..<M where gridF[i] >= r.lowerBound && gridF[i] <= r.upperBound { d[i] = min(d[i], np.maxBoostDB) }
                warnings.append(String(format: "narrow dip at %@ Hz (%.0f dB, %.2f oct) not boosted (likely a null)",
                                       fmt(null.deepest), null.depthDB, null.widthOctaves))
            }
        }
        var regions = buildRegions(band: lo...hi, config: config, rolloff: rolloff, nulls: protectedNulls)

        // Fit.
        let fast = FastGrid(gridF, sampleRate: fs)
        let engine = FitEngine(grid: fast, desired: d, weights: weights, config: config,
                               gridCeiling: gridCeiling, extra: (extraF, extraC))
        var filters = engine.run().map(\.filter)

        // Hard roll-off limit: the optimiser's penalty is soft, so trim residual overshoot.
        if let rp = config.rolloffProtection, rolloff.isActive {
            let check = rolloff.checkGrid(band: lo...hi, sampleRate: fs)
            let ceilings = check.map { rolloff.ceiling(at: $0, protection: rp) }
            if enforceCeiling(&filters, grid: check, ceilings: ceilings, sampleRate: fs) {
                warnings.append("boost reduced so the roll-off region is not boosted")
            }
        }

        // Hard total-boost limit (the optimiser's penalty only sees the fit grid).
        if let limit = config.maxTotalBoostDB {
            var limited = false
            for _ in 0..<30 {
                let g = maxGain(filters: filters, sampleRate: fs).gainDB
                if g <= limit + 0.01 { break }
                limited = true
                let s = limit > 0 ? max(0, min(0.99, limit / g)) : 0
                // A tilt boosts one side whichever its sign (T77): scale it as well.
                for k in filters.indices where filters[k].gainDB > 0 || filters[k].kind == .tilt { filters[k].gainDB *= s }
            }
            filters.removeAll { abs($0.gainDB) < config.minFilterGainDB * 0.5 }
            if limited { warnings.append("boost reduced to respect the \(fmt1(limit)) dB total-boost limit") }
        }

        filters.sort { $0.frequency != $1.frequency ? $0.frequency < $1.frequency : $0.kind.rawValue < $1.kind.rawValue }
        let (gMax, gMaxF) = maxGain(filters: filters, sampleRate: fs)
        let sweep = sweepPeak(filters: filters, sampleRate: fs)
        let margin = max(config.preampMarginDB, 0)
        let preamp = min(0, -(max(gMax, sweep) + margin))
        let steadyPreamp = min(0, -(gMax + margin))

        // Outputs on a display grid over the measurement range.
        let outHi = min(mr.upperBound, 0.499 * fs)
        let outLo = min(mr.lowerBound, outHi / 2)
        let outGrid = FrequencyGrid.logSpaced(fmin: max(outLo, 1e-3), fmax: outHi, pointsPerOctave: 48)
        let smoothedOut = FrequencyResponse(frequencies: outGrid, magnitudeDB: smoothed.resampled(to: outGrid)!.magnitudeDB)
        let alignedTarget = FrequencyResponse(frequencies: outGrid,
                                              magnitudeDB: target.resampled(to: outGrid)!.magnitudeDB.map { $0 + offset })
        let correction = FilterCascade.response(filters: filters, preampDB: preamp, frequencies: outGrid, sampleRate: fs)
        // Prediction = smooth(raw measurement + filters): smoothing does not commute with adding
        // narrow filters, and a re-measurement through the correction is smoothed after the fact.
        let rawCorr = FilterCascade.response(filters: filters, frequencies: measurement.frequencies, sampleRate: fs)
        let rawCorrected = FrequencyResponse(frequencies: measurement.frequencies,
                                             magnitudeDB: zip(measurement.magnitudeDB, rawCorr.magnitudeDB).map { $0 + $1 })
        let predicted = FrequencyResponse(frequencies: outGrid,
                                          magnitudeDB: rawCorrected.smoothed(config.smoothing.smoothing)
                                              .resampled(to: outGrid)!.magnitudeDB)
        // T51: what the boost limits left short (needs the fit, so only here, not in `regions(measurement:config:)`).
        let limited = boostLimitedRegions(band: lo...hi, alignedTarget: alignedTarget, predicted: predicted, filters: filters,
                                          config: config, rolloff: rolloff, nulls: protectedNulls.map(\.range),
                                          protected: regions)
        if !limited.isEmpty {
            regions = (regions + limited).sorted { $0.lowHz != $1.lowHz ? $0.lowHz < $1.lowHz : $0.reason.rawValue < $1.reason.rawValue }
        }
        let before = ErrorStats.compute(response: smoothedOut, target: alignedTarget, band: lo...hi)
        let after = ErrorStats.compute(response: predicted, target: alignedTarget, band: lo...hi)
        let correctableBefore = ErrorStats.compute(response: smoothedOut, target: alignedTarget, band: lo...hi, excluding: regions)
        let correctableAfter = ErrorStats.compute(response: predicted, target: alignedTarget, band: lo...hi, excluding: regions)
        if filters.count >= config.maxFilters, after.rmsDB > max(1, 2 * config.stopResidualDB) {
            warnings.append(String(format: "%.1f dB RMS error remains with all %d filters used", after.rmsDB, filters.count))
        }

        var result = FitResult(filters: filters, preampDB: preamp, maxCascadeGainDB: gMax, maxCascadeGainFrequency: gMaxF,
                               sampleRate: fs, bandMin: lo, bandMax: hi, targetOffsetDB: offset,
                               alignedTarget: alignedTarget, smoothedMeasurement: smoothedOut, correction: correction,
                               predicted: predicted, before: before, after: after, warnings: warnings,
                               sweepPeakDB: sweep, rolloffProtectedBelowHz: rolloff.lowEnd,
                               rolloffProtectedAboveHz: rolloff.highStart, steadyStatePreampDB: steadyPreamp,
                               regions: regions, correctableBefore: correctableBefore, correctableAfter: correctableAfter)
        result.summary = ChangeSummary.make(for: result)
        return result
    }

    /// The regions `fit(measurement:target:config:)` would leave alone for this measurement and
    /// configuration (they depend only on the measurement's shape, the band and the protections,
    /// never on the target). Empty when the band does not overlap the measurement.
    ///
    /// T51: `.boostLimited` regions are not included: whether a boost limit leaves a span short depends on the
    /// target and on the fitted filters, so they appear only on `FitResult.regions` (see
    /// `boostLimitedRegions(measurement:alignedTarget:predicted:filters:config:)`). Callers that judge a fit's
    /// result (the wizard's Verify step, `mpcal verify --regions auto`) take the fit's regions.
    public static func regions(measurement: FrequencyResponse, config: FitConfig) -> [FitRegion] {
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
        return buildRegions(band: lo...hi, config: config, rolloff: rolloff, nulls: nulls)
    }

    /// Roll-off detection as the fit applies it (an HF edge guard is dropped where the transition
    /// limits allow no boost anyway).
    static func detectProtectedRolloff(measurement: FrequencyResponse, band: ClosedRange<Double>, config: FitConfig,
                                       protection rp: RolloffProtection) -> RolloffRegions {
        var rolloff = detectRolloff(measurement: measurement, band: band, protection: rp)
        if rolloff.highIsEdgeGuard, let tr = config.transition, tr.maxBoostDB <= 0,
           let start = rolloff.highStart, start >= tr.frequency {
            rolloff.highStart = nil; rolloff.highCorner = nil; rolloff.highIsEdgeGuard = false
        }
        return rolloff
    }

    /// Detected nulls and the range (null ± margin) in which the fit does not boost.
    static func protectedNullRanges(measurement: FrequencyResponse, band: ClosedRange<Double>, config: FitConfig,
                                    protection np: NullProtection) -> [(null: Null, range: ClosedRange<Double>)] {
        detectNulls(measurement: measurement, band: band, protection: np).map { null in
            let fc = (null.start * null.end).squareRoot()
            let margin = null.widthOctaves / 2 + config.smoothing.smoothing.bandwidthOctaves(at: fc) + 1.0 / 48
            return (null, (null.start * pow(2, -margin))...(null.end * pow(2, margin)))
        }
    }

    /// Structured regions (sorted by low edge) from the protections the fit applied.
    static func buildRegions(band: ClosedRange<Double>, config: FitConfig, rolloff: RolloffRegions,
                             nulls: [(null: Null, range: ClosedRange<Double>)]) -> [FitRegion] {
        let lo = band.lowerBound, hi = band.upperBound
        let audible = FitRegion.audibleRange
        var out = [FitRegion]()
        if lo > audible.lowerBound * 1.01 {
            out.append(FitRegion(reason: .outsideBandLow, lowHz: audible.lowerBound, highHz: lo, frequencyHz: lo))
        }
        if hi < audible.upperBound * 0.97 {
            out.append(FitRegion(reason: .outsideBandHigh, lowHz: hi, highHz: audible.upperBound, frequencyHz: hi))
        }
        if let end = rolloff.lowEnd, end > lo {
            out.append(FitRegion(reason: rolloff.lowIsEdgeGuard ? .edgeGuardLow : .rolloffLow, lowHz: lo, highHz: min(end, hi),
                                 frequencyHz: rolloff.lowIsEdgeGuard ? nil : rolloff.lowCorner))
        }
        if let start = rolloff.highStart, start < hi {
            out.append(FitRegion(reason: rolloff.highIsEdgeGuard ? .edgeGuardHigh : .rolloffHigh, lowHz: max(start, lo), highHz: hi,
                                 frequencyHz: rolloff.highIsEdgeGuard ? nil : rolloff.highCorner))
        }
        if let tr = config.transition, !tr.allowsCorrection, tr.frequency < hi {
            out.append(FitRegion(reason: .aboveTransition, lowHz: max(tr.frequency, lo), highHz: hi, frequencyHz: tr.frequency))
        }
        for (null, r) in nulls {
            let a = max(r.lowerBound, lo), b = min(r.upperBound, hi)
            guard b > a else { continue }
            out.append(FitRegion(reason: .null, lowHz: a, highHz: b, frequencyHz: null.deepest, depthDB: null.depthDB))
        }
        return out.sorted { $0.lowHz != $1.lowHz ? $0.lowHz < $1.lowHz : $0.reason.rawValue < $1.reason.rawValue }
    }

    /// Maximum gain (dB) of the cascade of `filters` anywhere from 2 Hz to Nyquist, and its
    /// frequency. Found on a 1/48-octave grid and refined by golden-section search around the
    /// largest local maxima. Returns (0, 1000) for an empty cascade.
    public static func maxGain(filters: [PEQFilter], sampleRate: Double) -> (gainDB: Double, frequency: Double) {
        let active = filters.filter(\.enabled)
        guard !active.isEmpty else { return (0, 1000) }
        let grid = FastGrid(FrequencyGrid.logSpaced(fmin: 2, fmax: 0.499 * sampleRate, pointsPerOctave: 48),
                            sampleRate: sampleRate)
        var c = [Double](repeating: 0, count: grid.count)
        var tmp = [Double]()
        for f in active {
            grid.responseDB(f, into: &tmp)
            for i in 0..<c.count { c[i] += tmp[i] }
        }
        var peaks = [Int]()
        for i in 0..<c.count {
            let l = i > 0 ? c[i - 1] : -Double.infinity, r = i < c.count - 1 ? c[i + 1] : -Double.infinity
            if c[i] >= l && c[i] >= r { peaks.append(i) }
        }
        peaks.sort { c[$0] != c[$1] ? c[$0] > c[$1] : $0 < $1 }
        func gain(_ lf: Double) -> Double {
            20 * log10(FilterCascade.complexResponse(filters: active, at: exp(lf), sampleRate: sampleRate).magnitude)
        }
        var best = (c[peaks[0]], grid.f[peaks[0]])
        let step = log(2.0) / 48
        let lfMin = log(2.0), lfMax = log(0.499 * sampleRate)
        for p in peaks.prefix(4) {
            var a = max(log(grid.f[p]) - step, lfMin), b = min(log(grid.f[p]) + step, lfMax)
            let phi = (5.0.squareRoot() - 1) / 2
            var x1 = b - phi * (b - a), x2 = a + phi * (b - a)
            var f1 = gain(x1), f2 = gain(x2)
            for _ in 0..<40 {
                if f1 > f2 { b = x2; x2 = x1; f2 = f1; x1 = b - phi * (b - a); f1 = gain(x1) }
                else { a = x1; x1 = x2; f1 = f2; x2 = a + phi * (b - a); f2 = gain(x2) }
            }
            let x = (a + b) / 2, v = gain(x)
            if v > best.0 { best = (v, exp(x)) }
        }
        return best
    }

    /// Preamp (dB, ≤ 0) for a filter set: −(max(steady-state peak, sweep peak) + `marginDB`).
    ///
    /// Method: the larger of two requirements is taken —
    /// - steady state: the cascade's maximum gain anywhere from 2 Hz to Nyquist (`maxGain`), which
    ///   bounds every full-scale sine once filters have settled;
    /// - transient: the sample peak of full-scale (0 dBFS) synchronised log sweeps through the
    ///   cascade (`sweepPeak`), which also covers the ringing of high-Q boosts beside deep cuts
    ///   that lets a measurement or test sweep overshoot the steady-state bound.
    ///
    /// Limit: no magnitude- or sweep-based preamp bounds *arbitrary* signals; the worst case is
    /// the cascade's L1 norm (Σ|h[n]|), typically several dB above both figures. That is why the
    /// realtime engine keeps its limiter guard regardless of this preamp.
    public static func preamp(for filters: [PEQFilter], sampleRate: Double, marginDB: Double = 0) -> Double {
        let g = maxGain(filters: filters, sampleRate: sampleRate).gainDB
        let s = sweepPeak(filters: filters, sampleRate: sampleRate)
        return min(0, -(max(g, s) + max(marginDB, 0)))
    }

    /// Durations (s) of the full-scale test sweeps used by `sweepPeak`.
    static let headroomSweepDurations: [Double] = [1, 2, 4]

    /// Sample peak (dBFS, preamp excluded) of full-scale (0 dBFS) synchronised log sweeps from
    /// 10 Hz to min(20 kHz, 0.49·fs) through `filters`, maximised over sweep lengths of 1, 2 and 4 s
    /// (50 ms raised-cosine fade-in, 10 ms fade-out, 0.3 s of trailing silence to catch ringing;
    /// the waveform of `MPMeasure.LogSweep`). Processed in double precision with the same RBJ
    /// biquads as the engine. An empty cascade passes the sweep unchanged (≈ 0 dBFS).
    public static func sweepPeak(filters: [PEQFilter], sampleRate fs: Double) -> Double {
        let active = filters.filter(\.enabled)
        let sections = active.map { Biquad(filter: $0, sampleRate: fs) }
        let f1 = 10.0, f2 = min(20_000, 0.49 * fs)
        guard f2 > f1 * 2, fs > 0 else { return 0 }
        var peak = 0.0
        for T in headroomSweepDurations {
            let lnRatio = log(f2 / f1)
            let L = max(1, (f1 * T / lnRatio).rounded()) / f1
            let ns = Int((L * lnRatio * fs).rounded())
            let fi = min(ns / 2, Int(0.05 * fs)), fo = min(ns / 2, Int(0.01 * fs))
            let total = ns + Int(0.3 * fs)
            var z1 = [Double](repeating: 0, count: sections.count), z2 = z1
            for n in 0..<total {
                var x = 0.0
                if n < ns {
                    x = sin(2 * Double.pi * f1 * L * (exp(Double(n) / (fs * L)) - 1))
                    if n < fi { x *= 0.5 - 0.5 * cos(Double.pi * Double(n) / Double(fi)) }
                    let back = ns - 1 - n
                    if back < fo { x *= 0.5 - 0.5 * cos(Double.pi * Double(back) / Double(fo)) }
                }
                for k in 0..<sections.count {
                    let b = sections[k]
                    let y = b.b0 * x + z1[k]
                    z1[k] = b.b1 * x - b.a1 * y + z2[k]
                    z2[k] = b.b2 * x - b.a2 * y
                    x = y
                }
                peak = max(peak, abs(x))
            }
        }
        return 20 * log10(max(peak, 1e-30))
    }

    /// Lowers boosts until the realised cascade gain stays ≤ `ceilings[i]` + `toleranceDB` at every
    /// `grid[i]`. The optimiser already penalises the ceiling stiffly, so this only trims residual
    /// overshoot: each step reduces the boost contributing most at the worst point by at most
    /// 25 %. Returns true if anything changed.
    static func enforceCeiling(_ filters: inout [PEQFilter], grid: [Double], ceilings: [Double],
                               toleranceDB: Double = 0.2, sampleRate fs: Double) -> Bool {
        let keep = grid.indices.filter { ceilings[$0].isFinite }
        guard !keep.isEmpty, !filters.isEmpty else { return false }
        let g = keep.map { grid[$0] }, cl = keep.map { ceilings[$0] }
        let fast = FastGrid(g, sampleRate: fs)
        var changed = false
        for _ in 0..<200 {
            let resp = filters.map { fast.responseDB($0) }
            var worst = 0, worstOver = -Double.infinity
            for i in g.indices {
                var v = 0.0
                for r in resp { v += r[i] }
                if v - cl[i] > worstOver { worstOver = v - cl[i]; worst = i }
            }
            guard worstOver > toleranceDB else { break }
            var best = -1, bestC = 0.0
            for (k, f) in filters.enumerated() where (f.gainDB > 0 || f.kind == .tilt) && resp[k][worst] > bestC {
                best = k; bestC = resp[k][worst]
            }
            guard best >= 0 else { break }
            // dB contribution of a peaking/shelf/tilt filter is close to proportional to its gain;
            // small steps so several overlapping boosts share the reduction.
            let scale = max(0, 1 - min(0.25, (worstOver - toleranceDB + 0.01) / bestC))
            filters[best].gainDB *= scale
            changed = true
        }
        return changed
    }

    // MARK: Helpers

    /// Detected roll-off regions (see `RolloffProtection`).
    struct RolloffRegions {
        /// LF −threshold corner (or the band edge for an edge guard) and the end of the hard
        /// limit (corner + margin, or edge + guard width).
        var lowCorner: Double?, lowEnd: Double?
        var lowIsEdgeGuard = false
        /// HF corner and the start of the hard limit.
        var highCorner: Double?, highStart: Double?
        var highIsEdgeGuard = false

        var isActive: Bool { lowEnd != nil || highStart != nil }

        /// Allowed realised cascade gain (dB) at `f`; +∞ where unconstrained.
        func ceiling(at f: Double, protection rp: RolloffProtection) -> Double {
            var c = Double.infinity
            if let end = lowEnd {
                if f <= end { c = rp.maxGainDB }
                else if let r = rp.rampDBPerOctave, r.isFinite { c = min(c, rp.maxGainDB + r * log2(f / end)) }
            }
            if let start = highStart {
                if f >= start { c = min(c, rp.maxGainDB) }
                else if let r = rp.rampDBPerOctave, r.isFinite { c = min(c, rp.maxGainDB + r * log2(start / f)) }
            }
            // Beyond ~12 dB the other limits always bind: treat as unconstrained.
            return c > rp.maxGainDB + 12 ? .infinity : c
        }

        /// Constraint-only points (24/oct) up to one octave outside the band, where protected.
        func outsideGrid(band: ClosedRange<Double>, sampleRate fs: Double) -> [Double] {
            var out = [Double]()
            if lowEnd != nil {
                out += FrequencyGrid.logSpaced(fmin: max(band.lowerBound / 2, 1), fmax: band.lowerBound, pointsPerOctave: 24)
                    .filter { $0 < band.lowerBound * 0.999 }
            }
            let top = min(2 * band.upperBound, 0.49 * fs)
            if highStart != nil, top > band.upperBound * 1.01 {
                out += FrequencyGrid.logSpaced(fmin: band.upperBound, fmax: top, pointsPerOctave: 24)
                    .filter { $0 > band.upperBound * 1.001 }
            }
            return out
        }

        /// Dense (48/oct) grid over everything that may carry a ceiling, for the final trim.
        func checkGrid(band: ClosedRange<Double>, sampleRate fs: Double) -> [Double] {
            let lo = lowEnd != nil ? max(band.lowerBound / 2, 1) : band.lowerBound
            let hi = highStart != nil ? max(min(2 * band.upperBound, 0.499 * fs), band.upperBound) : band.upperBound
            return FrequencyGrid.logSpaced(fmin: lo, fmax: hi, pointsPerOctave: 48)
        }
    }

    /// Roll-off detection from the measurement's own shape: 1/6-oct smoothing, ±1/3-oct running
    /// median ("trend", ignores modes and dips narrower than ~1/3 oct), reference = mean trend over the
    /// reference band. An edge more than `thresholdDB` below the reference is a roll-off whose
    /// corner is the first frequency (moving inward) from which the trend stays within
    /// `thresholdDB` of the reference for 1/3 octave. An edge without a roll-off but without
    /// `unverifiedEdgeOctaves` of measurement beyond it gets an edge guard.
    static func detectRolloff(measurement: FrequencyResponse, band: ClosedRange<Double>,
                              protection rp: RolloffProtection) -> RolloffRegions {
        var out = RolloffRegions()
        guard let mr = measurement.range else { return out }
        let ppo = 24.0
        let third = Int(ppo / 3)
        // Extend by 1/3 octave beyond the band where the measurement allows, so the median window
        // at the band edge is not one-sided.
        let gLo = max(mr.lowerBound, band.lowerBound / pow(2, 1.0 / 3))
        let gHi = min(mr.upperBound, band.upperBound * pow(2, 1.0 / 3))
        let g = FrequencyGrid.logSpaced(fmin: gLo, fmax: gHi, pointsPerOctave: ppo)
        guard g.count > 2 * third + 2,
              let s6 = measurement.smoothed(.fractionalOctave(6)).resampled(to: g) else { return out }
        let y = s6.magnitudeDB
        // Trend = ±1/3-octave running median of the 1/6-oct response: exact on a monotonic
        // roll-off (the median of a monotonic window is its centre value); a room mode or dip
        // narrower than about half the window (2/3 oct) barely moves it.
        let trend: [Double] = y.indices.map { i in
            let w = Array(y[max(0, i - third)...min(y.count - 1, i + third)]).sorted()
            return w.count % 2 == 1 ? w[w.count / 2] : (w[w.count / 2 - 1] + w[w.count / 2]) / 2
        }
        let inBand = g.indices.filter { g[$0] >= band.lowerBound * 0.999 && g[$0] <= band.upperBound * 1.001 }
        guard let first = inBand.first, let last = inBand.last, last > first else { return out }
        let refIdx = inBand.filter { g[$0] >= rp.referenceMin && g[$0] <= rp.referenceMax }
        let refSet = refIdx.isEmpty ? inBand : refIdx
        let ref = refSet.reduce(0.0) { $0 + trend[$1] } / Double(refSet.count)
        let thr = max(rp.thresholdDB, 0)
        func upLow(_ i: Int) -> Bool { trend[i] >= ref - thr }
        func upHigh(_ i: Int) -> Bool { trend[i] >= ref - thr }
        let margin = pow(2, max(rp.marginOctaves, 0))
        let guardW = max(rp.unverifiedEdgeOctaves, 0)

        if !upLow(first) {
            var corner = last
            var k = first
            while k <= last {
                let end = min(last, k + third)
                if (k...end).allSatisfy(upLow) { corner = k; break }
                k += 1
            }
            out.lowCorner = g[corner]
            out.lowEnd = min(g[corner] * margin, band.upperBound)
        } else if guardW > 0, mr.lowerBound > band.lowerBound / pow(2, guardW) * 1.001 {
            out.lowCorner = band.lowerBound
            out.lowEnd = band.lowerBound * pow(2, guardW)
            out.lowIsEdgeGuard = true
        }
        if !upHigh(last) {
            var corner = first
            var k = last
            while k >= first {
                let start = max(first, k - third)
                if (start...k).allSatisfy(upHigh) { corner = k; break }
                k -= 1
            }
            out.highCorner = g[corner]
            out.highStart = max(g[corner] / margin, band.lowerBound)
        } else if guardW > 0, mr.upperBound < band.upperBound * pow(2, guardW) / 1.001 {
            out.highCorner = band.upperBound
            out.highStart = band.upperBound / pow(2, guardW)
            out.highIsEdgeGuard = true
        }
        // Regions must not overlap (a measurement that is "down" everywhere is not a roll-off).
        if let le = out.lowEnd, let hs = out.highStart, hs <= le { return RolloffRegions() }
        return out
    }

    struct Null { var start: Double; var end: Double; var deepest: Double; var depthDB: Double; var widthOctaves: Double }

    /// Narrow deep dips of the lightly smoothed measurement relative to its ±1/3-octave running median.
    static func detectNulls(measurement: FrequencyResponse, band: ClosedRange<Double>,
                            protection np: NullProtection) -> [Null] {
        let ppo = 48.0
        let g = FrequencyGrid.logSpaced(fmin: band.lowerBound, fmax: band.upperBound, pointsPerOctave: ppo)
        guard g.count > 4, let light = measurement.smoothed(.fractionalOctave(48)).resampled(to: g) else { return [] }
        let y = light.magnitudeDB
        let half = Int(ppo / 3)
        var dev = [Double](repeating: 0, count: y.count)
        for i in y.indices {
            let w = Array(y[max(0, i - half)...min(y.count - 1, i + half)]).sorted()
            let med = w.count % 2 == 1 ? w[w.count / 2] : (w[w.count / 2 - 1] + w[w.count / 2]) / 2
            dev[i] = y[i] - med
        }
        var out = [Null]()
        var i = 0
        while i < dev.count {
            guard dev[i] < -np.minDepthDB / 2 else { i += 1; continue }
            var j = i
            var deepest = i
            while j < dev.count, dev[j] < -np.minDepthDB / 2 {
                if dev[j] < dev[deepest] { deepest = j }
                j += 1
            }
            let width = log2(g[j - 1] / g[i]) + 1 / ppo
            if dev[deepest] <= -np.minDepthDB, width < np.maxWidthOctaves {
                out.append(Null(start: g[i], end: g[j - 1], deepest: g[deepest], depthDB: dev[deepest], widthOctaves: width))
            }
            i = j
        }
        return out
    }

    static func movingAverage(_ x: [Double], halfWidth: Int) -> [Double] {
        guard halfWidth > 0 else { return x }
        var out = [Double](repeating: 0, count: x.count)
        for i in x.indices {
            let a = max(0, i - halfWidth), b = min(x.count - 1, i + halfWidth)
            var s = 0.0
            for k in a...b { s += x[k] }
            out[i] = s / Double(b - a + 1)
        }
        return out
    }

    static func fmt(_ f: Double) -> String { f >= 1000 ? String(format: "%.1fk", f / 1000) : String(format: "%.0f", f) }
    static func fmt1(_ v: Double) -> String { String(format: "%.1f", v) }

    static func emptyResult(config: FitConfig, warning: String) -> FitResult {
        let empty = FrequencyResponse(frequencies: [], magnitudeDB: [])
        let zero = ErrorStats(rmsDB: 0, maxAbsDB: 0, maxAbsFrequency: 0, meanDB: 0, octaveBands: [])
        return FitResult(filters: [], preampDB: 0, maxCascadeGainDB: 0, maxCascadeGainFrequency: 1000,
                         sampleRate: config.sampleRate, bandMin: config.fmin, bandMax: config.fmax, targetOffsetDB: 0,
                         alignedTarget: empty, smoothedMeasurement: empty, correction: empty, predicted: empty,
                         before: zero, after: zero, warnings: [warning])
    }
}

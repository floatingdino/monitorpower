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
///    clamped so they are never boosted.
/// 3. Filters are placed greedily at the largest weighted error region (initial gain/Q from the
///    region's height and half-height width; shelves are tried at band edges when allowed), each
///    addition followed by joint bounded Levenberg–Marquardt refinement of all filters over
///    (log f, gain, log Q) minimising RMS dB error. Negligible or redundant filters are pruned
///    and near-duplicates merged.
/// 4. The total-boost limit is enforced, the preamp computed from the cascade's true maximum gain
///    up to Nyquist, and before/after statistics reported.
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

        // Roll-off protection.
        if let rp = config.rolloffProtection, M > 2 {
            let broad = measurement.smoothed(.fractionalOctave(3)).resampled(to: gridF)!.magnitudeDB
            let deficit = (0..<M).map { t[$0] + offset - broad[$0] }
            if deficit[0] > rp.thresholdDB {
                var k = 0
                while k < M, deficit[k] >= rp.thresholdDB / 2 { k += 1 }
                for i in 0..<min(k, M) { d[i] = min(d[i], 0) }
                warnings.append("response falls off below \(fmt(gridF[min(k, M - 1)])) Hz; not boosting there")
            }
            if deficit[M - 1] > rp.thresholdDB {
                var k = M - 1
                while k >= 0, deficit[k] >= rp.thresholdDB / 2 { k -= 1 }
                for i in max(k + 1, 0)..<M { d[i] = min(d[i], 0) }
                warnings.append("response falls off above \(fmt(gridF[max(k, 0)])) Hz; not boosting there")
            }
        }

        // Null protection.
        if let np = config.nullProtection {
            for null in detectNulls(measurement: measurement, band: lo...hi, protection: np) {
                let fc = (null.start * null.end).squareRoot()
                let margin = null.widthOctaves / 2 + config.smoothing.smoothing.bandwidthOctaves(at: fc) + 1.0 / 48
                let a = null.start * pow(2, -margin), b = null.end * pow(2, margin)
                for i in 0..<M where gridF[i] >= a && gridF[i] <= b { d[i] = min(d[i], np.maxBoostDB) }
                warnings.append(String(format: "narrow dip at %@ Hz (%.0f dB, %.2f oct) not boosted (likely a null)",
                                       fmt(null.deepest), null.depthDB, null.widthOctaves))
            }
        }

        // Fit.
        let fast = FastGrid(gridF, sampleRate: fs)
        let engine = FitEngine(grid: fast, desired: d, weights: [Double](repeating: 1, count: M), config: config)
        var filters = engine.run().map(\.filter)

        // Hard total-boost limit (the optimiser's penalty only sees the fit grid).
        if let limit = config.maxTotalBoostDB {
            var limited = false
            for _ in 0..<30 {
                let g = maxGain(filters: filters, sampleRate: fs).gainDB
                if g <= limit + 0.01 { break }
                limited = true
                let s = limit > 0 ? max(0, min(0.99, limit / g)) : 0
                for k in filters.indices where filters[k].gainDB > 0 { filters[k].gainDB *= s }
            }
            filters.removeAll { abs($0.gainDB) < config.minFilterGainDB * 0.5 }
            if limited { warnings.append("boost reduced to respect the \(fmt1(limit)) dB total-boost limit") }
        }

        filters.sort { $0.frequency != $1.frequency ? $0.frequency < $1.frequency : $0.kind.rawValue < $1.kind.rawValue }
        let (gMax, gMaxF) = maxGain(filters: filters, sampleRate: fs)
        let preamp = min(0, -(gMax + max(config.preampMarginDB, 0)))

        // Outputs on a display grid over the measurement range.
        let outHi = min(mr.upperBound, 0.499 * fs)
        let outLo = min(mr.lowerBound, outHi / 2)
        let outGrid = FrequencyGrid.logSpaced(fmin: max(outLo, 1e-3), fmax: outHi, pointsPerOctave: 48)
        let smoothedOut = FrequencyResponse(frequencies: outGrid, magnitudeDB: smoothed.resampled(to: outGrid)!.magnitudeDB)
        let alignedTarget = FrequencyResponse(frequencies: outGrid,
                                              magnitudeDB: target.resampled(to: outGrid)!.magnitudeDB.map { $0 + offset })
        let correction = FilterCascade.response(filters: filters, preampDB: preamp, frequencies: outGrid, sampleRate: fs)
        let predicted = FrequencyResponse(frequencies: outGrid,
                                          magnitudeDB: (0..<outGrid.count).map {
                                              smoothedOut.magnitudeDB[$0] + correction.magnitudeDB[$0] - preamp })
        let before = ErrorStats.compute(response: smoothedOut, target: alignedTarget, band: lo...hi)
        let after = ErrorStats.compute(response: predicted, target: alignedTarget, band: lo...hi)
        if filters.count >= config.maxFilters, after.rmsDB > max(1, 2 * config.stopResidualDB) {
            warnings.append(String(format: "%.1f dB RMS error remains with all %d filters used", after.rmsDB, filters.count))
        }

        return FitResult(filters: filters, preampDB: preamp, maxCascadeGainDB: gMax, maxCascadeGainFrequency: gMaxF,
                         sampleRate: fs, bandMin: lo, bandMax: hi, targetOffsetDB: offset,
                         alignedTarget: alignedTarget, smoothedMeasurement: smoothedOut, correction: correction,
                         predicted: predicted, before: before, after: after, warnings: warnings)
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

    /// Preamp (dB, ≤ 0) that keeps the cascade's peak gain at or below −`marginDB` dBFS.
    public static func preamp(for filters: [PEQFilter], sampleRate: Double, marginDB: Double = 0) -> Double {
        min(0, -(maxGain(filters: filters, sampleRate: sampleRate).gainDB + max(marginDB, 0)))
    }

    // MARK: Helpers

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

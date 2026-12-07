import Accelerate
import Foundation
import MPCore

/// Frequency grid with precomputed cos(ω), cos(2ω) so a biquad's magnitude can be evaluated
/// without trigonometry: |H|² = (B0 + B1 cos ω + B2 cos 2ω) / (A0 + A1 cos ω + A2 cos 2ω).
struct FastGrid {
    let f: [Double]
    let log2f: [Double]
    let cw: [Double]
    let c2w: [Double]
    let sampleRate: Double
    var count: Int { f.count }

    init(_ f: [Double], sampleRate: Double) {
        self.f = f
        self.sampleRate = sampleRate
        log2f = f.map { log2($0) }
        cw = f.map { cos(2 * Double.pi * $0 / sampleRate) }
        c2w = f.map { cos(4 * Double.pi * $0 / sampleRate) }
    }

    /// Writes the dB magnitude of `filter` on this grid into `out` (resized if needed).
    func responseDB(_ filter: PEQFilter, into out: inout [Double]) {
        let n = f.count
        if out.count != n { out = [Double](repeating: 0, count: n) }
        let b = Biquad(filter: filter, sampleRate: sampleRate)
        let B0 = b.b0 * b.b0 + b.b1 * b.b1 + b.b2 * b.b2
        let B1 = 2 * (b.b0 * b.b1 + b.b1 * b.b2)
        let B2 = 2 * b.b0 * b.b2
        let A0 = 1 + b.a1 * b.a1 + b.a2 * b.a2
        let A1 = 2 * (b.a1 + b.a1 * b.a2)
        let A2 = 2 * b.a2
        cw.withUnsafeBufferPointer { c1 in
            c2w.withUnsafeBufferPointer { c2 in
                out.withUnsafeMutableBufferPointer { o in
                    for i in 0..<n {
                        let num = B0 + B1 * c1[i] + B2 * c2[i]
                        let den = A0 + A1 * c1[i] + A2 * c2[i]
                        o[i] = max(num, 1e-30) / max(den, 1e-30)
                    }
                    var count = Int32(n)
                    vvlog10(o.baseAddress!, o.baseAddress!, &count)
                    var ten = 10.0
                    vDSP_vsmulD(o.baseAddress!, 1, &ten, o.baseAddress!, 1, vDSP_Length(n))
                }
            }
        }
    }

    func responseDB(_ filter: PEQFilter) -> [Double] {
        var out = [Double]()
        responseDB(filter, into: &out)
        return out
    }
}

/// One filter in optimiser coordinates (natural-log frequency, dB gain, natural-log Q).
struct BandParams: Equatable {
    var kind: PEQFilter.Kind
    var logF: Double
    var gain: Double
    var logQ: Double

    var filter: PEQFilter { PEQFilter(kind: kind, frequency: exp(logF), gainDB: gain, q: exp(logQ)) }

    subscript(k: Int) -> Double {
        get { k == 0 ? logF : (k == 1 ? gain : logQ) }
        set { if k == 0 { logF = newValue } else if k == 1 { gain = newValue } else { logQ = newValue } }
    }
}

/// Greedy placement + bounded Levenberg–Marquardt refinement of a PEQ set against a desired
/// correction curve on a log grid. Fully deterministic.
///
/// Besides the weighted dB error on the fit grid, the cost carries soft one-sided penalties that
/// keep the *realised* cascade gain below per-point ceilings: the total-boost limit on the fit
/// grid, and the roll-off protection's ceiling on its region — which may extend outside the fit
/// band (extra constraint-only points), so boost skirts below/above the band are seen too.
final class FitEngine {
    /// Error grid (the fit band); its points are also the first `M` points of `eval`.
    let grid: FastGrid
    /// Error grid followed by constraint-only points.
    let eval: FastGrid
    let desired: [Double]
    let sqrtW: [Double]
    let wSum: Double
    let config: FitConfig
    let bandLo: Double
    let bandHi: Double
    /// Total boost limit enforced as a soft penalty (dB), if any.
    let boostLimit: Double?
    /// Number of error points.
    let M: Int
    /// Fit-grid points inside a hard-limited protected region.
    let hardZone: [Bool]
    /// Indices into `eval` that carry a ceiling, the ceilings and the penalty weights (√).
    private let penIdx: [Int]
    private let penLimit: [Double]
    private let sqrtPen: [Double]
    private static let penaltyWeight = 30.0
    private static let ceilingWeight = 1_000.0
    private static let steps = [1e-4, 1e-3, 1e-4]

    /// - Parameters:
    ///   - gridCeiling: optional per-point ceiling (dB) on the fit grid (∞ = none), combined with
    ///     `config.maxTotalBoostDB`.
    ///   - extra: constraint-only points (frequencies, ceilings) outside the fit grid.
    init(grid: FastGrid, desired: [Double], weights: [Double], config: FitConfig,
         gridCeiling: [Double]? = nil, extra: (frequencies: [Double], ceilings: [Double]) = ([], [])) {
        self.grid = grid
        self.desired = desired
        self.sqrtW = weights.map { $0.squareRoot() }
        self.wSum = max(weights.reduce(0, +), 1e-12)
        self.config = config
        bandLo = grid.f.first ?? config.fmin
        bandHi = grid.f.last ?? config.fmax
        boostLimit = config.maxTotalBoostDB
        M = grid.count
        // Hard-limited, one-sided points (protected roll-off: finite ceiling, lowered weight).
        hardZone = (0..<grid.count).map { i in (gridCeiling?[i] ?? .infinity).isFinite && weights[i] < 0.5 }
        eval = extra.frequencies.isEmpty ? grid : FastGrid(grid.f + extra.frequencies, sampleRate: grid.sampleRate)
        var idx = [Int](), lim = [Double](), pen = [Double]()
        for i in 0..<grid.count {
            let total = boostLimit ?? .infinity, ceil = gridCeiling?[i] ?? .infinity
            let l = min(total, ceil)
            // A protection ceiling is a hard requirement: much stiffer than the total-boost limit.
            // (The ceiling weight is absolute: error weights may be lowered inside the region.)
            let w = ceil < total ? FitEngine.ceilingWeight : weights[i] * FitEngine.penaltyWeight
            if l.isFinite { idx.append(i); lim.append(l); pen.append(w.squareRoot()) }
        }
        for (k, c) in extra.ceilings.enumerated() {
            let total = boostLimit ?? .infinity
            let l = min(total, c)
            let w = c < total ? FitEngine.ceilingWeight : FitEngine.penaltyWeight
            if l.isFinite { idx.append(grid.count + k); lim.append(l); pen.append(w.squareRoot()) }
        }
        penIdx = idx; penLimit = lim; sqrtPen = pen
    }

    // MARK: Constraints

    struct Limits { var gainLo, gainHi, qLo, qHi: Double }

    /// Upper bound for filter centre frequencies.
    var freqUpper: Double {
        if let tr = config.transition, !tr.allowsCorrection { return max(bandLo, min(bandHi, tr.frequency)) }
        return bandHi
    }

    /// T77: Q range of a fitted tilt (RBJ shelf Q of its transition). Fixed, not in `FitConfig`: below 0.3 the slope
    /// spreads past the audio band, above 0.6 it is a shelf with an offset rather than a tilt.
    static let tiltQRange = 0.3...0.6

    func limits(kind: PEQFilter.Kind, frequency: Double) -> Limits {
        if kind == .tilt { return tiltLimits(pivot: frequency) }
        var boost = max(config.maxBoostDB, 0), cut = max(config.maxCutDB, 0)
        let isShelf = kind == .lowShelf || kind == .highShelf
        var qLo = isShelf ? config.shelfMinQ : config.minQ
        var qHi = isShelf ? config.shelfMaxQ : config.maxQ
        if let tr = config.transition, frequency > tr.frequency {
            boost = min(boost, max(tr.maxBoostDB, 0))
            cut = min(cut, max(tr.maxCutDB, 0))
            qHi = min(qHi, tr.maxQ)
        }
        qLo = min(qLo, qHi)
        return Limits(gainLo: -cut, gainHi: boost, qLo: qLo, qHi: qHi)
    }

    /// T77: a tilt of total gain G boosts one side of the pivot by |G|/2 and cuts the other by |G|/2, so both
    /// per-filter limits bind on half its gain: rising (G > 0) needs the high side's boost and the low side's cut,
    /// falling the other way round. The high side reaches the top of the band, so a transition's limits apply to it
    /// whenever the band extends above the transition frequency.
    func tiltLimits(pivot: Double) -> Limits {
        let boost = max(config.maxBoostDB, 0), cut = max(config.maxCutDB, 0)
        var highBoost = boost, highCut = cut
        if let tr = config.transition, bandHi > tr.frequency {
            highBoost = min(highBoost, max(tr.maxBoostDB, 0))
            highCut = min(highCut, max(tr.maxCutDB, 0))
        }
        return Limits(gainLo: -2 * min(highCut, boost), gainHi: 2 * min(highBoost, cut),
                      qLo: FitEngine.tiltQRange.lowerBound, qHi: FitEngine.tiltQRange.upperBound)
    }

    func project(_ b: BandParams) -> BandParams {
        var p = b
        p.logF = min(max(p.logF, log(bandLo)), log(freqUpper))
        let l = limits(kind: p.kind, frequency: exp(p.logF))
        p.gain = min(max(p.gain, l.gainLo), l.gainHi)
        p.logQ = min(max(p.logQ, log(l.qLo)), log(l.qHi))
        return p
    }

    /// True when `a` and `b` are near-duplicates: same kind, centres within 1/6 octave (or a
    /// quarter of the broader filter's bandwidth, whichever is larger) and Q within a factor 1.5.
    func isNearDuplicate(_ a: BandParams, _ b: BandParams) -> Bool {
        guard a.kind == b.kind else { return false }
        guard abs(a.logQ - b.logQ) < log(1.5) else { return false }
        let q = exp(min(a.logQ, b.logQ))
        // Bandwidth (octaves) of a peaking filter with this Q.
        let bw = 2 / log(2.0) * asinh(1 / (2 * q))
        let df = abs(a.logF - b.logF) / log(2.0)
        return df < max(1.0 / 6, bw / 4)
    }

    /// True when a near-duplicate pair must be one filter:
    /// - the summed gain fits one filter's limits (merging loses nothing), or
    /// - both sit above the transition frequency, whose per-filter limits express the design
    ///   intent "only gentle corrections up there" — stacking near-identical filters (e.g. three
    ///   −3 dB Q 0.5 cuts at 14.1–14.3 kHz pinned at the transition limit) only circumvents it,
    ///   so the merged filter is held to the cap.
    /// Below the transition, stacking past the per-filter limit stays allowed (the total-boost
    /// limit governs it there; e.g. a +6 dB bass shelf built from two +3 dB filters).
    func mustMerge(_ a: BandParams, _ b: BandParams) -> Bool {
        guard isNearDuplicate(a, b) else { return false }
        if let tr = config.transition, exp(a.logF) > tr.frequency, exp(b.logF) > tr.frequency { return true }
        let wa = abs(a.gain) + 1e-9, wb = abs(b.gain) + 1e-9
        let f = exp((wa * a.logF + wb * b.logF) / (wa + wb))
        let l = limits(kind: a.kind, frequency: f)
        let g = a.gain + b.gain
        return g >= l.gainLo - 1e-9 && g <= l.gainHi + 1e-9
    }

    /// Merges two filters of the same kind: gain-weighted log-centre, summed gain (then projected
    /// onto the limits at the merged frequency, so a transition cap holds for the merged result),
    /// mean log Q.
    func merged(_ a: BandParams, _ b: BandParams) -> BandParams {
        let wa = abs(a.gain) + 1e-9, wb = abs(b.gain) + 1e-9
        return project(BandParams(kind: a.kind, logF: (wa * a.logF + wb * b.logF) / (wa + wb),
                                  gain: a.gain + b.gain, logQ: (a.logQ + b.logQ) / 2))
    }

    /// Repeatedly merges pairs that `mustMerge` (lowest indices first). Returns true if any merged.
    @discardableResult
    func mergeDuplicates(_ bands: inout [BandParams]) -> Bool {
        var changed = false
        outer: while bands.count > 1 {
            for i in 0..<(bands.count - 1) {
                for j in (i + 1)..<bands.count where mustMerge(bands[i], bands[j]) {
                    let m = merged(bands[i], bands[j])
                    bands.remove(at: j)
                    bands[i] = m
                    changed = true
                    continue outer
                }
            }
            break
        }
        return changed
    }

    // MARK: Cost

    func cost(_ c: [Double]) -> Double {
        var s = 0.0
        for i in 0..<M {
            let e = sqrtW[i] * (desired[i] - c[i])
            s += e * e
        }
        for k in penIdx.indices {
            let v = c[penIdx[k]]
            if v > penLimit[k] {
                let e = sqrtPen[k] * (v - penLimit[k])
                s += e * e
            }
        }
        return s / wSum
    }

    /// Cascade dB response on `eval` (fit grid followed by constraint points).
    func total(_ bands: [BandParams]) -> [Double] {
        var c = [Double](repeating: 0, count: eval.count)
        var tmp = [Double]()
        for b in bands {
            eval.responseDB(b.filter, into: &tmp)
            for i in 0..<c.count { c[i] += tmp[i] }
        }
        return c
    }

    func cost(_ bands: [BandParams]) -> Double { cost(total(bands)) }

    /// Plain weighted RMS of desired − correction (no penalty), in dB.
    func rms(_ bands: [BandParams]) -> Double {
        let c = total(bands)
        var s = 0.0
        for i in 0..<M { let e = sqrtW[i] * (desired[i] - c[i]); s += e * e }
        return (s / wSum).squareRoot()
    }

    // MARK: Levenberg–Marquardt

    /// Refines the parameters of `bands[active]` (others fixed) with projected LM.
    func refine(_ bands: inout [BandParams], active: [Int], maxIterations: Int) {
        guard !active.isEmpty, maxIterations > 0 else { return }
        let M = self.M, N = eval.count
        let nPen = penIdx.count
        let R = M + nPen
        let P = active.count * 3
        for j in active { bands[j] = project(bands[j]) }
        var resp = bands.map { eval.responseDB($0.filter) }
        func sum(_ rs: [[Double]]) -> [Double] {
            var c = [Double](repeating: 0, count: N)
            for r in rs { for i in 0..<N { c[i] += r[i] } }
            return c
        }
        var c = sum(resp)
        var curCost = cost(c)
        var lambda = 1e-2
        var J = [Double](repeating: 0, count: P * R)
        var r = [Double](repeating: 0, count: R)
        var tmp = [Double](repeating: 0, count: N)
        var A = [Double](repeating: 0, count: P * P)
        var Jt = [Double](repeating: 0, count: P * R)
        var g = [Double](repeating: 0, count: P)

        for _ in 0..<maxIterations {
            for i in 0..<M { r[i] = sqrtW[i] * (desired[i] - c[i]) }
            for k in 0..<nPen {
                let v = c[penIdx[k]]
                r[M + k] = v > penLimit[k] ? sqrtPen[k] * (v - penLimit[k]) : 0
            }

            for (a, j) in active.enumerated() {
                for k in 0..<3 {
                    var b = bands[j]
                    let h = FitEngine.steps[k]
                    b[k] += h
                    eval.responseDB(b.filter, into: &tmp)
                    let col = (a * 3 + k) * R
                    let rj = resp[j]
                    J.withUnsafeMutableBufferPointer { Jp in
                        for i in 0..<M {
                            let dc = (tmp[i] - rj[i]) / h
                            Jp[col + i] = -sqrtW[i] * dc
                        }
                        for q in 0..<nPen {
                            let i = penIdx[q]
                            let dc = (tmp[i] - rj[i]) / h
                            Jp[col + M + q] = c[i] > penLimit[q] ? sqrtPen[q] * dc : 0
                        }
                    }
                }
            }
            // J is stored as Jᵀ (P rows × R columns, row-major): A = Jᵀ·J, g = Jᵀ·r.
            vDSP_mtransD(J, 1, &Jt, 1, vDSP_Length(R), vDSP_Length(P))
            vDSP_mmulD(J, 1, Jt, 1, &A, 1, vDSP_Length(P), vDSP_Length(P), vDSP_Length(R))
            vDSP_mmulD(J, 1, r, 1, &g, 1, vDSP_Length(P), 1, vDSP_Length(R))

            var accepted = false
            var relGain = 0.0
            while lambda < 1e10 {
                var Ad = A
                for p in 0..<P { Ad[p * P + p] += lambda * (A[p * P + p] + 1e-9) + 1e-12 }
                guard let delta = FitEngine.solveSPD(Ad, g.map { -$0 }, P) else { lambda *= 4; continue }
                var trial = bands
                var trialResp = resp
                for (a, j) in active.enumerated() {
                    var b = trial[j]
                    for k in 0..<3 { b[k] += delta[a * 3 + k] }
                    b = project(b)
                    trial[j] = b
                    trialResp[j] = eval.responseDB(b.filter)
                }
                let tc = sum(trialResp)
                let tcost = cost(tc)
                if tcost < curCost {
                    relGain = (curCost - tcost) / max(curCost, 1e-12)
                    bands = trial; resp = trialResp; c = tc; curCost = tcost
                    lambda = max(lambda * 0.3, 1e-9)
                    accepted = true
                    break
                }
                lambda *= 4
            }
            if !accepted || relGain < 1e-5 || curCost < 1e-10 { break }
        }
    }

    /// Solves A x = b for symmetric positive-definite A (n×n, row-major) by Cholesky.
    static func solveSPD(_ A: [Double], _ b: [Double], _ n: Int) -> [Double]? {
        var Lm = [Double](repeating: 0, count: n * n)
        for i in 0..<n {
            for j in 0...i {
                var s = A[i * n + j]
                for k in 0..<j { s -= Lm[i * n + k] * Lm[j * n + k] }
                if i == j {
                    guard s > 0, s.isFinite else { return nil }
                    Lm[i * n + i] = s.squareRoot()
                } else {
                    Lm[i * n + j] = s / Lm[j * n + j]
                }
            }
        }
        var y = [Double](repeating: 0, count: n)
        for i in 0..<n {
            var s = b[i]
            for k in 0..<i { s -= Lm[i * n + k] * y[k] }
            y[i] = s / Lm[i * n + i]
        }
        var x = [Double](repeating: 0, count: n)
        for i in stride(from: n - 1, through: 0, by: -1) {
            var s = y[i]
            for k in (i + 1)..<n { s -= Lm[k * n + i] * x[k] }
            x[i] = s / Lm[i * n + i]
        }
        return x.allSatisfy(\.isFinite) ? x : nil
    }

    // MARK: Greedy placement

    /// Candidate new filters for the largest error regions of `residual` (desired − current),
    /// ordered deterministically by region area.
    /// T77: with `.tilt` allowed and no tilt in the set yet (`allowTilt`), a tilt from the residual's weighted
    /// least-squares slope comes first (so the list's prefix is the same for every `maxRuns`).
    func candidates(residual res: [Double], maxRuns: Int = 3, allowTilt: Bool = false) -> [BandParams] {
        let M = res.count
        guard M > 1 else { return [] }
        var tilts = [BandParams]()
        if allowTilt, config.allowedKinds.contains(.tilt), let t = tiltCandidate(residual: res) { tilts.append(t) }
        return tilts + runCandidates(residual: res, maxRuns: maxRuns)
    }

    /// T77: a broad tilt matching the residual's overall slope: weighted least-squares line in log2 f (protected,
    /// low-weight points ignored), pivot at the weighted mean log frequency, total gain = slope × the band's width in
    /// octaves, Q 0.4. nil when the slope is negligible (< 0.5 dB over the band) or the limits allow no tilt that way.
    func tiltCandidate(residual res: [Double]) -> BandParams? {
        var sw = 0.0, sx = 0.0, sy = 0.0
        for i in 0..<M where sqrtW[i] * sqrtW[i] >= 0.5 {
            sw += 1; sx += grid.log2f[i]; sy += res[i]
        }
        guard sw > 2 else { return nil }
        let mx = sx / sw, my = sy / sw
        var sxx = 0.0, sxy = 0.0
        for i in 0..<M where sqrtW[i] * sqrtW[i] >= 0.5 {
            let dx = grid.log2f[i] - mx
            sxx += dx * dx; sxy += dx * (res[i] - my)
        }
        guard sxx > 1e-9 else { return nil }
        let octaves = grid.log2f[M - 1] - grid.log2f[0]
        let gain = sxy / sxx * octaves
        guard abs(gain) >= 0.5 else { return nil }
        let t = project(BandParams(kind: .tilt, logF: mx * log(2.0), gain: gain, logQ: log(0.4)))
        return abs(t.gain) >= 0.05 ? t : nil
    }

    /// Peaking/shelf candidates for the largest error regions (see `candidates`).
    private func runCandidates(residual res: [Double], maxRuns: Int) -> [BandParams] {
        let M = res.count
        let spacing = (grid.log2f[M - 1] - grid.log2f[0]) / Double(M - 1)
        struct Run { var start: Int; var end: Int; var area: Double }
        // Low-weight points (one-sided regions: protected roll-offs, nulls) are neutral: they
        // neither start nor break a run, and are never its peak, so a broad correction the
        // neighbourhood needs can span them.
        let neutral = (0..<M).map { sqrtW[$0] * sqrtW[$0] < 0.5 }
        func sgn(_ k: Int) -> Int { res[k] > 0 ? 1 : (res[k] < 0 ? -1 : 0) }
        var runs = [Run]()
        var i = 0
        while i < M {
            let s = sgn(i)
            if s == 0 || neutral[i] { i += 1; continue }
            var j = i
            var last = i
            var area = 0.0
            while j < M, neutral[j] || sgn(j) == s {
                if !neutral[j] { area += sqrtW[j] * sqrtW[j] * abs(res[j]) * spacing; last = j }
                j += 1
            }
            runs.append(Run(start: i, end: last, area: area))
            i = last + 1
        }
        // Stable deterministic order: area descending, then start ascending.
        runs.sort { $0.area != $1.area ? $0.area > $1.area : $0.start < $1.start }

        let allowPeak = config.allowedKinds.contains(.peaking)
        let allowLS = config.allowedKinds.contains(.lowShelf)
        let allowHS = config.allowedKinds.contains(.highShelf)
        var out = [BandParams]()
        var usedRuns = 0
        for run in runs {
            if usedRuns >= maxRuns { break }
            var peak = run.start
            for k in run.start...run.end where !neutral[k] && abs(res[k]) > abs(res[peak]) { peak = k }
            let rp = res[peak]
            guard abs(rp) > 0.05 else { continue }
            var lo = peak, hi = peak
            while lo > run.start, neutral[lo - 1] || abs(res[lo - 1]) >= abs(rp) / 2 { lo -= 1 }
            while hi < run.end, neutral[hi + 1] || abs(res[hi + 1]) >= abs(rp) / 2 { hi += 1 }
            var produced = false
            func feasible(_ kind: PEQFilter.Kind, _ f: Double) -> Bool {
                if f > freqUpper * 1.0001 { return false }
                let l = limits(kind: kind, frequency: f)
                return rp > 0 ? l.gainHi >= 0.05 : -l.gainLo >= 0.05
            }
            if allowPeak, feasible(.peaking, grid.f[peak]) {
                let bw = max(grid.log2f[hi] - grid.log2f[lo] + spacing, 2 * spacing)
                let p2 = pow(2, bw)
                let q = p2.squareRoot() / (p2 - 1)
                out.append(project(BandParams(kind: .peaking, logF: log(grid.f[peak]), gain: rp, logQ: log(q))))
                produced = true
                // A lopsided region (largest error near its edge, e.g. right above a protected
                // roll-off, or spanning neutral points) is better served by a filter centred in it.
                let mid = (lo + hi) / 2
                if abs(mid - peak) >= 4, feasible(.peaking, grid.f[mid]) {
                    out.append(project(BandParams(kind: .peaking, logF: log(grid.f[mid]), gain: rp, logQ: log(q))))
                }
            }
            if allowLS, run.start == 0 {
                let f = grid.f[hi]
                if feasible(.lowShelf, f) {
                    let mean = (run.start...hi).reduce(0.0) { $0 + res[$1] } / Double(hi - run.start + 1)
                    out.append(project(BandParams(kind: .lowShelf, logF: log(f), gain: mean, logQ: log(0.707))))
                    produced = true
                }
            }
            if allowHS, run.end == M - 1 {
                let f = grid.f[lo]
                if feasible(.highShelf, f) {
                    let mean = (lo...run.end).reduce(0.0) { $0 + res[$1] } / Double(run.end - lo + 1)
                    out.append(project(BandParams(kind: .highShelf, logF: log(f), gain: mean, logQ: log(0.707))))
                    produced = true
                }
            }
            if produced { usedRuns += 1 }
        }
        return out
    }

    /// Boost + cut pairs for boost-wanting regions that border a hard-limited protected region
    /// (e.g. a bass shelf the target asks for right above a loudspeaker's roll-off): the boost is
    /// centred in the region and the cut sits at the protected edge to cancel the boost's skirt
    /// there. A single filter cannot get there: alone, the boost is squeezed narrow by the
    /// ceiling, and the cut alone never helps.
    func pairCandidates(residual res: [Double]) -> [[BandParams]] {
        let M = res.count
        guard M > 4, hardZone.contains(true), config.allowedKinds.contains(.peaking) else { return [] }
        var out = [[BandParams]]()
        var i = 0
        while i < M {
            // A run of positive, full-weight residual.
            guard res[i] > 0.05, !hardZone[i], sqrtW[i] * sqrtW[i] >= 0.5 else { i += 1; continue }
            var j = i
            while j + 1 < M, res[j + 1] > 0, !hardZone[j + 1] { j += 1 }
            let edgeBelow = i > 0 && hardZone[i - 1]
            let edgeAbove = j + 1 < M && hardZone[j + 1]
            if edgeBelow || edgeAbove, j - i >= 3 {
                var peak = i
                for k in i...j where res[k] > res[peak] { peak = k }
                let rp = res[peak]
                var lo = peak, hi = peak
                while lo > i, res[lo - 1] >= rp / 2 { lo -= 1 }
                while hi < j, res[hi + 1] >= rp / 2 { hi += 1 }
                let mid = (lo + hi) / 2
                let bw = max(grid.log2f[hi] - grid.log2f[lo], 1.0 / 3)
                let p2 = pow(2, bw)
                let q = p2.squareRoot() / (p2 - 1)
                let boost = project(BandParams(kind: .peaking, logF: log(grid.f[mid]), gain: rp, logQ: log(q)))
                let edge = edgeBelow ? i - 1 : j + 1
                let cut = project(BandParams(kind: .peaking, logF: log(grid.f[edge]), gain: -rp, logQ: log(q)))
                if boost.gain > 0.05, cut.gain < -0.05 { out.append([boost, cut]) }
            }
            i = j + 1
        }
        return out
    }

    /// Adds filters one at a time until the filter budget is used, the error is below the stop
    /// threshold, or no candidate helps. Each addition is followed by a joint refinement.
    func greedyAdd(_ bands: inout [BandParams]) {
        while bands.count < config.maxFilters {
            let c = total(bands)
            let res = zip(desired, c).map { $0 - $1 }
            let curCost = cost(c)
            let curRMS = rms(bands)
            if curRMS < config.stopResidualDB { break }
            // Viable single-filter trials, best first.
            var viable = [(cost: Double, bands: [BandParams])]()
            var skippedDuplicate = false
            var tried = 0
            // The three largest error regions first; if those only yielded near-duplicates of
            // existing filters (e.g. more cut wanted where a filter is already pinned at its
            // limit), look further down the list instead of stacking.
            for maxRuns in [3, 8] {
                let cands = candidates(residual: res, maxRuns: maxRuns, allowTilt: !bands.contains { $0.kind == .tilt })
                for cand in cands.dropFirst(tried) {
                    var trial = bands + [cand]
                    refine(&trial, active: [trial.count - 1], maxIterations: 15)
                    // A filter that would have to be merged into an existing one adds nothing: skip it.
                    let added = trial[trial.count - 1]
                    if bands.contains(where: { mustMerge($0, added) }) { skippedDuplicate = true; continue }
                    let tc = cost(trial)
                    if tc < curCost * (1 - 1e-3) { viable.append((tc, trial)) }
                }
                tried = cands.count
                if !viable.isEmpty || !skippedDuplicate { break }
            }
            if bands.count + 2 <= config.maxFilters {
                for pair in pairCandidates(residual: res) {
                    var trial = bands + pair
                    refine(&trial, active: [trial.count - 2, trial.count - 1], maxIterations: 20)
                    if trial.suffix(2).contains(where: { added in bands.contains { mustMerge($0, added) } }) { continue }
                    let tc = cost(trial)
                    if tc < curCost * (1 - 1e-3) { viable.append((tc, trial)) }
                }
            }
            // Stable: equal costs keep candidate order.
            let ranked = viable.enumerated().sorted { $0.element.cost != $1.element.cost ? $0.element.cost < $1.element.cost : $0.offset < $1.offset }
            var accepted: [BandParams]? = nil
            for (_, v) in ranked.prefix(3) {
                var next = v.bands
                refine(&next, active: Array(next.indices), maxIterations: 60)
                // The joint refinement can slide the new filter onto an existing one: merge, and
                // if that leaves no real improvement try the next candidate instead.
                let merged = mergeDuplicates(&next)
                if merged { refine(&next, active: Array(next.indices), maxIterations: 40) }
                // Must beat prune's removal threshold (0.02 dB) so pruned filters are not re-added.
                if rms(next) <= curRMS - 0.025 { accepted = next; break }
                if !merged { break }
            }
            guard let next = accepted else { break }
            bands = next
        }
    }

    /// Removes negligible filters, merges near-duplicates, and drops filters whose removal costs
    /// < 0.02 dB RMS. Returns true if anything changed.
    func prune(_ bands: inout [BandParams]) -> Bool {
        var changed = false
        let before = bands.count
        bands.removeAll { abs($0.gain) < config.minFilterGainDB }
        if mergeDuplicates(&bands) { changed = true }
        if changed || bands.count != before {
            changed = true
            refine(&bands, active: Array(bands.indices), maxIterations: 40)
        }

        while bands.count > 1 {
            let baseRMS = rms(bands)
            var bestOption: [BandParams]? = nil
            var bestRMS = Double.infinity
            // Merge candidates: adjacent peaking filters within 1/6 octave.
            let order = bands.indices.sorted { bands[$0].logF != bands[$1].logF ? bands[$0].logF < bands[$1].logF : $0 < $1 }
            for k in 0..<(order.count - 1) {
                let a = bands[order[k]], b = bands[order[k + 1]]
                guard a.kind == .peaking, b.kind == .peaking, (b.logF - a.logF) / log(2.0) < 1.0 / 6 else { continue }
                var trial = bands.enumerated().filter { $0.offset != order[k] && $0.offset != order[k + 1] }.map(\.element)
                trial.append(merged(a, b))
                refine(&trial, active: Array(trial.indices), maxIterations: 10)
                let tr = rms(trial)
                if tr < bestRMS { bestRMS = tr; bestOption = trial }
            }
            // Removal candidates.
            for j in bands.indices {
                var trial = bands
                trial.remove(at: j)
                refine(&trial, active: Array(trial.indices), maxIterations: 8)
                let tr = rms(trial)
                if tr < bestRMS { bestRMS = tr; bestOption = trial }
            }
            guard var opt = bestOption, bestRMS <= baseRMS + 0.02 else { break }
            refine(&opt, active: Array(opt.indices), maxIterations: 40)
            bands = opt
            changed = true
        }
        return changed
    }

    /// Full fit: greedy + refinement + pruning rounds.
    func run() -> [BandParams] {
        var bands = [BandParams]()
        guard config.maxFilters > 0, grid.count > 1 else { return bands }
        for _ in 0..<3 {
            greedyAdd(&bands)
            if !prune(&bands) { break }
        }
        refine(&bands, active: Array(bands.indices), maxIterations: 100)
        for _ in 0..<3 {
            guard mergeDuplicates(&bands) else { break }
            refine(&bands, active: Array(bands.indices), maxIterations: 40)
        }
        bands.removeAll { abs($0.gain) < config.minFilterGainDB }
        return bands
    }
}

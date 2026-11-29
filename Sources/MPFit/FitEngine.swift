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
final class FitEngine {
    let grid: FastGrid
    let desired: [Double]
    let sqrtW: [Double]
    let wSum: Double
    let config: FitConfig
    let bandLo: Double
    let bandHi: Double
    /// Total boost limit enforced as a soft penalty (dB), if any.
    let boostLimit: Double?
    private let sqrtPen: [Double]
    private static let penaltyWeight = 30.0
    private static let steps = [1e-4, 1e-3, 1e-4]

    init(grid: FastGrid, desired: [Double], weights: [Double], config: FitConfig) {
        self.grid = grid
        self.desired = desired
        self.sqrtW = weights.map { $0.squareRoot() }
        self.wSum = max(weights.reduce(0, +), 1e-12)
        self.config = config
        bandLo = grid.f.first ?? config.fmin
        bandHi = grid.f.last ?? config.fmax
        boostLimit = config.maxTotalBoostDB
        sqrtPen = weights.map { ($0 * FitEngine.penaltyWeight).squareRoot() }
    }

    // MARK: Constraints

    struct Limits { var gainLo, gainHi, qLo, qHi: Double }

    /// Upper bound for filter centre frequencies.
    var freqUpper: Double {
        if let tr = config.transition, !tr.allowsCorrection { return max(bandLo, min(bandHi, tr.frequency)) }
        return bandHi
    }

    func limits(kind: PEQFilter.Kind, frequency: Double) -> Limits {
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

    func project(_ b: BandParams) -> BandParams {
        var p = b
        p.logF = min(max(p.logF, log(bandLo)), log(freqUpper))
        let l = limits(kind: p.kind, frequency: exp(p.logF))
        p.gain = min(max(p.gain, l.gainLo), l.gainHi)
        p.logQ = min(max(p.logQ, log(l.qLo)), log(l.qHi))
        return p
    }

    // MARK: Cost

    func cost(_ c: [Double]) -> Double {
        var s = 0.0
        let n = c.count
        for i in 0..<n {
            let e = sqrtW[i] * (desired[i] - c[i])
            s += e * e
        }
        if let L = boostLimit {
            for i in 0..<n where c[i] > L {
                let e = sqrtPen[i] * (c[i] - L)
                s += e * e
            }
        }
        return s / wSum
    }

    func total(_ bands: [BandParams]) -> [Double] {
        var c = [Double](repeating: 0, count: grid.count)
        var tmp = [Double]()
        for b in bands {
            grid.responseDB(b.filter, into: &tmp)
            for i in 0..<c.count { c[i] += tmp[i] }
        }
        return c
    }

    func cost(_ bands: [BandParams]) -> Double { cost(total(bands)) }

    /// Plain weighted RMS of desired − correction (no penalty), in dB.
    func rms(_ bands: [BandParams]) -> Double {
        let c = total(bands)
        var s = 0.0
        for i in 0..<c.count { let e = sqrtW[i] * (desired[i] - c[i]); s += e * e }
        return (s / wSum).squareRoot()
    }

    // MARK: Levenberg–Marquardt

    /// Refines the parameters of `bands[active]` (others fixed) with projected LM.
    func refine(_ bands: inout [BandParams], active: [Int], maxIterations: Int) {
        guard !active.isEmpty, maxIterations > 0 else { return }
        let M = grid.count
        let hasPen = boostLimit != nil
        let L = boostLimit ?? 0
        let R = hasPen ? 2 * M : M
        let P = active.count * 3
        for j in active { bands[j] = project(bands[j]) }
        var resp = bands.map { grid.responseDB($0.filter) }
        func sum(_ rs: [[Double]]) -> [Double] {
            var c = [Double](repeating: 0, count: M)
            for r in rs { for i in 0..<M { c[i] += r[i] } }
            return c
        }
        var c = sum(resp)
        var curCost = cost(c)
        var lambda = 1e-2
        var J = [Double](repeating: 0, count: P * R)
        var r = [Double](repeating: 0, count: R)
        var tmp = [Double](repeating: 0, count: M)
        var A = [Double](repeating: 0, count: P * P)
        var Jt = [Double](repeating: 0, count: P * R)
        var g = [Double](repeating: 0, count: P)

        for _ in 0..<maxIterations {
            for i in 0..<M { r[i] = sqrtW[i] * (desired[i] - c[i]) }
            if hasPen { for i in 0..<M { r[M + i] = c[i] > L ? sqrtPen[i] * (c[i] - L) : 0 } }

            for (a, j) in active.enumerated() {
                for k in 0..<3 {
                    var b = bands[j]
                    let h = FitEngine.steps[k]
                    b[k] += h
                    grid.responseDB(b.filter, into: &tmp)
                    let col = (a * 3 + k) * R
                    let rj = resp[j]
                    J.withUnsafeMutableBufferPointer { Jp in
                        for i in 0..<M {
                            let dc = (tmp[i] - rj[i]) / h
                            Jp[col + i] = -sqrtW[i] * dc
                            if hasPen { Jp[col + M + i] = c[i] > L ? sqrtPen[i] * dc : 0 }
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
                    trialResp[j] = grid.responseDB(b.filter)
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
    func candidates(residual res: [Double]) -> [BandParams] {
        let M = res.count
        guard M > 1 else { return [] }
        let spacing = (grid.log2f[M - 1] - grid.log2f[0]) / Double(M - 1)
        struct Run { var start: Int; var end: Int; var area: Double }
        var runs = [Run]()
        var i = 0
        while i < M {
            let s = res[i] > 0 ? 1 : (res[i] < 0 ? -1 : 0)
            if s == 0 { i += 1; continue }
            var j = i
            var area = 0.0
            while j < M, (res[j] > 0 ? 1 : (res[j] < 0 ? -1 : 0)) == s {
                area += sqrtW[j] * sqrtW[j] * abs(res[j]) * spacing
                j += 1
            }
            runs.append(Run(start: i, end: j - 1, area: area))
            i = j
        }
        // Stable deterministic order: area descending, then start ascending.
        runs.sort { $0.area != $1.area ? $0.area > $1.area : $0.start < $1.start }

        let allowPeak = config.allowedKinds.contains(.peaking)
        let allowLS = config.allowedKinds.contains(.lowShelf)
        let allowHS = config.allowedKinds.contains(.highShelf)
        var out = [BandParams]()
        var usedRuns = 0
        for run in runs {
            if usedRuns >= 3 { break }
            var peak = run.start
            for k in run.start...run.end where abs(res[k]) > abs(res[peak]) { peak = k }
            let rp = res[peak]
            guard abs(rp) > 0.05 else { continue }
            var lo = peak, hi = peak
            while lo > run.start, abs(res[lo - 1]) >= abs(rp) / 2 { lo -= 1 }
            while hi < run.end, abs(res[hi + 1]) >= abs(rp) / 2 { hi += 1 }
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

    /// Adds filters one at a time until the filter budget is used, the error is below the stop
    /// threshold, or no candidate helps. Each addition is followed by a joint refinement.
    func greedyAdd(_ bands: inout [BandParams]) {
        while bands.count < config.maxFilters {
            let c = total(bands)
            let res = zip(desired, c).map { $0 - $1 }
            let curCost = cost(c)
            let curRMS = rms(bands)
            if curRMS < config.stopResidualDB { break }
            var best: [BandParams]? = nil
            var bestCost = curCost
            for cand in candidates(residual: res) {
                var trial = bands + [cand]
                refine(&trial, active: [trial.count - 1], maxIterations: 15)
                let tc = cost(trial)
                if tc < bestCost { bestCost = tc; best = trial }
            }
            guard var next = best, bestCost < curCost * (1 - 1e-3) else { break }
            refine(&next, active: Array(next.indices), maxIterations: 60)
            // Must beat prune's removal threshold (0.02 dB) so pruned filters are not re-added.
            if rms(next) > curRMS - 0.025 { break }
            bands = next
        }
    }

    /// Removes negligible filters, merges near-duplicates, and drops filters whose removal costs
    /// < 0.02 dB RMS. Returns true if anything changed.
    func prune(_ bands: inout [BandParams]) -> Bool {
        var changed = false
        let before = bands.count
        bands.removeAll { abs($0.gain) < config.minFilterGainDB }
        if bands.count != before { changed = true; refine(&bands, active: Array(bands.indices), maxIterations: 40) }

        while bands.count > 1 {
            let baseRMS = rms(bands)
            var bestOption: [BandParams]? = nil
            var bestRMS = Double.infinity
            // Merge candidates: adjacent peaking filters within 1/6 octave.
            let order = bands.indices.sorted { bands[$0].logF != bands[$1].logF ? bands[$0].logF < bands[$1].logF : $0 < $1 }
            for k in 0..<(order.count - 1) {
                let a = bands[order[k]], b = bands[order[k + 1]]
                guard a.kind == .peaking, b.kind == .peaking, (b.logF - a.logF) / log(2.0) < 1.0 / 6 else { continue }
                let wa = abs(a.gain) + 1e-9, wb = abs(b.gain) + 1e-9
                let merged = BandParams(kind: .peaking, logF: (wa * a.logF + wb * b.logF) / (wa + wb),
                                        gain: a.gain + b.gain, logQ: (a.logQ + b.logQ) / 2)
                var trial = bands.enumerated().filter { $0.offset != order[k] && $0.offset != order[k + 1] }.map(\.element)
                trial.append(project(merged))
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
        bands.removeAll { abs($0.gain) < config.minFilterGainDB }
        return bands
    }
}

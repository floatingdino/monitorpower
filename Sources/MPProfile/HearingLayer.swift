import Foundation
import MPCore

// HL1: the "My hearing" layer (docs/hearing-support.md). Pure, deterministic and dependency-free (MPCore only).
//
// Signal order per channel: fitted EQ → tone trims → hearing layer → preamp recomputed → limiter. The layer is a set
// of extra filters appended after the (trimmed) EQ, with the preamp lowered by exactly the extra headroom they need
// (`ToneTrimComposer.effective`), so it can never raise the peak level.
//
// * Gain rule (half-gain, conservative): gain = clamp(0.5 × (HL − 20), 0, 10) dB on the audiogram interpolated on log
//   frequency; 0 dB at 20 dB HL or better, never a cut, at most +10 dB. Below 250 Hz the 250 Hz gain tapers to 0 dB at
//   125 Hz; above 8 kHz the 8 kHz gain holds to 10 kHz, then tapers to 0 dB at 16 kHz (tapers linear on log f).
// * Filters: a fixed bank of peaking filters at the standard audiogram frequencies (Q 1.3: the doc's "≈ 1.4", tuned
//   down a little because it fits the octave-spaced low bands with less ripple), gains solved by a small weighted
//   least-squares iteration (damped Gauss–Newton inside Lawson's minimax reweighting) so the bank matches the gain
//   curve within 1 dB from 250 Hz to 8 kHz for realistic audiograms. Gain slopes steeper than ~15 dB per octave (e.g.
//   no gain at 1 kHz, the full +10 dB at 1.4 kHz) can't be followed that closely by octave-spaced bands; the fit then
//   rounds the corner (still deterministic, still no more than +10 dB plus the ripple). Bands with ~0 dB are dropped.
// * Per ear on headphones (left ear → left channel, right ear → right channel); on speakers (opt-in) both ears hear
//   both speakers, so one bank fitted to the power average of the two ears' gain curves goes on both channels.
// * Tinnitus notch (experimental): one peaking cut of `notchDepthDB`, one octave wide between its half-depth points,
//   on both channels.

/// The hearing layer's filters per output channel (empty = no change).
public struct HearingFilters: Equatable, Sendable {
    /// Filters appended after the left channel's EQ.
    public var left: [PEQFilter]
    /// Filters appended after the right channel's EQ.
    public var right: [PEQFilter]

    public init(left: [PEQFilter] = [], right: [PEQFilter] = []) { self.left = left; self.right = right }

    /// The same filters on both channels.
    public init(both: [PEQFilter]) { self.init(left: both, right: both) }

    /// No filters on either channel.
    public static let none = HearingFilters()

    public var isEmpty: Bool { left.isEmpty && right.isEmpty }

    /// The filters of `channel`.
    public subscript(channel: AudioChannel) -> [PEQFilter] { channel == .left ? left : right }
}

/// Builds the hearing layer (pure functions).
public enum HearingLayer {
    // MARK: Constants

    /// Thresholds at or better than this get no gain, dB HL.
    public static let noGainThresholdDB = 20.0
    /// Fraction of the loss above `noGainThresholdDB` given back as gain (the half-gain rule).
    public static let gainRatio = 0.5
    /// Largest gain at any frequency, dB.
    public static let maxGainDB = 10.0
    /// Gain is 0 dB at and below this frequency and rises (log f) to the 250 Hz value at `lowTaperEndHz`.
    public static let lowTaperStartHz = 125.0
    public static let lowTaperEndHz = 250.0
    /// The 8 kHz value holds up to `highHoldEndHz`, then tapers (log f) to 0 dB at `highTaperEndHz`.
    public static let highestAudiogramHz = 8_000.0
    public static let highHoldEndHz = 10_000.0
    public static let highTaperEndHz = 16_000.0
    /// Centres of the fixed peaking bank, Hz (the standard audiometric frequencies).
    public static let bankFrequencies = Audiogram.standardFrequencies
    /// Q of every bank filter.
    public static let bankQ = 1.3
    /// Band where the bank must match the gain curve (within `bankToleranceDB`), Hz.
    public static let fitBand: ClosedRange<Double> = 250...8_000
    public static let bankToleranceDB = 1.0
    /// A solved band whose |gain| is below this is dropped (and the rest re-solved), dB.
    public static let dropBelowDB = 0.1
    /// Depth of the tinnitus notch at its centre, dB (a cut).
    public static let notchDepthDB = 20.0
    /// Width of the tinnitus notch between its half-depth points, octaves.
    public static let notchBandwidthOctaves = 1.0
    /// Sample rate the bank is solved and the notch's Q is warped for when the caller has none.
    public static let defaultSampleRate = 48_000.0

    // MARK: Gain rule

    /// Half-gain rule for one threshold: clamp(0.5 × (HL − 20), 0, 10) dB.
    public static func gain(forThresholdDB hl: Double) -> Double {
        guard hl.isFinite else { return 0 }
        return min(max(gainRatio * (hl - noGainThresholdDB), 0), maxGainDB)
    }

    /// The taper weight (0…1) at `f`: 0 at/below 125 Hz, rising to 1 at 250 Hz, 1 up to 10 kHz, falling to 0 at 16 kHz.
    public static func taper(at f: Double) -> Double {
        guard f.isFinite, f > lowTaperStartHz else { return 0 }
        if f < lowTaperEndHz { return log(f / lowTaperStartHz) / log(lowTaperEndHz / lowTaperStartHz) }
        if f <= highHoldEndHz { return 1 }
        if f < highTaperEndHz { return 1 - log(f / highHoldEndHz) / log(highTaperEndHz / highHoldEndHz) }
        return 0
    }

    /// Target gain (dB, 0…10) for `audiogram` at `f`: the half-gain rule on the threshold interpolated on log f (the
    /// 250 Hz value below 250 Hz, the 8 kHz value above 8 kHz), times the taper. 0 for an empty audiogram.
    public static func gain(_ audiogram: Audiogram, at f: Double) -> Double {
        let w = taper(at: f)
        guard w > 0, let hl = audiogram.interpolatedThreshold(at: min(max(f, lowTaperEndHz), highestAudiogramHz)) else { return 0 }
        return gain(forThresholdDB: hl) * w
    }

    /// `gain(_:at:)` on every frequency.
    public static func gainCurve(_ audiogram: Audiogram, frequencies: [Double]) -> [Double] {
        frequencies.map { gain(audiogram, at: $0) }
    }

    /// Power average of two gains in dB: 10·log10((10^(a/10) + 10^(b/10)) / 2) (what both ears hear from one speaker).
    public static func powerAverage(_ a: Double, _ b: Double) -> Double {
        10 * log10((pow(10, a / 10) + pow(10, b / 10)) / 2)
    }

    /// Target gain curve of `settings` for one ear (headphones) or the ears' power average (`ear == nil`: speakers).
    /// Audiogram only: the notch is not part of the gain curve. Ignores `enabled` and the kind scope.
    public static func targetGain(_ settings: HearingSettings, ear: AudioChannel?, at f: Double) -> Double {
        if let ear { return gain(settings.audiogram(for: ear), at: f) }
        return powerAverage(gain(settings.audiogram(for: .left), at: f), gain(settings.audiogram(for: .right), at: f))
    }

    // MARK: Filter bank

    /// Peaking bank at `bankFrequencies` (Q `bankQ`) whose summed response matches `target` (dB) within ~1 dB over
    /// `fitBand`. Deterministic: a weighted least-squares fit (damped Gauss–Newton) on a 1/24-octave grid from 125 Hz to
    /// 16 kHz, reweighted towards the largest errors (Lawson's iteration, which approaches the minimax fit). Errors
    /// outside the fit band count `outsideWeight` as much. Bands below `dropBelowDB` are dropped and the rest re-solved.
    /// Empty when the target is ~0 everywhere.
    public static func bank(fitting target: (Double) -> Double, sampleRate: Double = defaultSampleRate) -> [PEQFilter] {
        bank(fitting: target, sampleRate: sampleRate, q: bankQ, outsideWeight: outsideWeight)
    }

    /// How much an error outside `fitBand` counts relative to one inside it.
    static let outsideWeight = 0.1

    static func bank(fitting target: (Double) -> Double, sampleRate: Double, q: Double, outsideWeight: Double) -> [PEQFilter] {
        let fs = sampleRate > 0 ? sampleRate : defaultSampleRate
        let grid = FrequencyGrid.logSpaced(fmin: lowTaperStartHz, fmax: min(highTaperEndHz, 0.45 * fs), pointsPerOctave: 24)
        let t = grid.map(target)
        guard (t.map(abs).max() ?? 0) >= dropBelowDB / 2 else { return [] }
        let e = grid.map { fitBand.contains($0) ? 1.0 : outsideWeight }
        // A band whose neighbourhood (one octave either side) needs no gain is left out from the start: it would only
        // be used to fine-tune its neighbours' skirts by a fraction of a dB.
        var centres = bankFrequencies.filter { fc in
            fc < 0.45 * fs && zip(grid, t).contains { f, g in f >= fc / 2 && f <= fc * 2 && abs(g) >= dropBelowDB / 2 }
        }
        guard !centres.isEmpty else { return [] }
        var gains = centres.map { target($0) }
        // Each pass either keeps every band (done) or drops at least one, so this ends with a solved set.
        for _ in 0...bankFrequencies.count {
            gains = minimaxFit(centres: centres, initial: gains, q: q, grid: grid, target: t, errorWeights: e, sampleRate: fs)
            let keep = gains.indices.filter { abs(gains[$0]) >= dropBelowDB }
            if keep.count == gains.count { break }
            centres = keep.map { centres[$0] }
            gains = keep.map { gains[$0] }
            if centres.isEmpty { break }
        }
        return zip(centres, gains).map { PEQFilter(kind: .peaking, frequency: $0, gainDB: round4($1), q: q) }
    }

    /// The bank for one audiogram (`bank(fitting:)` of `gain(_:at:)`).
    public static func bank(for audiogram: Audiogram, sampleRate: Double = defaultSampleRate) -> [PEQFilter] {
        guard !audiogram.isEmpty else { return [] }
        return bank(fitting: { gain(audiogram, at: $0) }, sampleRate: sampleRate)
    }

    /// Trigonometry of a grid at one sample rate, so band responses are cheap to evaluate repeatedly.
    struct GridTrig {
        let c1: [Double], s1: [Double], c2: [Double], s2: [Double]
        let sampleRate: Double
        init(_ grid: [Double], sampleRate fs: Double) {
            let w = grid.map { 2 * Double.pi * $0 / fs }
            c1 = w.map(cos); s1 = w.map(sin); c2 = w.map { cos(2 * $0) }; s2 = w.map { sin(2 * $0) }
            sampleRate = fs
        }
    }

    /// dB response of one bank band on the grid (same maths as `Biquad.magnitudeDB`, with the trigonometry cached).
    static func bandDB(_ centre: Double, _ gain: Double, q: Double, trig: GridTrig) -> [Double] {
        let b = Biquad(filter: PEQFilter(kind: .peaking, frequency: centre, gainDB: gain, q: q), sampleRate: trig.sampleRate)
        var out = [Double](repeating: 0, count: trig.c1.count)
        for j in out.indices {
            let nr = b.b0 + b.b1 * trig.c1[j] + b.b2 * trig.c2[j], ni = b.b1 * trig.s1[j] + b.b2 * trig.s2[j]
            let dr = 1 + b.a1 * trig.c1[j] + b.a2 * trig.c2[j], di = b.a1 * trig.s1[j] + b.a2 * trig.s2[j]
            out[j] = 10 * log10((nr * nr + ni * ni) / (dr * dr + di * di))
        }
        return out
    }

    /// Weighted least squares with Lawson's reweighting: each iteration takes one damped Gauss–Newton step on the
    /// current weights (the cascade's dB response is the sum of the bands' dB responses, so band i's Jacobian column
    /// only depends on band i; central difference), then multiplies every point's weight by its weighted error, which
    /// drives the fit towards the smallest maximum weighted error. Returns the best gains seen.
    static func minimaxFit(centres: [Double], initial: [Double], q: Double, grid: [Double], target: [Double],
                           errorWeights e: [Double], sampleRate fs: Double) -> [Double] {
        let n = centres.count, m = target.count
        guard n > 0 else { return [] }
        let trig = GridTrig(grid, sampleRate: fs)
        let lambda = 1e-6, h = 0.01
        var v = e.map { $0 * $0 }
        var g = initial, best = initial, bestErr = Double.infinity
        for _ in 0..<lawsonIterations {
            var r = target
            for i in 0..<n {
                let b = bandDB(centres[i], g[i], q: q, trig: trig)
                for j in 0..<m { r[j] -= b[j] }
            }
            var err = 0.0, total = 0.0
            for j in 0..<m {
                let we = e[j] * abs(r[j])
                err = max(err, we)
                v[j] *= we + 1e-9
                total += v[j]
            }
            if err < bestErr { bestErr = err; best = g }
            guard total > 0 else { break }
            for j in 0..<m { v[j] /= total }
            // Gauss–Newton step on the new weights.
            var J = [Double](repeating: 0, count: n * m)
            for i in 0..<n {
                let up = bandDB(centres[i], g[i] + h, q: q, trig: trig), dn = bandDB(centres[i], g[i] - h, q: q, trig: trig)
                for j in 0..<m { J[i * m + j] = (up[j] - dn[j]) / (2 * h) }
            }
            var A = [[Double]](repeating: [Double](repeating: 0, count: n), count: n)
            var rhs = [Double](repeating: 0, count: n)
            for i in 0..<n {
                for k in i..<n {
                    var s = 0.0
                    for j in 0..<m { s += v[j] * J[i * m + j] * J[k * m + j] }
                    A[i][k] = s; A[k][i] = s
                }
                A[i][i] += lambda
                var s = 0.0
                for j in 0..<m { s += v[j] * J[i * m + j] * r[j] }
                rhs[i] = s
            }
            guard let d = gaussianSolve(A, rhs) else { break }
            for i in 0..<n { g[i] = min(max(g[i] + d[i], -2 * maxGainDB), 2 * maxGainDB) }
        }
        return best
    }

    static let lawsonIterations = 40

    /// Solves A·x = b by Gaussian elimination with partial pivoting; nil when singular.
    static func gaussianSolve(_ A: [[Double]], _ b: [Double]) -> [Double]? {
        var a = A, x = b
        let n = b.count
        for c in 0..<n {
            guard let p = (c..<n).max(by: { abs(a[$0][c]) < abs(a[$1][c]) }), abs(a[p][c]) > 1e-12 else { return nil }
            a.swapAt(c, p); x.swapAt(c, p)
            for r in (c + 1)..<n where a[r][c] != 0 {
                let f = a[r][c] / a[c][c]
                for k in c..<n { a[r][k] -= f * a[c][k] }
                x[r] -= f * x[c]
            }
        }
        for c in stride(from: n - 1, through: 0, by: -1) {
            var s = x[c]
            for k in (c + 1)..<n { s -= a[c][k] * x[k] }
            x[c] = s / a[c][c]
        }
        return x
    }

    static func round4(_ v: Double) -> Double { (v * 10_000).rounded() / 10_000 }

    // MARK: Notch

    /// Q of a peaking filter whose half-depth points are `notchBandwidthOctaves` apart at `frequency` (RBJ cookbook
    /// bandwidth relation with its bilinear-warping correction): 1/Q = 2·sinh(ln2/2 · BW · w0/sin w0).
    public static func notchQ(frequency: Double, sampleRate: Double = defaultSampleRate) -> Double {
        let fs = sampleRate > 0 ? sampleRate : defaultSampleRate
        let w0 = 2 * Double.pi * min(frequency, 0.45 * fs) / fs
        return 1 / (2 * sinh(log(2) / 2 * notchBandwidthOctaves * w0 / sin(w0)))
    }

    /// The tinnitus notch filter: a peaking cut of `notchDepthDB` at the notch frequency, one octave wide.
    public static func notchFilter(_ notch: TinnitusNotch, sampleRate: Double = defaultSampleRate) -> PEQFilter {
        PEQFilter(kind: .peaking, frequency: notch.frequencyHz, gainDB: -notchDepthDB,
                  q: round4(notchQ(frequency: notch.frequencyHz, sampleRate: sampleRate)))
    }

    // MARK: Layer

    /// The layer's filters for a profile of `kind`: per ear on headphones, the ears' power average on both channels
    /// otherwise; the notch (when switched on) after the bank on both channels. `.none` when the layer is not active
    /// for `kind` (`HearingSettings.isActive(for:)`: off, nothing set up, or a non-headphone kind without
    /// `applyToSpeakers`).
    public static func filters(for settings: HearingSettings, kind: Profile.Kind,
                               sampleRate: Double = defaultSampleRate) -> HearingFilters {
        guard settings.isActive(for: kind) else { return .none }
        let notch = settings.activeNotch.map { [notchFilter($0, sampleRate: sampleRate)] } ?? []
        if kind == .headphones {
            let l = bank(for: settings.audiogram(for: .left), sampleRate: sampleRate)
            let r = settings.sameForBothEars ? l : bank(for: settings.audiogram(for: .right), sampleRate: sampleRate)
            return HearingFilters(left: l + notch, right: r + notch)
        }
        let bank = settings.audiogram(for: .left).isEmpty && settings.audiogram(for: .right).isEmpty ? []
            : bank(fitting: { targetGain(settings, ear: nil, at: $0) }, sampleRate: sampleRate)
        return HearingFilters(both: bank + notch)
    }
}

extension Profile {
    /// The profile with the hearing layer's `filters` appended to each channel's EQ and the preamp lowered by the
    /// extra headroom they need (`ToneTrimComposer.effective`: never raised). Apply it to the trimmed profile
    /// (`applyingTrims(headroom:)` first). Empty filters return `self` unchanged. When both channels get the same
    /// filters the base EQ and every override are composed in place; otherwise each channel's effective EQ is composed
    /// and stored as `stereoEQ` (left as base, right as an override when different). A render copy: never saved and
    /// never exported.
    public func applyingHearing(_ filters: HearingFilters, headroom: ToneTrimComposer.Headroom) -> Profile {
        guard !filters.isEmpty else { return self }
        var p = self
        if filters.left == filters.right {
            let f = filters.left
            p.baseEQ = ToneTrimComposer.effective(baseEQ, shelves: f, headroom: headroom)
            if var o = channelOverrides {
                o.left = o.left.map { ToneTrimComposer.effective($0, shelves: f, headroom: headroom) }
                o.right = o.right.map { ToneTrimComposer.effective($0, shelves: f, headroom: headroom) }
                p.channelOverrides = o
            }
            return p
        }
        // Different filters per ear: each channel needs its own headroom, but both channels take the larger preamp
        // drop, so the layer never shifts the left/right balance (the ear with more boost is not turned down).
        let l0 = eq(for: .left), r0 = eq(for: .right)
        var l = ToneTrimComposer.effective(l0, shelves: filters.left, headroom: headroom)
        var r = ToneTrimComposer.effective(r0, shelves: filters.right, headroom: headroom)
        let drop = min(l.preampDB - l0.preampDB, r.preampDB - r0.preampDB, 0)
        l.preampDB = l0.preampDB + drop
        r.preampDB = r0.preampDB + drop
        p.stereoEQ = StereoEQ(left: l, right: r)
        return p
    }

    /// `applyingHearing(_:headroom:)` with the layer built for this profile's kind (`HearingLayer.filters(for:kind:)`,
    /// at the recipe's sample rate, else 48 kHz). Returns `self` unchanged when the layer isn't active for this kind.
    public func applyingHearing(_ settings: HearingSettings, headroom: ToneTrimComposer.Headroom) -> Profile {
        guard settings.isActive(for: kind) else { return self }
        return applyingHearing(HearingLayer.filters(for: settings, kind: kind,
                                                    sampleRate: fitRecipe?.sampleRate ?? HearingLayer.defaultSampleRate),
                               headroom: headroom)
    }
}

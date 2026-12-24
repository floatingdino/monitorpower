import Foundation
import RTCore

/// SB5: level, delay and polarity of a subwoofer relative to the main speakers, from two measurements at the listening
/// position (`docs/subwoofers.md`).
///
/// Both measurements must be full range (no crossover applied) and share one time base: taken with the loopback timing
/// reference (`PhaseReference.timingReference`), so their phase still contains each speaker's acoustic delay. Without
/// phase the delay can't be found and ``solve(mains:sub:options:)`` throws.
///
/// 1. **Level**: the sub's mean level over the octave below the crossover is matched to the mains' mean level over
///    the octave above it.
/// 2. **Delay and polarity**: every relative delay in ±``Options/maxDelayMS`` (``Options/stepMS`` steps) and both
///    polarities are scored by the mean loss of the predicted sum against a perfect coherent sum,
///    `20 log10(|M·HP| + |S·LP·g|) − 20 log10|M·HP + S·LP·g·(±1)·e^{−j2πfτ}|` (≥ 0 dB), over one octave either side of
///    the crossover. The lowest loss wins; among candidates within ``Options/tieDB`` of it (default 0: exact ties only, since the
///    loss is very flat near the optimum and any band biases the delay towards zero), the smallest |delay|.
///
/// A positive ``relativeDelayMS`` delays the sub; a negative one means the sub's sound arrives late, so the mains are
/// delayed instead (``mainsDelayMS``).
public struct SubwooferAlignment: Equatable, Sendable {
    public struct Options: Equatable, Sendable {
        public var crossover: Crossover
        /// The mains are high-passed (false: full-range mains, only the sub is filtered).
        public var highPassMains: Bool
        /// Search range for the relative delay, ms (both directions).
        public var maxDelayMS: Double
        /// Search step, ms.
        public var stepMS: Double
        /// Candidates within this much of the best loss count as ties (the smallest |delay| wins), dB.
        public var tieDB: Double
        /// Sub level range the result is clamped to, dB (the profile's `Subwoofer.levelRange`).
        public var levelRange: ClosedRange<Double>
        /// Rate the crossover filters are evaluated at.
        public var sampleRate: Double

        public init(crossover: Crossover = Crossover(), highPassMains: Bool = true, maxDelayMS: Double = 10,
                    stepMS: Double = 0.02, tieDB: Double = 0, levelRange: ClosedRange<Double> = -20...10,
                    sampleRate: Double = 48_000) {
            self.crossover = crossover; self.highPassMains = highPassMains
            self.maxDelayMS = max(0, maxDelayMS); self.stepMS = max(0.001, stepMS); self.tieDB = max(0, tieDB)
            self.levelRange = levelRange; self.sampleRate = sampleRate
        }
    }

    public enum SolveError: Error, Equatable, CustomStringConvertible {
        /// A measurement has no phase (not taken with a timing reference, or magnitude-only like a moving-mic average).
        case noPhase(which: String)
        /// The measurements don't both cover the crossover region.
        case noOverlap(region: ClosedRange<Double>)

        public var description: String {
            switch self {
            case let .noPhase(w):
                return "the \(w) measurement has no phase: measure with the loopback timing reference to align a subwoofer"
            case let .noOverlap(r):
                return String(format: "the measurements don't both cover %.0f–%.0f Hz around the crossover", r.lowerBound, r.upperBound)
            }
        }
    }

    /// Gain to give the sub, dB (clamped to ``Options/levelRange``).
    public var levelDB: Double
    /// Relative delay, ms: > 0 delays the sub, < 0 delays the mains.
    public var relativeDelayMS: Double
    /// Polarity of the sub inverted.
    public var inverted: Bool
    /// Mean summation loss over the crossover region at the chosen setting, dB (0 = perfect).
    public var lossDB: Double
    /// Worst single-frequency loss in the region, dB, and where.
    public var worstLossDB: Double
    public var worstLossFrequency: Double
    /// Mean loss of the best candidate with the other polarity, dB (how clear the polarity choice is).
    public var otherPolarityLossDB: Double
    /// Predicted mains + sub magnitude/phase over the range both measurements cover (up to four octaves above the
    /// crossover), with the crossover, level, delay and polarity applied.
    public var predictedSum: FrequencyResponse
    /// Things to check before applying (level clamped, delay at the edge of the range, a large loss).
    public var warnings: [String]

    /// Delay to give the sub, ms (≥ 0).
    public var subDelayMS: Double { max(0, relativeDelayMS) }
    /// Delay to add to both main channels, ms (≥ 0).
    public var mainsDelayMS: Double { max(0, -relativeDelayMS) }

    /// Loss above which the result carries a warning, dB.
    public static let largeLossDB = 1.5

    /// The level step on its own: the gain that brings the sub's mean level over the octave below the crossover to the
    /// mains' mean level over the octave above it, dB, as measured (`raw`) and clamped to `levelRange`. Magnitudes
    /// only, so it also serves measurements without phase or a shared time base (where the delay can't be solved).
    public static func matchedLevel(mains: FrequencyResponse, sub: FrequencyResponse, crossover: Crossover = Crossover(),
                                    levelRange: ClosedRange<Double> = -20...10) -> (raw: Double, clamped: Double) {
        let fc = crossover.frequency
        func meanDB(_ r: FrequencyResponse, _ band: ClosedRange<Double>) -> Double {
            let g = FrequencyGrid.logSpaced(fmin: band.lowerBound, fmax: band.upperBound, pointsPerOctave: 24)
            let v = g.compactMap { r.magnitude(at: $0) }
            return v.reduce(0, +) / Double(max(1, v.count))
        }
        let raw = meanDB(mains, fc...(2 * fc)) - meanDB(sub, (fc / 2)...fc)
        return (raw, min(max(raw, levelRange.lowerBound), levelRange.upperBound))
    }

    /// Solves level, delay and polarity for `sub` against `mains` (see the type overview).
    public static func solve(mains: FrequencyResponse, sub: FrequencyResponse, options: Options = Options()) throws -> SubwooferAlignment {
        guard mains.phaseDeg != nil else { throw SolveError.noPhase(which: "main speakers'") }
        guard sub.phaseDeg != nil else { throw SolveError.noPhase(which: "subwoofer") }
        let fc = options.crossover.frequency
        let region = (fc / 2)...(fc * 2)
        let lo = max(mains.frequencies.first ?? .infinity, sub.frequencies.first ?? .infinity)
        let hi = min(mains.frequencies.last ?? 0, sub.frequencies.last ?? 0)
        guard lo <= region.lowerBound * 1.001, hi >= region.upperBound * 0.999 else { throw SolveError.noOverlap(region: region) }

        let (rawLevel, level) = matchedLevel(mains: mains, sub: sub, crossover: options.crossover, levelRange: options.levelRange)
        let g = pow(10, level / 20)

        // Complex responses on the region grid, crossover applied.
        let grid = FrequencyGrid.logSpaced(fmin: region.lowerBound, fmax: region.upperBound, pointsPerOctave: 24)
        let (m, s) = branches(mains: mains, sub: sub, grid: grid, options: options, subGain: g)
        let coherent = zip(m, s).map { 20 * log10(max(1e-12, $0.magnitude + $1.magnitude)) }

        func losses(delayMS d: Double, sign: Double) -> [Double] {
            grid.indices.map { k in
                let w = -2 * Double.pi * grid[k] * d / 1000
                let h = m[k] + s[k] * Complex(re: cos(w) * sign, im: sin(w) * sign)
                return coherent[k] - 20 * log10(max(1e-12, h.magnitude))
            }
        }
        let steps = Int((options.maxDelayMS / options.stepMS).rounded())
        var scored: [(d: Double, sign: Double, loss: Double)] = []
        scored.reserveCapacity(2 * (2 * steps + 1))
        for sign in [1.0, -1.0] {
            for k in -steps...steps {
                let d = Double(k) * options.stepMS
                let l = losses(delayMS: d, sign: sign)
                scored.append((d, sign, l.reduce(0, +) / Double(l.count)))
            }
        }
        let best = scored.map(\.loss).min()!
        let pick = scored.filter { $0.loss <= best + options.tieDB }.min {
            abs($0.d) != abs($1.d) ? abs($0.d) < abs($1.d) : $0.loss < $1.loss
        }!
        let other = scored.filter { $0.sign != pick.sign }.map(\.loss).min()!
        let chosen = losses(delayMS: pick.d, sign: pick.sign)
        let worst = chosen.indices.max { chosen[$0] < chosen[$1] }!

        // Predicted sum over the shared range, up to four octaves above the crossover.
        let pLo = max(lo, 10), pHi = min(hi, fc * 16)
        let pGrid = FrequencyGrid.logSpaced(fmin: pLo, fmax: max(pLo * 1.01, pHi), pointsPerOctave: 24)
        let (pm, ps) = branches(mains: mains, sub: sub, grid: pGrid, options: options, subGain: g)
        var mag: [Double] = [], ph: [Double] = []
        for k in pGrid.indices {
            let w = -2 * Double.pi * pGrid[k] * pick.d / 1000
            let h = pm[k] + ps[k] * Complex(re: cos(w) * pick.sign, im: sin(w) * pick.sign)
            mag.append(20 * log10(max(1e-12, h.magnitude))); ph.append(h.phase * 180 / .pi)
        }

        var warnings: [String] = []
        if level != rawLevel {
            warnings.append(String(format: "the sub needs %+.1f dB, beyond its %+.0f…%+.0f dB range: adjust the sub's own gain knob",
                                   rawLevel, options.levelRange.lowerBound, options.levelRange.upperBound))
        }
        if abs(pick.d) >= options.maxDelayMS - options.stepMS / 2 {
            warnings.append(String(format: "the delay is at the edge of the ±%.0f ms search range: check the measurements' timing reference", options.maxDelayMS))
        }
        if best > largeLossDB {
            warnings.append(String(format: "mains and sub lose %.1f dB on average around the crossover (worst %.1f dB at %.0f Hz): "
                                   + "try another crossover frequency or sub position", best, chosen[worst], grid[worst]))
        }
        return SubwooferAlignment(levelDB: level, relativeDelayMS: pick.d, inverted: pick.sign < 0, lossDB: pick.loss,
                                  worstLossDB: chosen[worst], worstLossFrequency: grid[worst], otherPolarityLossDB: other,
                                  predictedSum: FrequencyResponse(frequencies: pGrid, magnitudeDB: mag, phaseDeg: ph),
                                  warnings: warnings)
    }

    /// Mains × high-pass (when high-passed) and sub × low-pass × gain on `grid`, as complex values.
    private static func branches(mains: FrequencyResponse, sub: FrequencyResponse, grid: [Double], options: Options,
                                 subGain g: Double) -> (mains: [Complex], sub: [Complex]) {
        let rm = mains.resampled(to: grid)!, rs = sub.resampled(to: grid)!
        let x = options.crossover, fs = options.sampleRate
        func complex(_ r: FrequencyResponse, _ k: Int) -> Complex {
            let a = pow(10, r.magnitudeDB[k] / 20), p = (r.phaseDeg?[k] ?? 0) * .pi / 180
            return Complex(re: a * cos(p), im: a * sin(p))
        }
        var m: [Complex] = [], s: [Complex] = []
        for k in grid.indices {
            var hm = complex(rm, k)
            if options.highPassMains { hm = hm * x.complexResponse(highPass: true, at: grid[k], sampleRate: fs) }
            m.append(hm)
            s.append(complex(rs, k) * x.complexResponse(highPass: false, at: grid[k], sampleRate: fs) * g)
        }
        return (m, s)
    }
}

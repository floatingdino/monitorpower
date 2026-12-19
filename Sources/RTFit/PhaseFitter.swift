import Foundation
import RTCore

// T79: opt-in low-frequency excess-phase correction (docs/phase-correction.md).
//
// The fitter looks at the phase of several sweep positions of one speaker. Per position it removes what a
// magnitude EQ already accounts for (the minimum phase of the measured magnitude), a pure delay and a polarity flip.
// What is left is the excess phase. Only the part that is the same at every position belongs to the speaker; that
// part, between `fmin` and `fmax`, is what the correction undoes. Everything else makes the fitter refuse.

/// Settings of ``PhaseFitter``.
public struct PhaseFitConfig: Codable, Equatable, Sendable {
    /// Lower edge of the band that may be corrected, Hz (raised to the measurements' usable range).
    public var fmin: Double
    /// Upper edge of the band that may be corrected, Hz. Above it the correction is exactly zero.
    public var fmax: Double
    /// Fewest positions with phase. One or two positions cannot separate the speaker from the room.
    public var minPositions: Int
    /// Agreement between positions needed for full weight (resultant length of the positions' excess-phase
    /// phasors, 0…1). The weight fades to zero 0.15 below it.
    public var minCoherence: Double
    /// Narrowest contiguous band the positions must agree over, octaves.
    public var minBandOctaves: Double
    /// Smallest correction worth its latency, degrees. A quarter turn: room reflections alone leave tens of degrees
    /// of shared excess phase (43° in the simulated small room), while the all-pass of a crossover or a filter is 180°
    /// or 360°.
    public var minCorrectionDeg: Double
    /// Largest latency the correction may add, ms.
    public var maxLatencyMS: Double
    /// Largest magnitude error of the realised all-pass, dB (20 Hz and up).
    public var maxRippleDB: Double
    /// Largest phase error of the realised filter against the request, degrees.
    public var maxPhaseErrorDeg: Double
    /// Smoothing of the excess phase across frequency, octaves.
    public var smoothingOctaves: Double
    /// Band the pure delay and the polarity are estimated in, Hz (above the corrected band).
    public var referenceBandMin: Double
    public var referenceBandMax: Double
    /// Sample rate the filter is checked at, Hz.
    public var sampleRate: Double

    public init(fmin: Double = 20, fmax: Double = 500, minPositions: Int = 3, minCoherence: Double = 0.85,
                minBandOctaves: Double = 1, minCorrectionDeg: Double = 90, maxLatencyMS: Double = 20,
                maxRippleDB: Double = 0.3, maxPhaseErrorDeg: Double = 15, smoothingOctaves: Double = 1.0 / 3,
                referenceBandMin: Double = 1000, referenceBandMax: Double = 8000, sampleRate: Double = 48_000) {
        self.fmin = fmin; self.fmax = fmax; self.minPositions = minPositions; self.minCoherence = minCoherence
        self.minBandOctaves = minBandOctaves; self.minCorrectionDeg = minCorrectionDeg
        self.maxLatencyMS = maxLatencyMS; self.maxRippleDB = maxRippleDB; self.maxPhaseErrorDeg = maxPhaseErrorDeg
        self.smoothingOctaves = smoothingOctaves; self.referenceBandMin = referenceBandMin
        self.referenceBandMax = referenceBandMax; self.sampleRate = sampleRate
    }
}

/// One microphone position of one speaker, as the phase fitter needs it.
public struct PhasePosition: Equatable, Sendable {
    /// Response with phase referenced to the impulse-response peak (RTMeasure's default). Use the response as
    /// measured, *before* a magnitude-only microphone calibration: the minimum phase is computed from this magnitude,
    /// so the microphone's own minimum-phase roll-off cancels only when magnitude and phase belong together.
    public var response: FrequencyResponse
    /// Where the measurement's SNR is good enough (`QualityReport.usableRange`); nil = the whole response.
    public var usableRange: ClosedRange<Double>?
    /// The measurement's quality verdict was "fail".
    public var failed: Bool

    public init(response: FrequencyResponse, usableRange: ClosedRange<Double>? = nil, failed: Bool = false) {
        self.response = response; self.usableRange = usableRange; self.failed = failed
    }
}

/// The correction for one channel: the phase to add, on ascending frequencies. Zero at the last point; constant
/// below the first (the realised filter relaxes to a multiple of 360° towards DC, see `PhaseFIR.phaseDeg`).
public struct PhaseCurve: Codable, Equatable, Sendable {
    public var frequencies: [Double]
    public var phaseDeg: [Double]

    public init(frequencies: [Double], phaseDeg: [Double]) {
        precondition(frequencies.count == phaseDeg.count)
        self.frequencies = frequencies; self.phaseDeg = phaseDeg
    }
}

/// What the fitter found for one channel.
public struct PhaseChannelFit: Codable, Equatable, Sendable {
    /// The correction.
    public var curve: PhaseCurve
    /// Band the positions agree over (the corrected band), Hz.
    public var bandMin: Double
    public var bandMax: Double
    /// Positions used.
    public var positions: Int
    /// Mean agreement between positions over the band (0…1).
    public var meanCoherence: Double
    /// Largest phase the correction adds, degrees (absolute).
    public var maxCorrectionDeg: Double
    /// Largest group delay the correction removes, ms.
    public var maxGroupDelayMS: Double
}

/// Result of ``PhaseFitter``.
public struct PhaseFit: Codable, Equatable, Sendable {
    /// Latency the correction adds to both channels, ms.
    public var latencyMS: Double
    public var left: PhaseChannelFit
    /// nil = one correction for both channels (single measurement set or a linked fit).
    public var right: PhaseChannelFit?
    /// Magnitude error of the realised filters at `sampleRate`, dB.
    public var rippleDB: Double
    /// Phase error of the realised filters against the request, degrees.
    public var phaseErrorDeg: Double
    /// Rate the filters were checked at, Hz.
    public var sampleRate: Double
}

/// Why the fitter refused. The description is meant to be shown to the user as is.
public indirect enum PhaseFitRefusal: Error, Equatable, CustomStringConvertible, Sendable {
    /// No position carries usable phase (moving-mic average, imported curve, power-averaged file…).
    case noPhaseData(String)
    /// Fewer positions with phase than needed.
    case tooFewPositions(found: Int, needed: Int)
    /// A measurement's quality verdict is "fail".
    case measurementFailed
    /// The usable range leaves no band to correct.
    case noUsableBand(String)
    /// The positions' excess phase does not agree over a wide enough band.
    case positionsDisagree(octaves: Double, neededOctaves: Double, bestCoherence: Double)
    /// The agreed excess phase is too small to be worth the latency.
    case nothingToCorrect(maxDeg: Double, thresholdDeg: Double)
    /// No latency up to the cap realises the correction within tolerance.
    case latencyExceeded(capMS: Double)
    /// A left/right fit where one channel was refused ("left" / "right").
    case channel(String, PhaseFitRefusal)

    public var description: String {
        switch self {
        case .noPhaseData(let why): return "Phase correction needs sweep measurements with phase: \(why)."
        case let .tooFewPositions(found, needed):
            return "Phase correction needs at least \(needed) microphone positions measured with sweeps; found \(found). "
                + "One position cannot tell the speaker from the room."
        case .measurementFailed: return "Phase correction refused: a measurement failed its quality checks. Re-measure first."
        case .noUsableBand(let why): return "Phase correction refused: \(why)."
        case let .positionsDisagree(o, need, best):
            return String(format: "Phase correction refused: the positions' phase agrees over only %.1f octaves "
                          + "(needs %.1f; best agreement %.2f). The phase here belongs to the room, not the speaker.",
                          o, need, best)
        case let .nothingToCorrect(m, t):
            return String(format: "Phase correction is not needed: the speaker's excess phase is at most %.0f° "
                          + "(below the %.0f° worth correcting).", m, t)
        case .latencyExceeded(let cap):
            return String(format: "Phase correction refused: it would need more than the %.0f ms latency limit.", cap)
        case let .channel(name, reason): return "\(name) speaker: \(reason.description)"
        }
    }
}

/// Excess phase of one position (see ``PhaseFitter/excessPhase(of:usableRange:config:)``).
public struct ExcessPhase: Equatable, Sendable {
    public var frequencies: [Double]
    /// Measured phase − minimum phase − delay − polarity, degrees (unwrapped along frequency).
    public var phaseDeg: [Double]
    /// The pure delay that was removed, seconds (relative to the IR peak).
    public var delaySeconds: Double
    /// A polarity flip was removed. Only meaningful for a clean (anechoic or synthetic) response: reflections make
    /// the reference band's phase too ragged to tell, which is why the fit ignores constant offsets.
    public var inverted: Bool
}

/// Fits the opt-in excess-phase correction. Deterministic.
public enum PhaseFitter {
    /// Fits one correction from one speaker's positions.
    public static func fit(positions: [PhasePosition], config: PhaseFitConfig = PhaseFitConfig()) throws -> PhaseFit {
        let ch = try channelFit(positions, config)
        let real = try realise([ch.curve], config)
        return PhaseFit(latencyMS: real.latencyMS, left: ch, right: nil, rippleDB: real.rippleDB,
                        phaseErrorDeg: real.phaseErrorDeg, sampleRate: config.sampleRate)
    }

    /// Fits a left/right pair. Both channels must be supported: correcting one speaker's phase and not the other's
    /// would add an inter-channel phase difference. Both get the same latency.
    public static func fit(left: [PhasePosition], right: [PhasePosition],
                           config: PhaseFitConfig = PhaseFitConfig()) throws -> PhaseFit {
        let l: PhaseChannelFit, r: PhaseChannelFit
        do { l = try channelFit(left, config) } catch let e as PhaseFitRefusal { throw PhaseFitRefusal.channel("Left", e) }
        do { r = try channelFit(right, config) } catch let e as PhaseFitRefusal { throw PhaseFitRefusal.channel("Right", e) }
        let real = try realise([l.curve, r.curve], config)
        return PhaseFit(latencyMS: real.latencyMS, left: l, right: r, rippleDB: real.rippleDB,
                        phaseErrorDeg: real.phaseErrorDeg, sampleRate: config.sampleRate)
    }

    // MARK: Per position

    /// Minimum phase (degrees) of a magnitude response at its own frequencies (Hilbert transform of the log
    /// magnitude via the real cepstrum on a linear grid up to the last frequency). Below `trustedFrom` the measured
    /// magnitude is replaced by the slope of the half octave above it (0…30 dB/octave of roll-off), because the
    /// noise there would otherwise bend the phase above it.
    public static func minimumPhaseDeg(frequencies f: [Double], magnitudeDB m: [Double], trustedFrom: Double) -> [Double] {
        precondition(f.count == m.count && f.count >= 2)
        let n = 1 << 16, half = n / 2
        let binHz = f[f.count - 1] / Double(half)
        let iLo = f.firstIndex { $0 >= trustedFrom } ?? 0
        let fA = f[iLo]
        // Least-squares slope (dB/octave) over [fA, fA·√2].
        var sx = 0.0, sy = 0.0, sxx = 0.0, sxy = 0.0, cnt = 0.0
        for i in iLo..<f.count where f[i] <= fA * 2.0.squareRoot() {
            let x = log2(f[i] / fA)
            sx += x; sy += m[i]; sxx += x * x; sxy += x * m[i]; cnt += 1
        }
        let den = cnt * sxx - sx * sx
        let slope = cnt >= 2 && den > 1e-12 ? min(max((cnt * sxy - sx * sy) / den, 0), 30) : 0
        let k20 = log(10.0) / 20
        var logMag = [Double](repeating: 0, count: n)
        var j = iLo
        for k in 1...half {
            let fk = Double(k) * binHz
            var v: Double
            if fk <= fA {
                v = max(m[iLo] + slope * log2(fk / fA), m[iLo] - 80)
            } else {
                while j < f.count - 2 && f[j + 1] < fk { j += 1 }
                let t = min(1, max(0, log(fk / f[j]) / log(f[j + 1] / f[j])))
                v = m[j] + (m[j + 1] - m[j]) * t
            }
            v = min(max(v, -200), 100) * k20
            logMag[k] = v
            if k < half { logMag[n - k] = v }
        }
        logMag[0] = logMag[1]
        let cep = FFT.inverse(real: logMag, imag: [Double](repeating: 0, count: n)).real
        var folded = [Double](repeating: 0, count: n)
        folded[0] = cep[0]
        for k in 1..<half { folded[k] = 2 * cep[k] }
        folded[half] = cep[half]
        let spec = FFT.forward(real: folded).imag
        return f.map { fi in
            let pos = min(Double(half), fi / binHz)
            let k = min(half - 1, Int(pos))
            let t = pos - Double(k)
            return (spec[k] + (spec[k + 1] - spec[k]) * t) * 180 / .pi
        }
    }

    /// Excess phase of one position: measured phase minus the minimum phase of its magnitude, minus the delay and
    /// polarity estimated over the configuration's reference band. nil when the response has no phase or does not
    /// reach into the reference band.
    public static func excessPhase(of response: FrequencyResponse, usableRange: ClosedRange<Double>? = nil,
                                   config: PhaseFitConfig = PhaseFitConfig()) -> ExcessPhase? {
        guard let wrapped = response.phaseDeg, response.count >= 16, wrapped.count == response.count,
              wrapped.contains(where: { $0 != 0 }) else { return nil }
        let f = response.frequencies
        let lowEdge = max(f[0], usableRange?.lowerBound ?? f[0])
        let unwrapped = FrequencyResponse.unwrapPhase(wrapped)
        let minPh = minimumPhaseDeg(frequencies: f, magnitudeDB: response.magnitudeDB, trustedFrom: lowEdge)
        var e = zip(unwrapped, minPh).map { $0 - $1 }
        let refLo = config.referenceBandMin
        let refHi = min(config.referenceBandMax, f[f.count - 1] * 0.9, usableRange?.upperBound ?? .infinity)
        let idx = f.indices.filter { f[$0] >= refLo && f[$0] <= refHi }
        guard idx.count >= 8 else { return nil }
        // ε = a + b·f over the reference band.
        var sx = 0.0, sy = 0.0, sxx = 0.0, sxy = 0.0
        for i in idx { sx += f[i]; sy += e[i]; sxx += f[i] * f[i]; sxy += f[i] * e[i] }
        let c = Double(idx.count), den = c * sxx - sx * sx
        guard den > 0 else { return nil }
        let a = (sy * sxx - sx * sxy) / den
        // The intercept is a multiple of 360° (unwrapping) plus 0° or 180° (polarity); snap it and refit the slope.
        let a0 = FrequencyResponse.wrapPhase(a)
        let inverted = abs(a0) > 90
        let snapped = (a - a0) + (inverted ? (a0 > 0 ? 180 : -180) : 0)
        var num = 0.0
        for i in idx { num += (e[i] - snapped) * f[i] }
        // The phase is already referenced to the impulse-response peak, so the remaining arrival-time error is a
        // fraction of a sample. Reflections make the reference band's phase ragged enough to suggest far more;
        // believing that would tilt the low-frequency phase differently at every position.
        let bMax = 360 * maxArrivalTrimSeconds
        let b = min(bMax, max(-bMax, num / sxx))
        for i in e.indices { e[i] -= snapped + b * f[i] }
        return ExcessPhase(frequencies: f, phaseDeg: e, delaySeconds: -b / 360, inverted: inverted)
    }

    /// Largest arrival-time trim `excessPhase` applies on top of the peak reference, seconds (about two samples at
    /// 44.1 kHz).
    static let maxArrivalTrimSeconds = 50e-6

    // MARK: Per channel

    static let gridPointsPerOctave = 24.0

    static func channelFit(_ positions: [PhasePosition], _ cfg: PhaseFitConfig) throws -> PhaseChannelFit {
        guard !positions.isEmpty else { throw PhaseFitRefusal.noPhaseData("there is no measurement") }
        if positions.contains(where: \.failed) { throw PhaseFitRefusal.measurementFailed }
        let withPhase = positions.filter { p in p.response.phaseDeg?.contains(where: { $0 != 0 }) ?? false }
        guard !withPhase.isEmpty else {
            throw PhaseFitRefusal.noPhaseData("these measurements are magnitude only (moving-mic, imported or power-averaged data)")
        }
        guard withPhase.count >= cfg.minPositions else {
            throw PhaseFitRefusal.tooFewPositions(found: withPhase.count, needed: cfg.minPositions)
        }
        let excess: [(ExcessPhase, ClosedRange<Double>)] = withPhase.compactMap { p in
            guard let e = excessPhase(of: p.response, usableRange: p.usableRange, config: cfg) else { return nil }
            let lo = max(e.frequencies[0], p.usableRange?.lowerBound ?? 0)
            let hi = min(e.frequencies[e.frequencies.count - 1], p.usableRange?.upperBound ?? .infinity)
            return hi > lo ? (e, lo...hi) : nil
        }
        guard excess.count >= cfg.minPositions else {
            throw PhaseFitRefusal.noPhaseData(String(format: "only %d of %d positions reach the %.0f–%.0f Hz band the delay is estimated in",
                                                     excess.count, withPhase.count, cfg.referenceBandMin, cfg.referenceBandMax))
        }
        // Every position must be usable where we correct.
        let fLo = max(cfg.fmin, excess.map { $0.1.lowerBound }.max() ?? cfg.fmin)
        let fHi = min(cfg.fmax, excess.map { $0.1.upperBound }.min() ?? cfg.fmax)
        guard fHi > fLo * pow(2, cfg.minBandOctaves) else {
            throw PhaseFitRefusal.noUsableBand(String(format: "the measurements are usable from %.0f Hz, which leaves less than "
                                                      + "%.1f octaves below %.0f Hz", fLo, cfg.minBandOctaves, cfg.fmax))
        }
        let ppo = gridPointsPerOctave
        let grid = FrequencyGrid.logSpaced(fmin: fLo, fmax: fHi, pointsPerOctave: ppo)
        // Each position's excess phase on the grid (unwrapped, degrees).
        let phases: [[Double]] = excess.map { e, _ in
            var j = 0
            let ef = e.frequencies
            return grid.map { fg in
                while j < ef.count - 2 && ef[j + 1] < fg { j += 1 }
                let t = min(1, max(0, log(fg / ef[j]) / log(ef[j + 1] / ef[j])))
                return e.phaseDeg[j] + (e.phaseDeg[j + 1] - e.phaseDeg[j]) * t
            }
        }
        // Agreement is judged on how the phase *changes* with frequency, not on its absolute value: a position's
        // constant offset (polarity, a whole turn left behind by a reflection's non-minimum-phase zero further up,
        // the arrival-time estimate) says nothing about the speaker and is not corrected anyway, since the
        // correction is built from increments. Per grid point: the phase change across the surrounding
        // 2 × `smoothingOctaves` span, compared between positions as phasors (1 = identical, ~0.85 = about 30° of
        // spread).
        let span = max(1, Int((cfg.smoothingOctaves * ppo).rounded()))
        var coh = [Double](repeating: 0, count: grid.count)
        for g in grid.indices {
            let lo = max(0, g - span), hi = min(grid.count - 1, g + span)
            var re = 0.0, im = 0.0
            for p in phases { let d = (p[lo] - p[hi]) * .pi / 180; re += cos(d); im += sin(d) }
            coh[g] = hypot(re, im) / Double(phases.count)
        }
        let c1 = cfg.minCoherence, c0 = cfg.minCoherence - 0.15
        let weight = coh.map { r -> Double in
            let t = min(1, max(0, (r - c0) / (c1 - c0)))
            return t * t * (3 - 2 * t)
        }
        // Longest contiguous run with weight ≥ 0.5.
        var best: Range<Int>? = nil
        var start: Int? = nil
        for g in 0...grid.count {
            let ok = g < grid.count && weight[g] >= 0.5
            if ok { if start == nil { start = g } } else if let s = start {
                if best == nil || (g - s) > best!.count { best = s..<g }
                start = nil
            }
        }
        let bestCoh = coh.max() ?? 0
        guard let run = best, run.count >= 2 else {
            throw PhaseFitRefusal.positionsDisagree(octaves: 0, neededOctaves: cfg.minBandOctaves, bestCoherence: bestCoh)
        }
        let octaves = log2(grid[run.upperBound - 1] / grid[run.lowerBound])
        guard octaves >= cfg.minBandOctaves - 1e-9 else {
            throw PhaseFitRefusal.positionsDisagree(octaves: octaves, neededOctaves: cfg.minBandOctaves, bestCoherence: bestCoh)
        }
        // The correction is the negative of the positions' median phase change per grid step (the median ignores
        // one position's local jump), summed from the top down and weighted, so it is exactly 0 at (and above)
        // the top of the run.
        let idx = Array(run)
        var change = [Double](repeating: 0, count: idx.count)   // change[i] = phase(idx[i]) − phase(idx[i + 1])
        for i in 0..<(idx.count - 1) {
            var d = phases.map { p -> Double in
                let v = p[idx[i]] - p[idx[i + 1]]
                return v - (v / 360).rounded() * 360
            }
            d.sort()
            change[i] = d.count % 2 == 1 ? d[d.count / 2] : 0.5 * (d[d.count / 2 - 1] + d[d.count / 2])
        }
        var corr = [Double](repeating: 0, count: idx.count)
        var maxGD = 0.0
        for i in stride(from: idx.count - 2, through: 0, by: -1) {
            let w = 0.5 * (weight[idx[i]] + weight[idx[i + 1]])
            let step = -w * change[i]
            corr[i] = corr[i + 1] + step
            let df = grid[idx[i + 1]] - grid[idx[i]]
            if df > 0 { maxGD = max(maxGD, abs(step) / 360 / df * 1000) }
        }
        let maxDeg = corr.map(abs).max() ?? 0
        guard maxDeg >= cfg.minCorrectionDeg else {
            throw PhaseFitRefusal.nothingToCorrect(maxDeg: maxDeg, thresholdDeg: cfg.minCorrectionDeg)
        }
        let meanCoh = idx.map { coh[$0] }.reduce(0, +) / Double(idx.count)
        return PhaseChannelFit(curve: PhaseCurve(frequencies: idx.map { grid[$0] }, phaseDeg: corr),
                               bandMin: grid[run.lowerBound], bandMax: grid[run.upperBound - 1],
                               positions: excess.count, meanCoherence: meanCoh, maxCorrectionDeg: maxDeg,
                               maxGroupDelayMS: maxGD)
    }

    // MARK: Realisation

    /// Latencies tried, ms (smallest that passes wins).
    static let latencyCandidatesMS: [Double] = [1, 1.5, 2, 3, 4, 5, 6, 8, 10, 12, 14, 16, 18, 20, 25, 30, 40, 50]

    struct Realisation { var latencyMS: Double; var rippleDB: Double; var phaseErrorDeg: Double }

    /// Magnitude ripple (dB, 20 Hz and up) and phase error (degrees, from the curve's first frequency up) of the
    /// filter `PhaseFIR.design` produces for `curve` with `latencyMS` at `sampleRate`.
    public static func realisedError(of curve: PhaseCurve, latencyMS: Double,
                                     sampleRate: Double) -> (rippleDB: Double, phaseErrorDeg: Double) {
        let d = PhaseFIR.latencySamples(ms: latencyMS, sampleRate: sampleRate)
        let taps = PhaseFIR.design(frequencies: curve.frequencies, phaseDeg: curve.phaseDeg, latencySamples: d,
                                   sampleRate: sampleRate)
        let check = FrequencyGrid.logSpaced(fmin: 20, fmax: min(20_000, sampleRate * 0.45), pointsPerOctave: 24)
        let r = PhaseFIR.response(taps: taps, latencySamples: d, at: check, sampleRate: sampleRate)
        var ripple = 0.0, perr = 0.0
        let from = curve.frequencies.first ?? 20
        for (i, f) in check.enumerated() {
            ripple = max(ripple, abs(r.magnitudeDB[i]))
            guard f >= from else { continue }
            let want = PhaseFIR.phaseDeg(at: f, frequencies: curve.frequencies, phaseDeg: curve.phaseDeg)
            perr = max(perr, abs(FrequencyResponse.wrapPhase(r.phaseDeg[i] - want)))
        }
        return (ripple, perr)
    }

    static func realise(_ curves: [PhaseCurve], _ cfg: PhaseFitConfig) throws -> Realisation {
        let candidates = (latencyCandidatesMS.filter { $0 < cfg.maxLatencyMS } + [cfg.maxLatencyMS]).filter { $0 > 0 }
        for ms in candidates {
            var ripple = 0.0, perr = 0.0
            for c in curves {
                let e = realisedError(of: c, latencyMS: ms, sampleRate: cfg.sampleRate)
                ripple = max(ripple, e.rippleDB); perr = max(perr, e.phaseErrorDeg)
            }
            if ripple <= cfg.maxRippleDB && perr <= cfg.maxPhaseErrorDeg {
                return Realisation(latencyMS: ms, rippleDB: ripple, phaseErrorDeg: perr)
            }
        }
        throw PhaseFitRefusal.latencyExceeded(capMS: cfg.maxLatencyMS)
    }
}

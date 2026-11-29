import Foundation
import MPCore

// T26: mic transfer calibration — derive a calibration for an uncalibrated microphone (the "DUT")
// from a known reference.
//
// Maths (all magnitudes in dB, phase ignored):
//
//   reference mic (substitution / side-by-side), same source S at the same position:
//     DUT measurement      D(f) = S(f) + M_dut(f)
//     reference raw        R(f) = S(f) + M_ref(f)
//     reference corrected  R'(f) = MicCalibration(ref).apply(R) = S(f)       (honours `inverted`)
//     ⇒ M_dut(f) = D(f) − R'(f)
//
//   known output: R'(f) is the source itself — 0 dB (flat electrical loopback) or a speaker response
//   previously measured with a calibrated mic (FrequencyResponse file) — so again M_dut = D − R'.
//
//   M_dut is then smoothed (dB domain, see `MicTransferSmoothing`), normalised to 0 dB at the
//   normalisation frequency (1 kHz) — the removed level is `offsetDB` (stored as the calibration's
//   `sensitivityDB` at `sensitivityFrequencyHz`, the Dayton `*1000Hz` header style) — and held flat
//   outside the trustworthy range. The result follows `MicCalibration`'s convention: it is the
//   mic's own response (how much it over-reads), to be subtracted from measurements.

/// How the reference for a transfer calibration was obtained.
public enum MicTransferMethod: String, Codable, Sendable, CaseIterable {
    /// Calibrated reference mic and DUT measured one after the other at the same position.
    case substitution
    /// Calibrated reference mic and DUT recorded simultaneously on two input channels, side by side.
    case sideBySide
    /// Electrical loopback into a line/interface input: the source is flat (0 dB) unless a reference
    /// response is given.
    case loopback
    /// A source whose response is already known (e.g. a speaker previously measured with a calibrated mic).
    case knownResponse

    /// True for the two reference-microphone methods.
    public var usesReferenceMic: Bool { self == .substitution || self == .sideBySide }

    /// Human-readable name.
    public var displayName: String {
        switch self {
        case .substitution: return "reference mic, substitution"
        case .sideBySide: return "reference mic, side by side"
        case .loopback: return "electrical loopback"
        case .knownResponse: return "known source response"
        }
    }
}

/// One side of a transfer calibration: a measured (or known) response plus what is known about its quality.
public struct MicTransferInput: Sendable, Equatable {
    /// Magnitude response (dB). Phase is ignored. Must be the *uncorrected* recording for the DUT and,
    /// when a reference calibration is passed separately, for the reference mic too.
    public var response: FrequencyResponse
    /// Individual repeats behind `response` (≥ 2 enables the repeatability check), may be empty.
    public var repeats: [FrequencyResponse]
    /// Frequency range the measurement itself can be trusted over (MPMeasure `QualityReport.usableRange`).
    public var usableRange: ClosedRange<Double>?
    /// Effective SNR (dB) versus frequency (MPMeasure `QualityReport.effectiveSNR`, or per-band values
    /// at the band centres). Held flat outside its own range.
    public var effectiveSNR: FrequencyResponse?

    /// Creates an input.
    public init(response: FrequencyResponse, repeats: [FrequencyResponse] = [], usableRange: ClosedRange<Double>? = nil,
                effectiveSNR: FrequencyResponse? = nil) {
        self.response = response
        self.repeats = repeats
        self.usableRange = usableRange
        self.effectiveSNR = effectiveSNR
    }

    /// True when either quality figure is known.
    public var hasQualityData: Bool { usableRange != nil || effectiveSNR != nil }

    /// Several measurements of the same thing combined into one input: the dB mean on the first
    /// measurement's grid, the intersection of the usable ranges, the per-frequency minimum of the
    /// effective SNRs (conservative), and every response as a repeat. nil for an empty list.
    public static func combining(_ inputs: [MicTransferInput]) -> MicTransferInput? {
        guard let first = inputs.first else { return nil }
        if inputs.count == 1 { return first }
        let grid = first.response.frequencies
        let mags = inputs.map { magnitudeOnly($0.response).resampled(to: grid, extrapolation: .hold)?.magnitudeDB ?? [] }
        let mean = grid.indices.map { i in mags.reduce(0) { $0 + $1[i] } / Double(mags.count) }
        var usable: ClosedRange<Double>? = nil
        let ranges = inputs.compactMap(\.usableRange)
        if ranges.count == inputs.count {
            let lo = ranges.map(\.lowerBound).max()!, hi = ranges.map(\.upperBound).min()!
            usable = lo <= hi ? lo...hi : nil
        }
        var snr: FrequencyResponse? = nil
        let snrs = inputs.compactMap(\.effectiveSNR)
        if snrs.count == inputs.count {
            let g = snrs.flatMap(\.frequencies).reduce(into: Set<Double>()) { $0.insert($1) }.sorted()
            let res = snrs.map { $0.resampled(to: g, extrapolation: .hold)!.magnitudeDB }
            snr = FrequencyResponse(frequencies: g, magnitudeDB: g.indices.map { i in res.map { $0[i] }.min()! })
        }
        let repeats = inputs.flatMap { $0.repeats.isEmpty ? [$0.response] : $0.repeats }
        return MicTransferInput(response: FrequencyResponse(frequencies: grid, magnitudeDB: mean), repeats: repeats,
                                usableRange: usable, effectiveSNR: snr)
    }
}

/// Smoothing of the derived curve (dB-domain mean over a band on a log-frequency axis).
public enum MicTransferSmoothing: Sendable, Equatable, CustomStringConvertible {
    /// No smoothing.
    case none
    /// Constant 1/N-octave bands.
    case fractionalOctave(Int)
    /// 1/N octave at and above `cornerHz`, narrowing log-linearly to 1/(2N) octave at `cornerHz / 4`
    /// and below: mic roll-offs at the bottom are kept sharp while capsule ripple and residual
    /// comb filtering higher up are averaged out.
    case adaptive(n: Int, cornerHz: Double)

    /// The default: 1/12 octave above 200 Hz, 1/24 octave below 50 Hz.
    public static let `default` = MicTransferSmoothing.adaptive(n: 12, cornerHz: 200)

    /// Band width in octaves at `frequency`.
    public func bandwidthOctaves(at frequency: Double) -> Double {
        switch self {
        case .none: return 0
        case .fractionalOctave(let n): return 1 / Double(max(n, 1))
        case .adaptive(let n, let corner):
            let wide = 1 / Double(max(n, 1)), narrow = wide / 2
            let lo = corner / 4
            if frequency >= corner { return wide }
            if frequency <= lo { return narrow }
            let t = log(frequency / lo) / log(corner / lo)
            return exp(log(narrow) + t * (log(wide) - log(narrow)))
        }
    }

    public var description: String {
        switch self {
        case .none: return "none"
        case .fractionalOctave(let n): return "1/\(n) octave"
        case .adaptive(let n, let c): return "1/\(n) octave above \(Int(c)) Hz, 1/\(2 * n) octave below \(Int(c / 4)) Hz"
        }
    }

    /// Smooths `r`'s magnitude in dB: each point becomes the mean of the piecewise-linear dB curve over
    /// a band centred on it in ln f. Bands are shrunk symmetrically at the data edges (so a slope at
    /// the edge is not bent). Phase is dropped.
    public func apply(to r: FrequencyResponse) -> FrequencyResponse {
        let n = r.count
        guard n > 2, self != .none else { return FrequencyResponse(frequencies: r.frequencies, magnitudeDB: r.magnitudeDB) }
        let x = r.frequencies.map(log), y = r.magnitudeDB
        var cum = [Double](repeating: 0, count: n)
        for i in 1..<n { cum[i] = cum[i - 1] + 0.5 * (y[i] + y[i - 1]) * (x[i] - x[i - 1]) }
        func integral(to v: Double) -> Double {
            if v <= x[0] { return 0 }
            if v >= x[n - 1] { return cum[n - 1] }
            var lo = 0, hi = n - 1
            while hi - lo > 1 { let m = (lo + hi) / 2; if x[m] <= v { lo = m } else { hi = m } }
            let dx = v - x[lo], slope = (y[lo + 1] - y[lo]) / (x[lo + 1] - x[lo])
            return cum[lo] + dx * (y[lo] + 0.5 * slope * dx)
        }
        let ln2 = log(2.0)
        var out = y
        for i in 0..<n {
            let half = min(bandwidthOctaves(at: r.frequencies[i]) * ln2 / 2, x[i] - x[0], x[n - 1] - x[i])
            guard half > 1e-12 else { continue }
            out[i] = (integral(to: x[i] + half) - integral(to: x[i] - half)) / (2 * half)
        }
        return FrequencyResponse(frequencies: r.frequencies, magnitudeDB: out)
    }
}

/// Tunables for ``MicTransferCalibrator``.
public struct MicTransferOptions: Sendable, Equatable {
    /// Smoothing of the derived curve. Default ``MicTransferSmoothing/default``.
    public var smoothing: MicTransferSmoothing
    /// The curve is 0 dB here; the removed level is the result's `offsetDB`. Default 1 kHz.
    public var normalizationFrequency: Double
    /// Minimum combined effective SNR of the two measurements for a frequency to be trusted, dB. Default 20
    /// (MPMeasure's effective-SNR fail threshold): noise then moves the ratio by at most about ±0.9 dB
    /// before smoothing.
    public var minimumSNRDB: Double
    /// Optional user limit on the trustworthy range.
    public var limits: ClosedRange<Double>?
    /// Output grid density (log-spaced), points per octave. Default 24.
    public var pointsPerOctave: Double
    /// Warn when DUT and reference differ by more than this at the normalisation frequency (reference-mic
    /// methods only), dB. Default 12.
    public var levelMismatchWarnDB: Double
    /// Warn when repeats of one side differ by more than this (shape, after normalisation), dB. Default 1.
    public var repeatSpreadWarnDB: Double
    /// Warn when the unsmoothed ratio ripples around the smoothed one by more than this RMS (comb
    /// filtering from reflections that reach the two mics differently), dB. Default 1.
    public var reflectionRippleWarnDB: Double
    /// A trustworthy range narrower than this is reported as a warning. Default 50 Hz–15 kHz.
    public var expectedRange: ClosedRange<Double>

    /// Creates options (every parameter has the documented default).
    public init(smoothing: MicTransferSmoothing = .default, normalizationFrequency: Double = 1000,
                minimumSNRDB: Double = 20, limits: ClosedRange<Double>? = nil, pointsPerOctave: Double = 24,
                levelMismatchWarnDB: Double = 12, repeatSpreadWarnDB: Double = 1, reflectionRippleWarnDB: Double = 1,
                expectedRange: ClosedRange<Double> = 50...15_000) {
        self.smoothing = smoothing
        self.normalizationFrequency = normalizationFrequency
        self.minimumSNRDB = minimumSNRDB
        self.limits = limits
        self.pointsPerOctave = pointsPerOctave
        self.levelMismatchWarnDB = levelMismatchWarnDB
        self.repeatSpreadWarnDB = repeatSpreadWarnDB
        self.reflectionRippleWarnDB = reflectionRippleWarnDB
        self.expectedRange = expectedRange
    }
}

/// A finding about a transfer calibration.
public struct MicTransferWarning: Sendable, Equatable, Codable {
    /// Machine-checkable category.
    public enum Code: String, Sendable, Codable {
        /// DUT and reference levels differ a lot at the normalisation frequency.
        case levelMismatch
        /// Repeats of one measurement disagree (poor repeatability: noise, movement, changing source).
        case inconsistentRepeats
        /// The unsmoothed ratio shows comb-filter ripple (reflections reach the mics differently).
        case reflectionRipple
        /// The trustworthy range is narrower than expected.
        case narrowTrustedRange
        /// The normalisation frequency lies outside the trustworthy range.
        case normalizationOutsideTrustedRange
        /// Neither input carried usable-range / SNR data: the range is just the overlap of the data.
        case noQualityData
        /// The reference calibration does not cover the whole span; beyond it the result is flagged.
        case referenceCalibrationLimited
    }
    /// Category.
    public var code: Code
    /// Explanation and advice.
    public var message: String

    /// Creates a warning.
    public init(code: Code, message: String) { self.code = code; self.message = message }
}

/// Why no calibration could be derived.
public enum MicTransferError: Error, Equatable, Sendable, LocalizedError {
    /// A response has fewer than two points or non-ascending frequencies.
    case invalidResponse(String)
    /// The method needs a reference response.
    case referenceRequired(MicTransferMethod)
    /// A reference-mic calibration only makes sense for the reference-mic methods.
    case referenceCalibrationNotApplicable(MicTransferMethod)
    /// DUT and reference do not overlap in frequency.
    case noOverlap
    /// The normalisation frequency is outside the measured span.
    case normalizationOutOfSpan(Double)
    /// No frequency meets the trust criteria.
    case noTrustedRange

    public var errorDescription: String? {
        switch self {
        case .invalidResponse(let w): return "\(w) response needs at least 2 points with ascending frequencies"
        case .referenceRequired(let m): return "the \(m.displayName) method needs a reference response"
        case .referenceCalibrationNotApplicable(let m):
            return "a reference-mic calibration does not apply to the \(m.displayName) method"
        case .noOverlap: return "the DUT and reference responses do not overlap in frequency"
        case .normalizationOutOfSpan(let f): return "the normalisation frequency \(f) Hz is outside the measured span"
        case .noTrustedRange:
            return "no frequency range is trustworthy (SNR / usable range of the measurements too poor); re-measure louder or longer"
        }
    }
}

/// The derived calibration and how far to trust it.
public struct MicTransferResult: Sendable, Equatable {
    /// The DUT calibration (mic response convention, not inverted): 0 dB at the normalisation
    /// frequency, smoothed, held flat outside ``trustedRange``. `sensitivityDB` = ``offsetDB`` at
    /// `sensitivityFrequencyHz` = the normalisation frequency; `format` = `.dayton`.
    public var calibration: MicCalibration
    /// The smoothed, normalised curve before the edges were held (diagnostic; same grid).
    public var unheld: FrequencyResponse
    /// Per grid point: inside the trustworthy range.
    public var trusted: [Bool]
    /// The trustworthy range (first…last trusted grid frequency).
    public var trustedRange: ClosedRange<Double>
    /// DUT level minus corrected reference level at the normalisation frequency, dB (positive: the
    /// DUT reads louder — relative sensitivity incl. any gain difference).
    public var offsetDB: Double
    /// Method used.
    public var method: MicTransferMethod
    /// Smoothing used.
    public var smoothing: MicTransferSmoothing
    /// Largest spread between repeats inside the trusted range, dB (nil without repeats).
    public var repeatSpreadDB: Double?
    /// RMS ripple of the unsmoothed ratio around the smoothed one inside the trusted range, dB.
    public var reflectionRippleDB: Double?
    /// Findings (see ``MicTransferWarning/Code``).
    public var warnings: [MicTransferWarning]
    /// Method-specific advice (always present for the reference-mic methods).
    public var notes: [String]

    /// The grid frequencies outside the trusted range (held flat).
    public var flaggedFrequencies: [Double] {
        zip(calibration.response.frequencies, trusted).filter { !$0.1 }.map(\.0)
    }
}

/// Derives a mic calibration from a reference (see the maths at the top of this file). Pure and deterministic.
public enum MicTransferCalibrator {
    /// Derives the DUT's calibration.
    /// - Parameters:
    ///   - dut: the uncalibrated mic's (or input's) measurement, *without* any mic calibration applied.
    ///   - reference: the reference mic's measurement (reference-mic methods), the known source response
    ///     (`.knownResponse`), or nil for a flat loopback (`.loopback`).
    ///   - referenceCalibration: the reference mic's calibration, applied to `reference` (its `inverted`
    ///     flag is honoured). Pass nil when `reference` is already corrected.
    ///   - method: how the reference was obtained (drives checks and advice).
    /// - Throws: ``MicTransferError``.
    public static func derive(dut: MicTransferInput, reference: MicTransferInput?,
                              referenceCalibration: MicCalibration? = nil, method: MicTransferMethod,
                              options: MicTransferOptions = MicTransferOptions()) throws -> MicTransferResult {
        try check(dut.response, "DUT")
        if let reference { try check(reference.response, "reference") }
        if reference == nil, method != .loopback { throw MicTransferError.referenceRequired(method) }
        if referenceCalibration != nil, !method.usesReferenceMic {
            throw MicTransferError.referenceCalibrationNotApplicable(method)
        }

        // Common span and output grid.
        var lo = dut.response.frequencies.first!, hi = dut.response.frequencies.last!
        if let r = reference?.response { lo = max(lo, r.frequencies.first!); hi = min(hi, r.frequencies.last!) }
        guard hi > lo * 1.01 else { throw MicTransferError.noOverlap }
        let f0 = options.normalizationFrequency
        guard f0 >= lo, f0 <= hi else { throw MicTransferError.normalizationOutOfSpan(f0) }
        let grid = FrequencyGrid.logSpaced(fmin: lo, fmax: hi, pointsPerOctave: options.pointsPerOctave)

        // Ratio on the grid and on the DUT's native grid (for the ripple check).
        func ratio(on g: [Double]) -> [Double] {
            let d = resample(dut.response, g)
            guard let reference else { return d }
            var r = magnitudeOnly(reference.response).resampled(to: g, extrapolation: .hold)!
            if let cal = referenceCalibration { r = cal.apply(to: r) }
            return zip(d, r.magnitudeDB).map { $0 - $1 }
        }
        let raw = FrequencyResponse(frequencies: grid, magnitudeDB: ratio(on: grid))
        let smoothed = options.smoothing.apply(to: raw)
        let offset = smoothed.magnitude(at: f0, extrapolation: .hold)!
        let normalized = smoothed.offset(by: -offset)

        // Trust mask.
        var warnings: [MicTransferWarning] = []
        let sides = [dut] + (reference.map { [$0] } ?? [])
        if !sides.contains(where: \.hasQualityData) {
            warnings.append(.init(code: .noQualityData, message:
                "no usable-range or SNR data in the inputs (plain response files?): the trustworthy range is only the overlap of the data; "
                + "prefer measurement JSON files from `mpcal measure`/`analyze`"))
        }
        let snrCurves = sides.compactMap(\.effectiveSNR).map { magnitudeOnly($0) }
        let calSpan = referenceCalibration.flatMap { $0.response.frequencies.isEmpty ? nil : ($0.response.frequencies.first!...$0.response.frequencies.last!) }
        var ok = [Bool](repeating: true, count: grid.count)
        for (i, f) in grid.enumerated() {
            for s in sides { if let u = s.usableRange, !u.contains(f) { ok[i] = false } }
            if let l = options.limits, !l.contains(f) { ok[i] = false }
            if let c = calSpan, f < c.lowerBound * 0.995 || f > c.upperBound * 1.005 { ok[i] = false }
            if !snrCurves.isEmpty {
                let noise = snrCurves.reduce(0.0) { $0 + pow(10, -($1.magnitude(at: f, extrapolation: .hold)!) / 10) }
                if -10 * log10(noise) < options.minimumSNRDB { ok[i] = false }
            }
        }
        // Longest contiguous run, preferring the one holding the normalisation frequency.
        var runs: [ClosedRange<Int>] = []
        var start: Int? = nil
        for i in 0...grid.count {
            let good = i < grid.count && ok[i]
            if good, start == nil { start = i }
            if !good, let s = start { runs.append(s...(i - 1)); start = nil }
        }
        let i0 = grid.firstIndex { $0 >= f0 } ?? grid.count - 1
        guard let run = runs.first(where: { $0.contains(i0) }) ?? runs.max(by: { $0.count < $1.count }), run.count >= 2 else {
            throw MicTransferError.noTrustedRange
        }
        let trusted = grid.indices.map { run.contains($0) }
        let trustedRange = grid[run.lowerBound]...grid[run.upperBound]

        // Hold flat outside.
        var held = normalized.magnitudeDB
        for i in 0..<run.lowerBound { held[i] = held[run.lowerBound] }
        for i in (run.upperBound + 1)..<grid.count { held[i] = held[run.upperBound] }

        // Checks.
        if !trustedRange.contains(f0) {
            warnings.append(.init(code: .normalizationOutsideTrustedRange, message:
                "the \(hz(f0)) Hz normalisation point is outside the trustworthy range \(hz(trustedRange.lowerBound))–\(hz(trustedRange.upperBound)) Hz; the level offset is unreliable"))
        }
        if trustedRange.lowerBound > options.expectedRange.lowerBound * 1.01
            || trustedRange.upperBound < options.expectedRange.upperBound * 0.99 {
            warnings.append(.init(code: .narrowTrustedRange, message:
                "trustworthy only over \(hz(trustedRange.lowerBound))–\(hz(trustedRange.upperBound)) Hz; outside it the file holds the edge value flat. "
                + "Raise the SNR (level, longer sweep, repeats) or use a source that reaches further"))
        }
        if let c = calSpan, c.lowerBound > lo * 1.005 || c.upperBound < hi * 0.995 {
            warnings.append(.init(code: .referenceCalibrationLimited, message:
                "the reference calibration covers only \(hz(c.lowerBound))–\(hz(c.upperBound)) Hz; beyond it the result is flagged and held flat"))
        }
        if method.usesReferenceMic, abs(offset) > options.levelMismatchWarnDB {
            warnings.append(.init(code: .levelMismatch, message: String(format:
                "the DUT reads %.1f dB %@ than the reference at %@ Hz. Different mic sensitivities and gains are expected, but check that both measured the same source at the same level and gain, and that neither recording is close to the noise floor or clipping",
                abs(offset), offset > 0 ? "louder" : "quieter", hz(f0))))
        }
        var spread: Double? = nil
        var spreadAt = 0.0
        for side in sides where side.repeats.count >= 2 {
            let curves = side.repeats.map { r -> [Double] in
                let s = options.smoothing.apply(to: FrequencyResponse(frequencies: grid, magnitudeDB: resample(r, grid)))
                let o = s.magnitude(at: f0, extrapolation: .hold)!
                return s.magnitudeDB.map { $0 - o }
            }
            for i in run {
                let v = curves.map { $0[i] }
                let d = v.max()! - v.min()!
                if d > (spread ?? -1) { spread = d; spreadAt = grid[i] }
            }
        }
        if let s = spread, s > options.repeatSpreadWarnDB {
            warnings.append(.init(code: .inconsistentRepeats, message: String(format:
                "repeats differ by up to %.1f dB (worst near %@ Hz): noise, a moved mic or a changing source. Keep everything still, measure louder or longer, and average more repeats",
                s, hz(spreadAt))))
        }
        // Ripple of the ratio on the DUT's own (denser) grid, inside the trusted range.
        let native = dut.response.frequencies.filter { trustedRange.contains($0) }
        var ripple: Double? = nil
        if native.count >= 8 {
            let r = FrequencyResponse(frequencies: native, magnitudeDB: ratio(on: native))
            let s = options.smoothing == .none ? MicTransferSmoothing.default.apply(to: r) : options.smoothing.apply(to: r)
            let e = zip(r.magnitudeDB, s.magnitudeDB).map { ($0 - $1) * ($0 - $1) }
            ripple = (e.reduce(0, +) / Double(e.count)).squareRoot()
        }
        if let r = ripple, r > options.reflectionRippleWarnDB {
            warnings.append(.init(code: .reflectionRipple, message: String(format:
                "the unsmoothed ratio ripples by %.1f dB RMS: reflections (or a moved source) reach the two measurements differently. Gate the impulse response shorter, place the mic(s) closer to the source, away from surfaces, %@",
                r, method == .sideBySide ? "and the two capsules as close together as possible" : "and keep the capsule at exactly the same point")))
        }

        var notes: [String] = []
        switch method {
        case .substitution:
            notes.append("Substitution: put the DUT capsule exactly where the reference capsule was (a jig helps), same orientation, nothing else moved; measure close to the source and gate the reflections out.")
        case .sideBySide:
            notes.append("Side by side: capsules touching or as close as possible, equidistant from the source, same orientation; close placement and a short gate keep reflections from reaching the two mics differently. Swap the mics and repeat to average out position differences.")
        case .loopback:
            notes.append("Loopback: the result describes the input (and the output's DAC) chain relative to a flat electrical source, not an acoustic microphone.")
        case .knownResponse:
            notes.append("Known source: the DUT must be at the same position, orientation and source level as when the known response was measured; the level offset is relative to that file.")
        }

        let response = FrequencyResponse(frequencies: grid, magnitudeDB: held)
        let calibration = MicCalibration(response: response, sensitivityDB: offset, sensitivityFrequencyHz: f0, format: .dayton)
        return MicTransferResult(calibration: calibration, unheld: normalized, trusted: trusted, trustedRange: trustedRange,
                                 offsetDB: offset, method: method, smoothing: options.smoothing, repeatSpreadDB: spread,
                                 reflectionRippleDB: ripple, warnings: warnings, notes: notes)
    }

    private static func check(_ r: FrequencyResponse, _ what: String) throws {
        guard r.count >= 2, r.magnitudeDB.count == r.count, r.frequencies.first! > 0,
              zip(r.frequencies, r.frequencies.dropFirst()).allSatisfy({ $0 < $1 }),
              r.magnitudeDB.allSatisfy(\.isFinite) else { throw MicTransferError.invalidResponse(what) }
    }

    private static func resample(_ r: FrequencyResponse, _ g: [Double]) -> [Double] {
        magnitudeOnly(r).resampled(to: g, extrapolation: .hold)!.magnitudeDB
    }

    private static func hz(_ f: Double) -> String {
        f >= 1000 ? String(format: "%.3gk", f / 1000) : String(format: "%.0f", f)
    }
}

/// The response without its phase (phase is meaningless for transfer calibrations).
func magnitudeOnly(_ r: FrequencyResponse) -> FrequencyResponse {
    r.phaseDeg == nil ? r : FrequencyResponse(frequencies: r.frequencies, magnitudeDB: r.magnitudeDB)
}

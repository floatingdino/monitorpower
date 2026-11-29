import Foundation
import MPCore

/// Left/right calibration (T23): fits each speaker on its own measurement (or one linked correction from
/// their average), level-matches the two channels in the mid band and picks per-channel preamps that share
/// one headroom figure so neither channel can clip.
///
/// Preamp rule: each channel's fit asks for headroom `hᵢ = FitResult.preampDB` (≤ 0, covers a full-scale
/// sweep through its filters). The louder channel (after correction, mean over ``Options/levelMatchBand``)
/// gets an extra trim `tᵢ ≥ 0` down to the quieter one. The final preamp is `pᵢ = S − tᵢ` with the shared
/// `S = min(hᵢ + tᵢ)`, so `pᵢ ≤ hᵢ` for both channels (no clipping) and the trim difference is preserved.
/// `S ≤ 0` always, because the quieter channel has `t = 0` and `h ≤ 0`.
public enum StereoFit {
    /// How the two measurements become a correction.
    public enum Mode: String, Codable, CaseIterable, Sendable {
        /// Fit left and right separately (per-channel filters).
        case separate
        /// Average both measurements (level-aligned in the mid band, power average) and fit one linked correction.
        case linked
    }

    /// Options for ``fit(left:right:target:config:options:)``.
    public struct Options: Codable, Equatable, Sendable {
        public var mode: Mode
        /// Level-match left and right in `levelMatchBand` (on by default).
        public var levelMatch: Bool
        /// Band whose mean level is matched and reported, Hz.
        public var levelMatchBand: ClosedRange<Double>

        public init(mode: Mode = .separate, levelMatch: Bool = true, levelMatchBand: ClosedRange<Double> = 300...3000) {
            self.mode = mode; self.levelMatch = levelMatch; self.levelMatchBand = levelMatchBand
        }
    }

    /// Output of ``fit(left:right:target:config:options:)``.
    public struct Result: Codable, Equatable, Sendable {
        public var mode: Mode
        /// Left fit (in `.linked` mode: the fit of the averaged response, identical to `right`).
        public var left: FitResult
        /// Right fit (in `.linked` mode identical to `left`).
        public var right: FitResult
        /// Final left preamp, dB (shared headroom − left trim).
        public var leftPreampDB: Double
        /// Final right preamp, dB.
        public var rightPreampDB: Double
        /// Shared headroom `S`, dB (≤ 0).
        public var sharedHeadroomDB: Double
        /// Measured mean level difference left − right over the level-match band, before correction, dB.
        public var measuredLevelDifferenceDB: Double
        /// Left − right level difference after correction (before the trim), dB.
        public var correctedLevelDifferenceDB: Double
        /// Attenuation added to the left channel for level matching, dB (≥ 0).
        public var leftTrimDB: Double
        /// Attenuation added to the right channel for level matching, dB (≥ 0).
        public var rightTrimDB: Double
        /// The band the levels were compared in.
        public var levelMatchBandMin: Double
        public var levelMatchBandMax: Double
        /// Warnings from both fits (prefixed "left:"/"right:"), plus level-match notes.
        public var warnings: [String]

        /// True when both channels end up with identical filters and preamps (a stereo-linked profile).
        public var isLinked: Bool {
            left.filters == right.filters && abs(leftPreampDB - rightPreampDB) < 1e-9
        }
    }

    /// Mean level of `r` over `band` (nil when they don't overlap).
    public static func meanLevel(_ r: FrequencyResponse, in band: ClosedRange<Double>) -> Double? {
        r.meanLevel(in: band)
    }

    /// Level-aligns `right` to `left` over `band`, resamples it onto `left`'s grid and power-averages the two.
    public static func average(_ left: FrequencyResponse, _ right: FrequencyResponse,
                               alignIn band: ClosedRange<Double>) -> FrequencyResponse {
        let r = right.resampled(to: left.frequencies, extrapolation: .hold) ?? right
        let offset = (left.meanLevel(in: band) ?? 0) - (r.meanLevel(in: band) ?? 0)
        let ra = r.offset(by: offset)
        let mags = zip(left.magnitudeDB, ra.magnitudeDB).map { a, b in
            10 * log10((pow(10, a / 10) + pow(10, b / 10)) / 2)
        }
        return FrequencyResponse(frequencies: left.frequencies, magnitudeDB: mags)
    }

    /// Fits a left/right pair against `target` (a function of frequency, so both grids are served).
    public static func fit(left: FrequencyResponse, right: FrequencyResponse,
                           target: (([Double]) -> FrequencyResponse), config: FitConfig,
                           options: Options = Options()) -> Result {
        let band = options.levelMatchBand
        let measuredDiff = (left.meanLevel(in: band) ?? 0) - (right.meanLevel(in: band) ?? 0)
        var warnings: [String] = []
        let lFit: FitResult, rFit: FitResult
        switch options.mode {
        case .separate:
            lFit = PEQFitter.fit(measurement: left, target: target(left.frequencies), config: config)
            rFit = PEQFitter.fit(measurement: right, target: target(right.frequencies), config: config)
            warnings += lFit.warnings.map { "left: \($0)" } + rFit.warnings.map { "right: \($0)" }
        case .linked:
            let avg = average(left, right, alignIn: band)
            lFit = PEQFitter.fit(measurement: avg, target: target(avg.frequencies), config: config)
            rFit = lFit
            warnings += lFit.warnings
        }
        // Corrected level = measured level + the correction's mean gain in the band (filters only).
        func correctedLevel(_ m: FrequencyResponse, _ f: FitResult) -> Double {
            let eq = FilterCascade.response(filters: f.filters, frequencies: m.frequencies, sampleRate: f.sampleRate)
            let corrected = FrequencyResponse(frequencies: m.frequencies, magnitudeDB: zip(m.magnitudeDB, eq.magnitudeDB).map(+))
            return corrected.meanLevel(in: band) ?? 0
        }
        let correctedDiff = correctedLevel(left, lFit) - correctedLevel(right, rFit)
        var lTrim = 0.0, rTrim = 0.0
        if options.levelMatch {
            if correctedDiff > 0 { lTrim = correctedDiff } else { rTrim = -correctedDiff }
            if abs(correctedDiff) > 6 {
                warnings.append(String(format: "left and right differ by %.1f dB in %.0f Hz–%.0f Hz: check the speaker volumes and the mic position",
                                       correctedDiff, band.lowerBound, band.upperBound))
            }
        }
        let shared = min(lFit.preampDB + lTrim, rFit.preampDB + rTrim, 0)
        return Result(mode: options.mode, left: lFit, right: rFit,
                      leftPreampDB: shared - lTrim, rightPreampDB: shared - rTrim, sharedHeadroomDB: shared,
                      measuredLevelDifferenceDB: measuredDiff, correctedLevelDifferenceDB: correctedDiff,
                      leftTrimDB: lTrim, rightTrimDB: rTrim,
                      levelMatchBandMin: band.lowerBound, levelMatchBandMax: band.upperBound, warnings: warnings)
    }
}

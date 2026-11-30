import Foundation
import MPCore

/// Deviation statistics in one octave band.
public struct OctaveBandError: Codable, Equatable, Sendable {
    /// Nominal octave centre (Hz, 1 kHz × 2ⁿ).
    public var centerFrequency: Double
    /// RMS deviation (dB) over the octave ∩ correction band.
    public var rmsDB: Double
    /// Largest absolute deviation (dB).
    public var maxAbsDB: Double
    /// Mean signed deviation, response − target (dB).
    public var meanDB: Double

    /// Creates an octave-band entry.
    public init(centerFrequency: Double, rmsDB: Double, maxAbsDB: Double, meanDB: Double) {
        self.centerFrequency = centerFrequency; self.rmsDB = rmsDB; self.maxAbsDB = maxAbsDB; self.meanDB = meanDB
    }
}

/// Deviation of a response from the (level-aligned) target over the correction band, computed
/// with `FrequencyResponse.deviation(from:in:)` (log-frequency weighted).
public struct ErrorStats: Codable, Equatable, Sendable {
    /// RMS deviation (dB).
    public var rmsDB: Double
    /// Largest absolute deviation (dB).
    public var maxAbsDB: Double
    /// Frequency of the largest deviation (Hz).
    public var maxAbsFrequency: Double
    /// Mean signed deviation, response − target (dB).
    public var meanDB: Double
    /// Per-octave breakdown (octaves overlapping the correction band).
    public var octaveBands: [OctaveBandError]

    /// Creates statistics from explicit values.
    public init(rmsDB: Double, maxAbsDB: Double, maxAbsFrequency: Double, meanDB: Double,
                octaveBands: [OctaveBandError]) {
        self.rmsDB = rmsDB; self.maxAbsDB = maxAbsDB; self.maxAbsFrequency = maxAbsFrequency
        self.meanDB = meanDB; self.octaveBands = octaveBands
    }

    /// Statistics of `response` against `target` over `band`; zeros when there is no overlap.
    public static func compute(response: FrequencyResponse, target: FrequencyResponse,
                               band: ClosedRange<Double>) -> ErrorStats {
        guard let d = response.deviation(from: target, in: band) else {
            return ErrorStats(rmsDB: 0, maxAbsDB: 0, maxAbsFrequency: band.lowerBound, meanDB: 0, octaveBands: [])
        }
        var octaves = [OctaveBandError]()
        for k in -6...4 {
            let c = 1000 * pow(2, Double(k))
            let lo = max(c / 2.0.squareRoot(), band.lowerBound), hi = min(c * 2.0.squareRoot(), band.upperBound)
            guard hi > lo * 1.0001, let od = response.deviation(from: target, in: lo...hi) else { continue }
            octaves.append(OctaveBandError(centerFrequency: c, rmsDB: od.rms, maxAbsDB: od.maxAbs, meanDB: od.mean))
        }
        return ErrorStats(rmsDB: d.rms, maxAbsDB: d.maxAbs, maxAbsFrequency: d.maxAbsFrequency, meanDB: d.mean,
                          octaveBands: octaves)
    }
}

/// Output of `PEQFitter.fit`.
public struct FitResult: Codable, Equatable, Sendable {
    /// Fitted filters, sorted by frequency.
    public var filters: [PEQFilter]
    /// Broadband gain (dB, ≤ 0) = −(max(`maxCascadeGainDB`, `sweepPeakDB`) + `FitConfig.preampMarginDB`):
    /// neither a full-scale steady-state sine at any frequency nor a full-scale test sweep through
    /// the correction exceeds −margin dBFS. Arbitrary signals can still exceed it (see
    /// `PEQFitter.preamp(for:sampleRate:marginDB:)`), which is why the engine keeps a limiter.
    public var preampDB: Double
    /// Maximum gain of the filter cascade alone (dB), searched from 2 Hz to Nyquist.
    public var maxCascadeGainDB: Double
    /// Frequency (Hz) of `maxCascadeGainDB`.
    public var maxCascadeGainFrequency: Double
    /// Sample rate the filters were designed for.
    public var sampleRate: Double
    /// Lower edge of the correction band actually used (Hz); may be above `FitConfig.fmin` if the
    /// measurement does not cover it.
    public var bandMin: Double
    /// Upper edge of the correction band actually used (Hz).
    public var bandMax: Double
    /// Offset added to the target to align it with the measurement (dB).
    public var targetOffsetDB: Double
    /// Target + `targetOffsetDB` on the output grid.
    public var alignedTarget: FrequencyResponse
    /// Measurement after the configured smoothing, on the output grid.
    public var smoothedMeasurement: FrequencyResponse
    /// Response of the correction (filters + preamp) on the output grid.
    public var correction: FrequencyResponse
    /// Predicted corrected response: smooth(raw measurement + filters), i.e. the configured
    /// smoothing applied *after* adding the correction, as a re-measurement through the correction
    /// would show it (preamp excluded so it is level-comparable with `alignedTarget`).
    public var predicted: FrequencyResponse
    /// Error of the smoothed measurement vs the aligned target, before correction, over the whole
    /// correction band (including `regions` left alone; see `correctableBefore`).
    public var before: ErrorStats
    /// Error of the predicted response vs the aligned target over the whole correction band.
    public var after: ErrorStats
    /// Human-readable notes about protections that kicked in or limits that were hit.
    public var warnings: [String]
    /// Peak (dBFS) of a full-scale (0 dBFS) test log sweep through the filter cascade, preamp
    /// excluded (see `PEQFitter.sweepPeak(filters:sampleRate:)`). nil for results decoded from
    /// older versions.
    public var sweepPeakDB: Double? = nil
    /// Upper edge (Hz) of the protected low-frequency roll-off region, including the margin; nil
    /// when no LF roll-off was detected (or protection is off).
    public var rolloffProtectedBelowHz: Double? = nil
    /// Lower edge (Hz) of the protected high-frequency roll-off region; nil when none.
    public var rolloffProtectedAboveHz: Double? = nil
    /// Preamp (dB) that would bound only steady-state sines: −(`maxCascadeGainDB` + margin), ≤ 0.
    /// `preampDB` is this or lower.
    public var steadyStatePreampDB: Double? = nil
    /// Regions the fitter protected or skipped (T32): roll-off and edge-guard regions, narrow nulls,
    /// a no-correction zone above the transition, the parts of 20 Hz–20 kHz outside the
    /// correction band, and (T51) spans a boost limit left below the target (`.boostLimited`). Sorted by `lowHz`. nil for results decoded from older versions; use
    /// `leftAloneRegions`.
    public var regions: [FitRegion]? = nil
    /// Error of the smoothed measurement vs the aligned target over the correctable band only
    /// (`band` minus `regions`). nil for older results; use `correctableBeforeStats`.
    public var correctableBefore: ErrorStats? = nil
    /// Error of the predicted response over the correctable band only. nil for older results; use
    /// `correctableAfterStats`.
    public var correctableAfter: ErrorStats? = nil
    /// Plain-language change summary (`ChangeSummary.make(for:)`). nil for older results.
    public var summary: ChangeSummary? = nil

    /// Correction band as a range.
    public var band: ClosedRange<Double> { bandMin...bandMax }

    /// `regions`, or none for results that predate them.
    public var leftAloneRegions: [FitRegion] { regions ?? [] }

    /// The band the fitter was allowed to correct: `band` minus `leftAloneRegions`.
    public var correctableSegments: [ClosedRange<Double>] {
        FitRegion.correctableSegments(of: band, excluding: leftAloneRegions)
    }

    /// `correctableBefore`, falling back to the full-band `before`.
    public var correctableBeforeStats: ErrorStats { correctableBefore ?? before }

    /// `correctableAfter`, falling back to the full-band `after`.
    public var correctableAfterStats: ErrorStats { correctableAfter ?? after }
}

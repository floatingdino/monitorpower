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
    /// Broadband gain (dB, ≤ 0) so that the cascade's maximum gain anywhere up to Nyquist plus the
    /// preamp is ≤ −`FitConfig.preampMarginDB`.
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
    /// Predicted corrected response: smoothed measurement + filters (preamp excluded so it is
    /// level-comparable with `alignedTarget`).
    public var predicted: FrequencyResponse
    /// Error of the smoothed measurement vs the aligned target, before correction.
    public var before: ErrorStats
    /// Error of the predicted response vs the aligned target.
    public var after: ErrorStats
    /// Human-readable notes about protections that kicked in or limits that were hit.
    public var warnings: [String]

    /// Correction band as a range.
    public var band: ClosedRange<Double> { bandMin...bandMax }
}

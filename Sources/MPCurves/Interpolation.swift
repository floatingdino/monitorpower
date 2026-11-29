import Foundation
import MPCore

/// Log-frequency interpolation of tabulated curves, held flat outside the table — a thin wrapper
/// over MPCore's `FrequencyResponse.magnitude(at:extrapolation:)` / `resampled(to:extrapolation:)`
/// with `.hold`.
///
/// T20: replaces MPCurves' private `LogInterpolator` (a duplicate of MPCore resampling). Results
/// are the same up to floating-point rounding (the old code interpolated over log2 f, MPCore over
/// ln f; `MPCurvesTests.InterpolationConsolidationTests` checks agreement to 1e-9 dB). Phase tables
/// (mic calibration) are interpolated as plain values, without unwrapping, exactly as before:
/// they are passed through the magnitude path.
enum LogInterpolation {
    /// Value at `frequency`; frequencies ≤ 0 take the first value (as before), an empty table 0.
    static func magnitude(of r: FrequencyResponse, at frequency: Double) -> Double {
        guard let first = r.magnitudeDB.first else { return 0 }
        guard frequency > 0 else { return first }
        return magnitudeOnly(r).magnitude(at: frequency, extrapolation: .hold) ?? first
    }

    /// Values on `frequencies` (any order; non-positive entries take the first value).
    static func magnitudes(of r: FrequencyResponse, on frequencies: [Double]) -> [Double] {
        guard let first = r.magnitudeDB.first else { return frequencies.map { _ in 0 } }
        let m = magnitudeOnly(r)
        if frequencies.allSatisfy({ $0 > 0 }), let out = m.resampled(to: frequencies, extrapolation: .hold) {
            return out.magnitudeDB
        }
        return frequencies.map { $0 > 0 ? (m.magnitude(at: $0, extrapolation: .hold) ?? first) : first }
    }

    private static func magnitudeOnly(_ r: FrequencyResponse) -> FrequencyResponse {
        r.phaseDeg == nil ? r : FrequencyResponse(frequencies: r.frequencies, magnitudeDB: r.magnitudeDB)
    }
}

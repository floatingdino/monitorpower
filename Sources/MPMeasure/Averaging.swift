import Foundation
import MPCore

/// How multiple responses are combined.
public enum AveragingMethod: Sendable, Equatable, Codable {
    /// Mean of |H|² (phase discarded). Robust for spatial (multi-position) averages.
    case power
    /// Mean of complex H (requires phase). Cancels incoherent content; use for repeats at one
    /// position with the same time reference.
    case vector
}

/// Optional per-measurement level alignment before averaging.
///
/// Named `ResponseLevelAlignment` since T20 (it used to be `LevelAlignment`, which clashed with
/// `MPFit.LevelAlignment` in files importing both modules). The old name remains as a deprecated
/// typealias.
public enum ResponseLevelAlignment: Sendable, Equatable, Codable {
    /// No alignment.
    case none
    /// Shift each response so that its mean dB level in [lower, upper] Hz equals the mean of
    /// all responses' levels in that band (overall level is preserved).
    case band(lower: Double, upper: Double)
}

/// Pre-T20 name of `ResponseLevelAlignment`.
@available(*, deprecated, renamed: "ResponseLevelAlignment",
           message: "Clashes with MPFit.LevelAlignment; use ResponseLevelAlignment.")
public typealias LevelAlignment = ResponseLevelAlignment

/// Averages frequency responses that share one frequency grid.
public enum ResponseAverager {
    /// Per-response dB offsets that `alignment` would apply (zeros for `.none`).
    public static func alignmentOffsets(_ responses: [FrequencyResponse],
                                        alignment: ResponseLevelAlignment) -> [Double] {
        guard case let .band(lo, hi) = alignment, !responses.isEmpty else {
            return [Double](repeating: 0, count: responses.count)
        }
        let levels: [Double] = responses.map { r in
            var s = 0.0, n = 0
            for (f, m) in zip(r.frequencies, r.magnitudeDB) where f >= lo && f <= hi { s += m; n += 1 }
            return n > 0 ? s / Double(n) : 0
        }
        let mean = levels.reduce(0, +) / Double(levels.count)
        return levels.map { mean - $0 }
    }

    /// Averages `responses`.
    /// - Throws: `MeasurementError.emptyInput`, `.incompatibleResponses` (grids differ),
    ///   `.missingPhase` (vector method without phase).
    public static func average(_ responses: [FrequencyResponse], method: AveragingMethod = .power,
                               alignment: ResponseLevelAlignment = .none) throws -> FrequencyResponse {
        guard let first = responses.first else { throw MeasurementError.emptyInput }
        for r in responses {
            guard r.count == first.count else { throw MeasurementError.incompatibleResponses }
            for (a, b) in zip(r.frequencies, first.frequencies) where abs(a - b) > 1e-9 * max(a, 1) {
                throw MeasurementError.incompatibleResponses
            }
        }
        let offsets = alignmentOffsets(responses, alignment: alignment)
        let n = Double(responses.count)
        switch method {
        case .power:
            var mag = [Double](repeating: 0, count: first.count)
            for i in 0..<first.count {
                var s = 0.0
                for (j, r) in responses.enumerated() { s += pow(10, (r.magnitudeDB[i] + offsets[j]) / 10) }
                mag[i] = DSP.dB10(s / n)
            }
            return FrequencyResponse(frequencies: first.frequencies, magnitudeDB: mag, phaseDeg: nil)
        case .vector:
            guard responses.allSatisfy({ $0.phaseDeg != nil }) else { throw MeasurementError.missingPhase }
            var mag = [Double](repeating: 0, count: first.count)
            var ph = [Double](repeating: 0, count: first.count)
            for i in 0..<first.count {
                var re = 0.0, im = 0.0
                for (j, r) in responses.enumerated() {
                    let a = pow(10, (r.magnitudeDB[i] + offsets[j]) / 20)
                    let p = r.phaseDeg![i] * .pi / 180
                    re += a * cos(p); im += a * sin(p)
                }
                re /= n; im /= n
                mag[i] = DSP.dB20(hypot(re, im))
                ph[i] = FrequencyResponse.wrapPhase(atan2(im, re) * 180 / .pi)
            }
            return FrequencyResponse(frequencies: first.frequencies, magnitudeDB: mag, phaseDeg: ph)
        }
    }
}

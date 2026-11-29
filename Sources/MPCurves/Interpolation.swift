import Foundation
import MPCore

// NOTE: Duplicate of functionality being added to MPCore by T01 (log-grid interpolation).
// Kept internal here so MPCurves does not depend on in-flight MPCore API; consolidate later.

/// Linear interpolation in log-frequency of a tabulated response, held flat (at the first/last
/// value) outside the tabulated range.
struct LogInterpolator {
    let logF: [Double]
    let mag: [Double]
    let phase: [Double]?

    init(_ response: FrequencyResponse) {
        precondition(response.count >= 1, "cannot interpolate an empty response")
        logF = response.frequencies.map { log2($0) }
        mag = response.magnitudeDB
        phase = response.phaseDeg
    }

    /// Fractional position of `frequency` (lower index and weight of the upper neighbour).
    private func locate(_ frequency: Double) -> (Int, Double) {
        let n = logF.count
        guard frequency > 0 else { return (0, 0) }
        let x = log2(frequency)
        if n == 1 || x <= logF[0] { return (0, 0) }
        if x >= logF[n - 1] { return (n - 1, 0) }
        var lo = 0, hi = n - 1
        while hi - lo > 1 {
            let mid = (lo + hi) / 2
            if logF[mid] <= x { lo = mid } else { hi = mid }
        }
        let t = (x - logF[lo]) / (logF[hi] - logF[lo])
        return (lo, t)
    }

    private func value(_ ys: [Double], _ pos: (Int, Double)) -> Double {
        let (i, t) = pos
        if t == 0 { return ys[i] }
        return ys[i] + (ys[i + 1] - ys[i]) * t
    }

    func magnitude(at frequency: Double) -> Double {
        value(mag, locate(frequency))
    }

    func phase(at frequency: Double) -> Double? {
        guard let phase else { return nil }
        return value(phase, locate(frequency))
    }
}

import Foundation

/// Exact integral of a piecewise-linear function y(x) (x ascending). Used to average over
/// log-frequency bands independent of grid spacing.
struct PiecewiseLinearIntegral {
    let x: [Double]
    let y: [Double]
    private let cum: [Double]

    init(x: [Double], y: [Double]) {
        self.x = x; self.y = y
        var c = [Double](repeating: 0, count: x.count)
        for i in 1..<max(x.count, 1) { c[i] = c[i - 1] + (x[i] - x[i - 1]) * (y[i] + y[i - 1]) / 2 }
        cum = c
    }

    /// ∫_{x0}^{v} y dx for v inside [x0, xN].
    private func F(_ v: Double) -> Double {
        let n = x.count
        if v <= x[0] { return 0 }
        if v >= x[n - 1] { return cum[n - 1] }
        let i = FrequencyResponse.segmentIndex(x, v)
        let t = (v - x[i]) / (x[i + 1] - x[i])
        let yv = y[i] + t * (y[i + 1] - y[i])
        return cum[i] + (v - x[i]) * (y[i] + yv) / 2
    }

    /// Mean of y over [a, b] ∩ [x0, xN]; nil if the intersection is empty. A zero-width
    /// intersection returns the interpolated point value.
    func mean(_ a: Double, _ b: Double) -> Double? {
        guard let first = x.first, let last = x.last else { return nil }
        let lo = max(a, first), hi = min(b, last)
        if lo > hi { return nil }
        if x.count == 1 { return y[0] }
        if hi - lo < 1e-12 { return FrequencyResponse.interp(x, y, lo, .hold) }
        return (F(hi) - F(lo)) / (hi - lo)
    }
}

/// Smoothing applied to a magnitude response.
public enum Smoothing: Sendable, Equatable {
    /// No smoothing.
    case none
    /// 1/N-octave smoothing (N = 1, 2, 3, 6, 12, 24, 48 …): each output point is the power
    /// average over a band 1/N octave wide, centred (geometrically) on that frequency.
    case fractionalOctave(Int)
    /// Psychoacoustic-ish variable smoothing (REW-style): 1/48 oct below 100 Hz, widening
    /// log-linearly to 1/3 oct at 10 kHz and above.
    case variable

    /// Smoothing bandwidth in octaves at `frequency`.
    public func bandwidthOctaves(at frequency: Double) -> Double {
        switch self {
        case .none: return 0
        case .fractionalOctave(let n): return 1 / Double(max(n, 1))
        case .variable:
            let lo = 100.0, hi = 10_000.0, bLo = 1.0 / 48, bHi = 1.0 / 3
            if frequency <= lo { return bLo }
            if frequency >= hi { return bHi }
            let t = log(frequency / lo) / log(hi / lo)
            return exp(log(bLo) + t * (log(bHi) - log(bLo)))
        }
    }
}

public extension FrequencyResponse {
    /// Smooths the magnitude on power (|H|²): each point becomes the mean power over its band on
    /// a log-frequency axis, treating power as piecewise linear between samples, so the result is
    /// independent of grid density/uniformity. Bands are clipped at the data edges. Output keeps
    /// this grid; phase is dropped (nil) since magnitude-only smoothing invalidates it.
    func smoothed(_ smoothing: Smoothing) -> FrequencyResponse {
        if case .none = smoothing { return self }
        guard count > 1 else { return FrequencyResponse(frequencies: frequencies, magnitudeDB: magnitudeDB) }
        let lx = frequencies.map(log)
        let power = magnitudeDB.map { pow(10, $0 / 10) }
        let integ = PiecewiseLinearIntegral(x: lx, y: power)
        let ln2 = log(2.0)
        var out = [Double](repeating: 0, count: count)
        for i in 0..<count {
            let half = smoothing.bandwidthOctaves(at: frequencies[i]) * ln2 / 2
            let p = integ.mean(lx[i] - half, lx[i] + half) ?? power[i]
            out[i] = 10 * log10(max(p, 1e-300))
        }
        return FrequencyResponse(frequencies: frequencies, magnitudeDB: out)
    }

    /// 1/N-octave power smoothing; shorthand for `smoothed(.fractionalOctave(n))`.
    func smoothed(octaveFraction n: Int) -> FrequencyResponse { smoothed(.fractionalOctave(n)) }
}

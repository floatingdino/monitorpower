import Foundation
import MPCore

/// Smoothing applied to response plots for display only (T40). It never changes what is fitted, verified or stored:
/// plot factories keep the unsmoothed curve in `PlotTrace.source` and the view re-smooths it with the user's choice
/// (persisted as `AppSettings.plotSmoothing`).
public enum DisplaySmoothing: String, Codable, CaseIterable, Sendable, Identifiable {
    /// No extra smoothing: the curve at plot resolution (long FFT responses are first reduced to 1/48 octave so a
    /// 240-point drawing doesn't alias; see `PlotTrace.compact`).
    case none
    /// 1/6-octave power smoothing (MPCore). The default and the look before T40.
    case sixthOctave
    /// 1/3-octave power smoothing (MPCore).
    case thirdOctave
    /// REW-style psychoacoustic smoothing, see `PsychoacousticSmoothing`.
    case psychoacoustic

    public static let `default`: DisplaySmoothing = .sixthOctave

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .none: return "None"
        case .sixthOctave: return "1/6 octave"
        case .thirdOctave: return "1/3 octave"
        case .psychoacoustic: return "Psychoacoustic"
        }
    }

    /// `r` smoothed for display. Responses of two points or fewer are returned unchanged.
    public func apply(to r: FrequencyResponse) -> FrequencyResponse {
        guard r.count > 2 else { return r }
        switch self {
        case .none: return r
        case .sixthOctave: return r.smoothed(octaveFraction: 6)
        case .thirdOctave: return r.smoothed(octaveFraction: 3)
        case .psychoacoustic: return PsychoacousticSmoothing.apply(to: r)
        }
    }
}

/// Psychoacoustic smoothing as described for REW (MPCore only has power-average fractional-octave and "variable"
/// smoothing, so it is implemented here).
///
/// Definition used:
/// - **Bandwidth** 1/3 octave at and below 100 Hz, 1/6 octave at and above 1 kHz; in between it changes linearly with
///   log-frequency (so 0.25 octave at 316 Hz). Bands are centred geometrically on each output frequency and clipped at
///   the data edges.
/// - **Average**: the cubic mean of the linear pressure magnitude, `(mean |H|³)^(1/3)`, taken over the band on a
///   log-frequency axis with |H|³ treated as piecewise linear between samples (independent of grid density). The
///   cubic mean weights peaks more than dips, as hearing does.
///
/// Output keeps the input grid; phase is dropped.
public enum PsychoacousticSmoothing {
    /// Smoothing bandwidth in octaves at `frequency`.
    public static func bandwidthOctaves(at frequency: Double) -> Double {
        let lo = 100.0, hi = 1000.0, bLo = 1.0 / 3, bHi = 1.0 / 6
        if frequency <= lo { return bLo }
        if frequency >= hi { return bHi }
        let t = log(frequency / lo) / log(hi / lo)
        return bLo + t * (bHi - bLo)
    }

    public static func apply(to r: FrequencyResponse) -> FrequencyResponse {
        let n = r.count
        guard n > 1 else { return FrequencyResponse(frequencies: r.frequencies, magnitudeDB: r.magnitudeDB) }
        let finite = r.magnitudeDB.filter(\.isFinite)
        let top = finite.max() ?? 0
        // Cubed pressure relative to the loudest point (keeps the numbers in range).
        let x = r.frequencies.map(log)
        let y = r.magnitudeDB.map { $0.isFinite ? pow(10, 3 * ($0 - top) / 20) : 0 }
        var cum = [Double](repeating: 0, count: n)
        for i in 1..<n { cum[i] = cum[i - 1] + (x[i] - x[i - 1]) * (y[i] + y[i - 1]) / 2 }

        func value(_ v: Double, _ i: Int) -> Double {
            let t = (v - x[i]) / (x[i + 1] - x[i])
            return y[i] + t * (y[i + 1] - y[i])
        }
        func segment(_ v: Double) -> Int {
            var lo = 0, hi = n - 1
            while hi - lo > 1 { let m = (lo + hi) / 2; if x[m] <= v { lo = m } else { hi = m } }
            return lo
        }
        func integral(_ v: Double) -> Double {
            if v <= x[0] { return 0 }
            if v >= x[n - 1] { return cum[n - 1] }
            let i = segment(v)
            return cum[i] + (v - x[i]) * (y[i] + value(v, i)) / 2
        }

        let ln2 = log(2.0)
        var out = [Double](repeating: 0, count: n)
        for i in 0..<n {
            let half = bandwidthOctaves(at: r.frequencies[i]) * ln2 / 2
            let a = max(x[i] - half, x[0]), b = min(x[i] + half, x[n - 1])
            let mean = b - a > 1e-12 ? (integral(b) - integral(a)) / (b - a) : y[i]
            out[i] = top + 20.0 / 3.0 * log10(max(mean, 1e-300))
        }
        return FrequencyResponse(frequencies: r.frequencies, magnitudeDB: out)
    }
}

import Foundation

/// Deviation statistics between two responses over a band (dB).
public struct ResponseDeviation: Sendable, Equatable {
    /// Root-mean-square of the difference (log-frequency weighted).
    public var rms: Double
    /// Largest absolute difference.
    public var maxAbs: Double
    /// Mean (signed) difference, self − reference.
    public var mean: Double
    /// Frequency at which `maxAbs` occurs.
    public var maxAbsFrequency: Double
}

public extension FrequencyResponse {
    /// Lowest and highest frequency, or nil when empty.
    var range: ClosedRange<Double>? {
        guard let a = frequencies.first, let b = frequencies.last else { return nil }
        return a...b
    }

    // MARK: Offset / add / subtract

    /// Magnitude shifted by `dB` (phase unchanged).
    func offset(by dB: Double) -> FrequencyResponse {
        FrequencyResponse(frequencies: frequencies, magnitudeDB: magnitudeDB.map { $0 + dB }, phaseDeg: phaseDeg)
    }

    /// Combines with `other` on this response's grid (other is resampled with `extrapolation`).
    /// Magnitudes add in dB (i.e. cascading two systems); phases add when both are present,
    /// otherwise the result has no phase. Returns nil if resampling fails (`.none` out of range).
    func adding(_ other: FrequencyResponse, extrapolation: ExtrapolationPolicy = .hold) -> FrequencyResponse? {
        combine(other, sign: 1, extrapolation: extrapolation)
    }

    /// `self − other` in dB on this response's grid (e.g. target − measurement); phases subtract
    /// when both present. Returns nil if resampling fails (`.none` out of range).
    func subtracting(_ other: FrequencyResponse, extrapolation: ExtrapolationPolicy = .hold) -> FrequencyResponse? {
        combine(other, sign: -1, extrapolation: extrapolation)
    }

    private func combine(_ other: FrequencyResponse, sign: Double, extrapolation: ExtrapolationPolicy) -> FrequencyResponse? {
        let o: FrequencyResponse
        if other.frequencies == frequencies { o = other } else {
            guard let r = other.resampled(to: frequencies, extrapolation: extrapolation) else { return nil }
            o = r
        }
        let mag = zip(magnitudeDB, o.magnitudeDB).map { $0 + sign * $1 }
        var ph: [Double]? = nil
        if let a = phaseDeg, let b = o.phaseDeg { ph = zip(a, b).map { Self.wrapPhase($0 + sign * $1) } }
        return FrequencyResponse(frequencies: frequencies, magnitudeDB: mag, phaseDeg: ph)
    }

    /// `lhs.adding(rhs)` with `.hold` extrapolation (always succeeds for non-empty rhs).
    static func + (lhs: FrequencyResponse, rhs: FrequencyResponse) -> FrequencyResponse {
        guard let r = lhs.adding(rhs) else { preconditionFailure("cannot add an empty FrequencyResponse") }
        return r
    }

    /// `lhs.subtracting(rhs)` with `.hold` extrapolation (always succeeds for non-empty rhs).
    static func - (lhs: FrequencyResponse, rhs: FrequencyResponse) -> FrequencyResponse {
        guard let r = lhs.subtracting(rhs) else { preconditionFailure("cannot subtract an empty FrequencyResponse") }
        return r
    }

    /// Magnitude offset by `dB`.
    static func + (lhs: FrequencyResponse, dB: Double) -> FrequencyResponse { lhs.offset(by: dB) }
    /// Magnitude offset by `-dB`.
    static func - (lhs: FrequencyResponse, dB: Double) -> FrequencyResponse { lhs.offset(by: -dB) }

    // MARK: Levels / normalisation

    /// Mean dB level over `band`, weighted uniformly in log-frequency (exact integral of the
    /// piecewise-linear dB curve), so grid density does not bias it. nil if no overlap.
    func meanLevel(in band: ClosedRange<Double>) -> Double? {
        guard !frequencies.isEmpty, band.lowerBound > 0 else { return nil }
        let integ = PiecewiseLinearIntegral(x: frequencies.map(log), y: magnitudeDB)
        return integ.mean(log(band.lowerBound), log(band.upperBound))
    }

    /// Mean level over `band` computed on power (energy average), returned in dB. nil if no overlap.
    func meanPowerLevel(in band: ClosedRange<Double>) -> Double? {
        guard !frequencies.isEmpty, band.lowerBound > 0 else { return nil }
        let integ = PiecewiseLinearIntegral(x: frequencies.map(log), y: magnitudeDB.map { pow(10, $0 / 10) })
        return integ.mean(log(band.lowerBound), log(band.upperBound)).map { 10 * log10(max($0, 1e-300)) }
    }

    /// Offsets the response so its mean dB level over `band` equals `level` (default 0 dB over
    /// 200 Hz–2 kHz). Returns self unchanged if the band does not overlap the data.
    func normalized(to band: ClosedRange<Double> = 200...2000, level: Double = 0) -> FrequencyResponse {
        guard let m = meanLevel(in: band) else { return self }
        return offset(by: level - m)
    }

    // MARK: Averaging

    /// Power (energy) average of several magnitude responses: 10·log10(mean(|H|²)).
    /// All inputs are resampled onto `grid` (default: the first response's grid) with `extrapolation`.
    /// Phase is dropped. Returns nil for empty input or failed resampling.
    static func powerAverage(_ responses: [FrequencyResponse], grid: [Double]? = nil,
                             extrapolation: ExtrapolationPolicy = .hold) -> FrequencyResponse? {
        average(responses, grid: grid, extrapolation: extrapolation, power: true)
    }

    /// Arithmetic mean of dB magnitudes. Same grid/extrapolation rules as `powerAverage`.
    static func dbAverage(_ responses: [FrequencyResponse], grid: [Double]? = nil,
                          extrapolation: ExtrapolationPolicy = .hold) -> FrequencyResponse? {
        average(responses, grid: grid, extrapolation: extrapolation, power: false)
    }

    private static func average(_ responses: [FrequencyResponse], grid: [Double]?,
                                extrapolation: ExtrapolationPolicy, power: Bool) -> FrequencyResponse? {
        guard let first = responses.first else { return nil }
        let g = grid ?? first.frequencies
        var acc = [Double](repeating: 0, count: g.count)
        for r in responses {
            let m: [Double]
            if r.frequencies == g { m = r.magnitudeDB } else {
                guard let rs = r.resampled(to: g, extrapolation: extrapolation) else { return nil }
                m = rs.magnitudeDB
            }
            for i in 0..<g.count { acc[i] += power ? pow(10, m[i] / 10) : m[i] }
        }
        let n = Double(responses.count)
        let out = acc.map { power ? 10 * log10(max($0 / n, 1e-300)) : $0 / n }
        return FrequencyResponse(frequencies: g, magnitudeDB: out)
    }

    // MARK: Deviation

    /// Deviation of `self` from `reference` over `band` ∩ both ranges. The difference is formed on
    /// the union of a 96-points-per-octave log grid and both native grids; mean/RMS are integrals
    /// over log-frequency (uniform weighting regardless of input grid density), and `maxAbs` is
    /// exact for the piecewise-linear interpolants. nil if there is no overlap.
    func deviation(from reference: FrequencyResponse, in band: ClosedRange<Double>) -> ResponseDeviation? {
        guard let a = range, let b = reference.range, band.lowerBound > 0 else { return nil }
        let lo = max(band.lowerBound, a.lowerBound, b.lowerBound)
        let hi = min(band.upperBound, a.upperBound, b.upperBound)
        guard lo <= hi else { return nil }
        var grid = [lo]
        if hi > lo {
            // Union with both native grids so maxAbs is exact at every source vertex.
            let pts = FrequencyGrid.logSpaced(fmin: lo, fmax: hi, pointsPerOctave: 96)
                + frequencies.filter { $0 > lo && $0 < hi } + reference.frequencies.filter { $0 > lo && $0 < hi }
            grid = Array(Set(pts)).sorted()
        }
        guard let s = resampled(to: grid, extrapolation: .hold),
              let r = reference.resampled(to: grid, extrapolation: .hold) else { return nil }
        let d = zip(s.magnitudeDB, r.magnitudeDB).map { $0 - $1 }
        if d.count == 1 {
            return ResponseDeviation(rms: abs(d[0]), maxAbs: abs(d[0]), mean: d[0], maxAbsFrequency: lo)
        }
        let x = grid.map(log)
        let mean = PiecewiseLinearIntegral(x: x, y: d).mean(x[0], x[x.count - 1]) ?? 0
        let ms = PiecewiseLinearIntegral(x: x, y: d.map { $0 * $0 }).mean(x[0], x[x.count - 1]) ?? 0
        var mi = 0
        for i in d.indices where abs(d[i]) > abs(d[mi]) { mi = i }
        return ResponseDeviation(rms: ms.squareRoot(), maxAbs: abs(d[mi]), mean: mean, maxAbsFrequency: grid[mi])
    }
}

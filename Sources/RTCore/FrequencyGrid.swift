import Foundation

/// Frequency grid generators.
public enum FrequencyGrid {
    /// Log-spaced grid from `fmin` with `pointsPerOctave` points per octave, up to and including
    /// `fmax`. The last point is always exactly `fmax` (appended when the span is not a whole
    /// number of steps, or snapped onto it when within 1% of a step).
    public static func logSpaced(fmin: Double = 20, fmax: Double = 20_000, pointsPerOctave: Double) -> [Double] {
        precondition(fmin > 0 && fmax > fmin && pointsPerOctave > 0)
        let octaves = log2(fmax / fmin)
        let steps = octaves * pointsPerOctave
        let whole = Int((steps + 1e-9).rounded(.down))
        var out = (0...whole).map { fmin * pow(2, Double($0) / pointsPerOctave) }
        if steps - Double(whole) > 0.01 {
            out.append(fmax)
        } else {
            out[out.count - 1] = fmax  // within 1% of a step: snap the final point onto fmax
        }
        return out
    }

    /// `count` log-spaced points from `fmin` to `fmax` inclusive.
    public static func logSpaced(fmin: Double, fmax: Double, count: Int) -> [Double] {
        precondition(fmin > 0 && fmax > fmin && count >= 2)
        let r = log(fmax / fmin)
        var out = (0..<count).map { fmin * exp(r * Double($0) / Double(count - 1)) }
        out[count - 1] = fmax
        return out
    }

    /// Standard linear FFT bin centre frequencies for an `fftSize`-point FFT, bins 1…fftSize/2
    /// (DC excluded so the grid is usable on log axes).
    public static func fftBins(fftSize: Int, sampleRate: Double) -> [Double] {
        precondition(fftSize >= 2)
        return (1...(fftSize / 2)).map { Double($0) * sampleRate / Double(fftSize) }
    }
}

/// What to do when asked for a value outside a response's frequency range.
public enum ExtrapolationPolicy: Sendable, Equatable {
    /// Clamp: use the nearest edge value (constant extension).
    case hold
    /// Extend the slope of the first/last segment (linear in dB over log-frequency).
    case linear
    /// Refuse: lookups outside the range return nil.
    case none
}

extension FrequencyResponse {
    /// Index `i` such that `x[i] <= v < x[i+1]`, for v inside the range.
    static func segmentIndex(_ x: [Double], _ v: Double) -> Int {
        var lo = 0, hi = x.count - 1
        while hi - lo > 1 {
            let mid = (lo + hi) / 2
            if x[mid] <= v { lo = mid } else { hi = mid }
        }
        return lo
    }

    /// Linear interpolation of `y` over `x` (x ascending) at `v`, with extrapolation policy.
    static func interp(_ x: [Double], _ y: [Double], _ v: Double, _ policy: ExtrapolationPolicy) -> Double? {
        let n = x.count
        guard n > 0 else { return nil }
        if n == 1 { return (policy == .none && v != x[0]) ? nil : y[0] }
        if v < x[0] || v > x[n - 1] {
            switch policy {
            case .none: return nil
            case .hold: return v < x[0] ? y[0] : y[n - 1]
            case .linear:
                let i = v < x[0] ? 0 : n - 2
                let t = (v - x[i]) / (x[i + 1] - x[i])
                return y[i] + t * (y[i + 1] - y[i])
            }
        }
        if v == x[n - 1] { return y[n - 1] }
        let i = segmentIndex(x, v)
        let t = (v - x[i]) / (x[i + 1] - x[i])
        return y[i] + t * (y[i + 1] - y[i])
    }

    /// Unwraps a phase sequence in degrees (removes ±360° jumps).
    public static func unwrapPhase(_ deg: [Double]) -> [Double] {
        guard var prev = deg.first else { return [] }
        var offset = 0.0
        var out = [prev]
        out.reserveCapacity(deg.count)
        for d in deg.dropFirst() {
            var delta = d - prev
            while delta > 180 { offset -= 360; delta -= 360 }
            while delta < -180 { offset += 360; delta += 360 }
            out.append(d + offset)
            prev = d
        }
        return out
    }

    /// Wraps degrees into (-180, 180].
    public static func wrapPhase(_ d: Double) -> Double {
        var r = d.truncatingRemainder(dividingBy: 360)
        if r > 180 { r -= 360 } else if r <= -180 { r += 360 }
        return r
    }

    /// Magnitude (dB) at an arbitrary frequency, interpolated linearly in dB over log-frequency.
    public func magnitude(at frequency: Double, extrapolation: ExtrapolationPolicy = .hold) -> Double? {
        precondition(frequency > 0)
        return Self.interp(frequencies.map(log), magnitudeDB, log(frequency), extrapolation)
    }

    /// This response resampled onto `grid` (ascending, > 0): magnitude linear in dB over
    /// log-frequency; phase (if present) unwrapped, interpolated the same way, then re-wrapped.
    /// Returns nil when `extrapolation == .none` and any grid point lies outside the source range,
    /// or when the source is empty.
    public func resampled(to grid: [Double], extrapolation: ExtrapolationPolicy = .hold) -> FrequencyResponse? {
        guard !frequencies.isEmpty else { return nil }
        let lx = frequencies.map(log)
        var mag = [Double](); mag.reserveCapacity(grid.count)
        let uph = phaseDeg.map(Self.unwrapPhase)
        var ph: [Double]? = uph == nil ? nil : []
        for f in grid {
            precondition(f > 0, "grid frequencies must be > 0")
            let v = log(f)
            guard let m = Self.interp(lx, magnitudeDB, v, extrapolation) else { return nil }
            mag.append(m)
            if let u = uph, let p = Self.interp(lx, u, v, extrapolation) { ph!.append(Self.wrapPhase(p)) }
        }
        return FrequencyResponse(frequencies: grid, magnitudeDB: mag, phaseDeg: ph)
    }

    /// The part of this response with frequencies inside `band` (inclusive). May be empty.
    public func trimmed(to band: ClosedRange<Double>) -> FrequencyResponse {
        let idx = frequencies.indices.filter { band.contains(frequencies[$0]) }
        return FrequencyResponse(frequencies: idx.map { frequencies[$0] },
                                 magnitudeDB: idx.map { magnitudeDB[$0] },
                                 phaseDeg: phaseDeg.map { p in idx.map { p[$0] } })
    }
}

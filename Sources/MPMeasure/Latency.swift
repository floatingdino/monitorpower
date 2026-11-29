import Foundation
import MPCore

/// Result of a playback→capture latency estimate.
public struct LatencyEstimate: Sendable, Equatable {
    /// Integer lag in samples (recording is delayed by this much relative to the reference).
    public var samples: Int
    /// Sub-sample lag estimate (parabolic interpolation around the correlation peak).
    public var fractionalSamples: Double
    /// Lag in seconds (from `fractionalSamples`).
    public var seconds: Double
    /// Correlation peak relative to the RMS of the correlation over the search range, dB.
    /// Values below ~20 dB mean the reference was probably not found.
    public var peakToNoiseDB: Double
}

/// Finds latency between a played reference (sweep, chirp, noise burst, …) and a recording by
/// cross-correlation.
public enum LatencyEstimator {
    /// Estimates the non-negative lag of `reference` inside `recording`.
    /// - Parameters:
    ///   - maxLag: largest lag searched, in samples (default: recording.count − 1).
    ///   - whitened: if true (default) the cross-spectrum is divided by the regularised
    ///     reference power spectrum (equivalent to deconvolution), which gives a sharp peak at the
    ///     arrival time for coloured references such as log sweeps. If false, plain correlation.
    public static func estimate(reference: [Double], recording: [Double], sampleRate: Double,
                                maxLag: Int? = nil, whitened: Bool = true) -> LatencyEstimate {
        precondition(!reference.isEmpty && !recording.isEmpty, "empty input")
        let n = FFT.nextPowerOfTwo(reference.count + recording.count)
        let X = FFT.forward(real: reference + [Double](repeating: 0, count: n - reference.count))
        let Y = FFT.forward(real: recording + [Double](repeating: 0, count: n - recording.count))
        var meanP = 0.0
        for k in 0..<n { meanP += X.real[k] * X.real[k] + X.imag[k] * X.imag[k] }
        meanP /= Double(n)
        let eps = 1e-3 * meanP
        var re = [Double](repeating: 0, count: n), im = [Double](repeating: 0, count: n)
        for k in 0..<n {
            let xr = X.real[k], xi = X.imag[k], yr = Y.real[k], yi = Y.imag[k]
            let g = whitened ? 1 / (xr * xr + xi * xi + eps) : 1
            re[k] = (yr * xr + yi * xi) * g
            im[k] = (yi * xr - yr * xi) * g
        }
        let r = FFT.inverse(real: re, imag: im).real
        let upper = min(maxLag ?? (recording.count - 1), recording.count - 1) + 1
        let peak = Deconvolver.findPeak(in: r, range: 0..<max(1, upper))
        let rmsV = DSP.rms(r[0..<max(1, upper)])
        return LatencyEstimate(samples: peak.index, fractionalSamples: peak.fractional,
                               seconds: peak.fractional / sampleRate,
                               peakToNoiseDB: DSP.dB20(abs(r[peak.index]) / max(rmsV, 1e-300)))
    }

    /// `Float` convenience overload.
    public static func estimate(reference: [Float], recording: [Float], sampleRate: Double,
                                maxLag: Int? = nil, whitened: Bool = true) -> LatencyEstimate {
        estimate(reference: reference.map(Double.init), recording: recording.map(Double.init),
                 sampleRate: sampleRate, maxLag: maxLag, whitened: whitened)
    }
}

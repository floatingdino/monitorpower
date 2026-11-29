import Foundation
import MPCore

/// Errors thrown by MPMeasure for structurally invalid input (content problems such as noise or
/// clipping are reported through `QualityReport` instead).
public enum MeasurementError: Error, Equatable, Sendable {
    /// The recording does not contain the full sweep sequence.
    case recordingTooShort(required: Int, actual: Int)
    /// An input buffer was empty.
    case emptyInput
    /// Responses passed to averaging do not share a frequency grid.
    case incompatibleResponses
    /// Vector averaging requires phase on every response.
    case missingPhase
}

/// A sampled impulse response with a time reference (normally the main peak).
public struct ImpulseResponse: Sendable, Equatable {
    /// IR samples (linear).
    public var samples: [Double]
    /// Sample rate in Hz.
    public var sampleRate: Double
    /// Index into `samples` treated as t = 0 (main arrival / peak).
    public var referenceIndex: Int

    /// Creates an impulse response.
    public init(samples: [Double], sampleRate: Double, referenceIndex: Int = 0) {
        self.samples = samples
        self.sampleRate = sampleRate
        self.referenceIndex = referenceIndex
    }

    /// Duration in seconds.
    public var duration: Double { Double(samples.count) / sampleRate }
}

/// Regularisation settings for spectral-division deconvolution:
/// H = Y·X* / (|X|² + ε(f)) · B(f), with ε small in-band and large out of band (Kirkeby),
/// and B(f) a raised-cosine (in log-frequency) band-limit that avoids sharp-edge ringing.
public struct DeconvolutionConfig: Sendable, Equatable, Codable {
    /// In-band ε relative to the mean in-band |X|².
    public var inBandRegularization: Double
    /// Out-of-band ε relative to the mean in-band |X|².
    public var outOfBandRegularization: Double
    /// Width in octaves of the band-limit taper outside [f1, f2].
    public var transitionOctaves: Double

    /// Defaults: 1e-6 in band, 1.0 out of band, 1 octave transition.
    public init(inBandRegularization: Double = 1e-6, outOfBandRegularization: Double = 1.0,
                transitionOctaves: Double = 1.0) {
        self.inBandRegularization = inBandRegularization
        self.outOfBandRegularization = outOfBandRegularization
        self.transitionOctaves = transitionOctaves
    }
}

/// FFT-based deconvolution of a recorded sweep into an impulse response.
public enum Deconvolver {
    /// Deconvolves `recording` by `excitation` (circular, FFT length = next power of two ≥
    /// recording + excitation). Returns the raw buffer: causal responses at index = delay,
    /// harmonic distortion products at negative times (wrapped to the end of the buffer).
    /// - Parameters:
    ///   - band: excitation band [f1, f2] in Hz; outside it the estimate is regularised to zero.
    public static func deconvolve(recording: [Double], excitation: [Double], sampleRate: Double,
                                  band: ClosedRange<Double>,
                                  config: DeconvolutionConfig = DeconvolutionConfig()) -> [Double] {
        precondition(!recording.isEmpty && !excitation.isEmpty, "empty input")
        let n = FFT.nextPowerOfTwo(recording.count + excitation.count)
        let Y = FFT.forward(real: recording + [Double](repeating: 0, count: n - recording.count))
        let X = FFT.forward(real: excitation + [Double](repeating: 0, count: n - excitation.count))
        let half = n / 2
        let df = sampleRate / Double(n)
        let f1 = band.lowerBound, f2 = band.upperBound
        let t = max(config.transitionOctaves, 1e-6)

        // Band-limit weight per bin.
        var B = [Double](repeating: 0, count: half + 1)
        var meanP = 0.0, cnt = 0
        for k in 0...half {
            let f = Double(k) * df
            let w: Double
            if f <= 0 { w = 0 }
            else if f < f1 { w = DSP.hannRise((log2(f / f1) + t) / t) }
            else if f <= f2 { w = 1 }
            else { w = DSP.hannRise((t - log2(f / f2)) / t) }
            B[k] = w
            if f >= f1 && f <= f2 {
                meanP += X.real[k] * X.real[k] + X.imag[k] * X.imag[k]; cnt += 1
            }
        }
        meanP = cnt > 0 ? meanP / Double(cnt) : 1
        let eIn = config.inBandRegularization * meanP
        let eOut = config.outOfBandRegularization * meanP

        var re = [Double](repeating: 0, count: n)
        var im = [Double](repeating: 0, count: n)
        for k in 0...half {
            let xr = X.real[k], xi = X.imag[k], yr = Y.real[k], yi = Y.imag[k]
            let b = B[k]
            let den = xr * xr + xi * xi + eIn * b + eOut * (1 - b)
            let g = den > 0 ? b / den : 0
            let hr = (yr * xr + yi * xi) * g
            let hi = (yi * xr - yr * xi) * g
            re[k] = hr; im[k] = hi
            if k > 0 && k < half { re[n - k] = hr; im[n - k] = -hi }
        }
        im[0] = 0; im[half] = 0
        return FFT.inverse(real: re, imag: im).real
    }

    /// Finds the index of max |h| within `range` (default: whole buffer), plus a parabolic
    /// sub-sample estimate of the peak position.
    public static func findPeak(in h: [Double], range: Range<Int>? = nil) -> (index: Int, fractional: Double) {
        let r = range ?? 0..<h.count
        precondition(!r.isEmpty && r.lowerBound >= 0 && r.upperBound <= h.count, "bad peak range")
        var best = r.lowerBound, bestV = -1.0
        for i in r { let v = abs(h[i]); if v > bestV { bestV = v; best = i } }
        var frac = Double(best)
        if best > 0 && best < h.count - 1 {
            let a = abs(h[best - 1]), b = abs(h[best]), c = abs(h[best + 1])
            let d = a - 2 * b + c
            if d != 0 { frac += max(-0.5, min(0.5, 0.5 * (a - c) / d)) }
        }
        return (best, frac)
    }
}

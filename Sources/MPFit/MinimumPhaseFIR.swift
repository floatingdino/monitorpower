import Foundation
import MPCore

/// Minimum-phase FIR design from a magnitude curve (homomorphic / real-cepstrum method).
///
/// The log magnitude is sampled on the FFT bins, its real cepstrum folded onto positive
/// quefrencies (which yields the minimum-phase spectrum with the same magnitude), exponentiated,
/// transformed back to an impulse response, and truncated to `taps` with a short half-Hann fade
/// over the final 1/16 of the taps.
public enum MinimumPhaseFIR {
    /// Designs taps whose magnitude follows `magnitude` (dB; extended with constant edges outside
    /// its range, values clamped to [−120, +60] dB).
    ///
    /// - Parameters:
    ///   - magnitude: requested magnitude response (phase ignored).
    ///   - taps: output length (≥ 1).
    ///   - sampleRate: sample rate in Hz.
    ///   - fftSize: design FFT size (power of two); default max(8·taps, 16384).
    public static func design(magnitude: FrequencyResponse, taps: Int, sampleRate: Double,
                              fftSize: Int? = nil) -> [Float] {
        precondition(taps >= 1 && sampleRate > 0 && magnitude.count > 0)
        let n = FFT.nextPowerOfTwo(fftSize ?? max(8 * taps, 16_384))
        let bins = FrequencyGrid.fftBins(fftSize: n, sampleRate: sampleRate)  // 1...n/2
        let mag = magnitude.resampled(to: bins, extrapolation: .hold)!.magnitudeDB
        return design(binMagnitudeDB: [mag[0]] + mag, taps: taps, fftSize: n)
    }

    /// Designs a minimum-phase FIR equivalent to a PEQ cascade (+ preamp), evaluated exactly on
    /// the FFT bins (e.g. to export a `FitResult` as FIR: `filters: r.filters, preampDB: r.preampDB`).
    public static func design(filters: [PEQFilter], preampDB: Double = 0, taps: Int, sampleRate: Double,
                              fftSize: Int? = nil) -> [Float] {
        precondition(taps >= 1 && sampleRate > 0)
        let n = FFT.nextPowerOfTwo(fftSize ?? max(8 * taps, 16_384))
        let grid = FastGrid([0] + FrequencyGrid.fftBins(fftSize: n, sampleRate: sampleRate), sampleRate: sampleRate)
        var mag = [Double](repeating: preampDB, count: grid.count)
        var tmp = [Double]()
        for f in filters where f.enabled {
            grid.responseDB(f, into: &tmp)
            for i in 0..<mag.count { mag[i] += tmp[i] }
        }
        return design(binMagnitudeDB: mag, taps: taps, fftSize: n)
    }

    /// Magnitude (dB) of FIR `taps` at `frequencies` (direct DTFT evaluation).
    public static func magnitudeDB(taps: [Float], at frequencies: [Double], sampleRate: Double) -> [Double] {
        frequencies.map { f in
            let w = 2 * Double.pi * f / sampleRate
            var re = 0.0, im = 0.0
            for (k, h) in taps.enumerated() {
                re += Double(h) * cos(w * Double(k))
                im -= Double(h) * sin(w * Double(k))
            }
            return 10 * log10(max(re * re + im * im, 1e-30))
        }
    }

    /// `binMagnitudeDB` holds bins 0...n/2.
    static func design(binMagnitudeDB: [Double], taps: Int, fftSize n: Int) -> [Float] {
        let half = n / 2
        precondition(binMagnitudeDB.count == half + 1)
        let ln10over20 = log(10.0) / 20
        var logMag = [Double](repeating: 0, count: n)
        for k in 0...half {
            let v = min(max(binMagnitudeDB[k], -120), 60) * ln10over20
            logMag[k] = v
            if k > 0 && k < half { logMag[n - k] = v }
        }
        let cep = FFT.inverse(real: logMag, imag: [Double](repeating: 0, count: n)).real
        var folded = [Double](repeating: 0, count: n)
        folded[0] = cep[0]
        for k in 1..<half { folded[k] = 2 * cep[k] }
        folded[half] = cep[half]
        let spec = FFT.forward(real: folded)
        var re = [Double](repeating: 0, count: n), im = [Double](repeating: 0, count: n)
        for k in 0..<n {
            let a = exp(spec.real[k])
            re[k] = a * cos(spec.imag[k])
            im[k] = a * sin(spec.imag[k])
        }
        let h = FFT.inverse(real: re, imag: im).real
        let count = min(taps, n)
        var out = (0..<count).map { Float(h[$0]) }
        let fade = max(count / 16, 0)
        if fade > 1 {
            for i in 0..<fade {
                let w = 0.5 * (1 + cos(Double.pi * Double(i + 1) / Double(fade)))
                out[count - fade + i] *= Float(w)
            }
        }
        if taps > count { out += [Float](repeating: 0, count: taps - count) }
        return out
    }
}

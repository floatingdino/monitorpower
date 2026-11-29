import Accelerate
import Foundation
import MPCore

/// Internal DSP helpers that MPCore has no public equivalent for.
///
/// T20 consolidation: phase wrapping now uses `FrequencyResponse.wrapPhase` (identical rule,
/// (−180°, 180°]). `logGrid` stays because its end-point
/// rule differs from `FrequencyGrid.logSpaced` (it appends `fmax` whenever the last whole step falls
/// short; `logSpaced` snaps the last point onto `fmax` when within 1 % of a step), and switching
/// would move analysis grid points. MPCore has no public dB helpers.
enum DSP {
    static func dB20(_ x: Double) -> Double { 20 * log10(max(x, 1e-300)) }
    static func dB10(_ x: Double) -> Double { 10 * log10(max(x, 1e-300)) }
    static func fromDB20(_ d: Double) -> Double { pow(10, d / 20) }

    /// Log-spaced grid from `fmin` to `fmax` (inclusive) at `pointsPerOctave`.
    static func logGrid(from fmin: Double, to fmax: Double, pointsPerOctave: Int) -> [Double] {
        precondition(fmin > 0 && fmax > fmin && pointsPerOctave > 0, "invalid log grid")
        let ppo = Double(pointsPerOctave)
        let n = Int((log2(fmax / fmin) * ppo + 1e-9).rounded(.down))
        var f = (0...n).map { fmin * pow(2, Double($0) / ppo) }
        if f.last! < fmax * (1 - 1e-9) { f.append(fmax) }
        return f
    }

    /// Raised-cosine rise: 0 at x<=0, 1 at x>=1.
    static func hannRise(_ x: Double) -> Double {
        if x <= 0 { return 0 }
        if x >= 1 { return 1 }
        return 0.5 - 0.5 * cos(Double.pi * x)
    }

    /// Linear convolution via FFT (used by tests).
    static func fftConvolve(_ a: [Double], _ b: [Double]) -> [Double] {
        guard !a.isEmpty, !b.isEmpty else { return [] }
        let outCount = a.count + b.count - 1
        let n = FFT.nextPowerOfTwo(outCount)
        let fa = FFT.forward(real: a + [Double](repeating: 0, count: n - a.count))
        let fb = FFT.forward(real: b + [Double](repeating: 0, count: n - b.count))
        var re = [Double](repeating: 0, count: n)
        var im = [Double](repeating: 0, count: n)
        for k in 0..<n {
            re[k] = fa.real[k] * fb.real[k] - fa.imag[k] * fb.imag[k]
            im[k] = fa.real[k] * fb.imag[k] + fa.imag[k] * fb.real[k]
        }
        return Array(FFT.inverse(real: re, imag: im).real[0..<outCount])
    }

    static func peakAbs(_ x: [Double]) -> Double {
        guard !x.isEmpty else { return 0 }
        var m = 0.0
        vDSP_maxmgvD(x, 1, &m, vDSP_Length(x.count))
        return m
    }

    static func rms(_ x: ArraySlice<Double>) -> Double {
        guard !x.isEmpty else { return 0 }
        var r = 0.0
        x.withUnsafeBufferPointer { vDSP_rmsqvD($0.baseAddress!, 1, &r, vDSP_Length($0.count)) }
        return r
    }

    /// Circular read of `count` samples of `h` starting at `start` (may be negative).
    static func circularSlice(_ h: [Double], start: Int, count: Int) -> [Double] {
        let n = h.count
        var out = [Double](repeating: 0, count: count)
        for i in 0..<count {
            var idx = (start + i) % n
            if idx < 0 { idx += n }
            out[i] = h[idx]
        }
        return out
    }

}

/// Evaluates the DTFT of a (windowed) segment at arbitrary frequencies using vDSP.
/// X(ω) = Σ x[n] · e^{-jω(n - ref)}.
final class DTFTEvaluator {
    private var index: [Double] = []
    private var phase: [Double] = []
    private var cosBuf: [Double] = []
    private var sinBuf: [Double] = []

    private func ensure(_ n: Int) {
        guard index.count < n else { return }
        index = (0..<n).map(Double.init)
        phase = [Double](repeating: 0, count: n)
        cosBuf = [Double](repeating: 0, count: n)
        sinBuf = [Double](repeating: 0, count: n)
    }

    func evaluate(_ x: [Double], ref: Double, omega: Double) -> (re: Double, im: Double) {
        let n = x.count
        guard n > 0 else { return (0, 0) }
        ensure(n)
        var w = omega
        var c = -omega * ref
        vDSP_vsmsaD(index, 1, &w, &c, &phase, 1, vDSP_Length(n))
        var cnt = Int32(n)
        vvsincos(&sinBuf, &cosBuf, phase, &cnt)
        var re = 0.0, im = 0.0
        vDSP_dotprD(x, 1, cosBuf, 1, &re, vDSP_Length(n))
        vDSP_dotprD(x, 1, sinBuf, 1, &im, vDSP_Length(n))
        return (re, -im)
    }
}

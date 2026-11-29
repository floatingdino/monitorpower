import Foundation
import MPCore
@testable import MPMeasure

/// Synthetic "systems" for exercising the measurement pipeline (test-only, hand-rolled).
enum Synth {
    /// RBJ peaking biquad coefficients (normalised, a0 = 1).
    struct Biquad {
        var b0, b1, b2, a1, a2: Double

        static func peak(f0: Double, gainDB: Double, q: Double, fs: Double) -> Biquad {
            let A = pow(10, gainDB / 40), w = 2 * Double.pi * f0 / fs
            let alpha = sin(w) / (2 * q), c = cos(w)
            let a0 = 1 + alpha / A
            return Biquad(b0: (1 + alpha * A) / a0, b1: -2 * c / a0, b2: (1 - alpha * A) / a0,
                          a1: -2 * c / a0, a2: (1 - alpha / A) / a0)
        }

        func process(_ x: [Double]) -> [Double] {
            var y = [Double](repeating: 0, count: x.count)
            var x1 = 0.0, x2 = 0.0, y1 = 0.0, y2 = 0.0
            for n in 0..<x.count {
                let v = b0 * x[n] + b1 * x1 + b2 * x2 - a1 * y1 - a2 * y2
                x2 = x1; x1 = x[n]; y2 = y1; y1 = v; y[n] = v
            }
            return y
        }

        func response(_ f: Double, fs: Double) -> (re: Double, im: Double) {
            let w = 2 * Double.pi * f / fs
            let nr = b0 + b1 * cos(w) + b2 * cos(2 * w), ni = -(b1 * sin(w) + b2 * sin(2 * w))
            let dr = 1 + a1 * cos(w) + a2 * cos(2 * w), di = -(a1 * sin(w) + a2 * sin(2 * w))
            let d = dr * dr + di * di
            return ((nr * dr + ni * di) / d, (ni * dr - nr * di) / d)
        }
    }

    static func delay(_ x: [Double], _ d: Int) -> [Double] {
        guard d > 0 else { return x }
        return [Double](repeating: 0, count: d) + x.dropLast(d)
    }

    /// Direct FIR (taps short), output length = input length.
    static func fir(_ x: [Double], _ taps: [Double]) -> [Double] {
        var y = [Double](repeating: 0, count: x.count)
        for n in 0..<x.count {
            var s = 0.0
            for (k, t) in taps.enumerated() where n - k >= 0 { s += t * x[n - k] }
            y[n] = s
        }
        return y
    }

    static func firResponse(_ taps: [Double], f: Double, fs: Double) -> (re: Double, im: Double) {
        let w = 2 * Double.pi * f / fs
        var re = 0.0, im = 0.0
        for (k, t) in taps.enumerated() { re += t * cos(w * Double(k)); im -= t * sin(w * Double(k)) }
        return (re, im)
    }

    /// Deterministic Gaussian noise (LCG + Box–Muller).
    static func noise(count: Int, sigma: Double, seed: UInt64 = 12345) -> [Double] {
        var s = seed
        func u() -> Double {
            s = s &* 6364136223846793005 &+ 1442695040888963407
            return (Double(s >> 11) + 0.5) / Double(1 << 53)
        }
        return (0..<count).map { _ in sigma * sqrt(-2 * log(u())) * cos(2 * .pi * u()) }
    }

    static func add(_ a: [Double], _ b: [Double]) -> [Double] { zip(a, b).map { $0 + $1 } }

    static func playback(_ sweep: LogSweep) -> [Double] { sweep.playback.map(Double.init) }

    static func dB(_ z: (re: Double, im: Double)) -> Double { 20 * log10(hypot(z.re, z.im)) }
    static func deg(_ z: (re: Double, im: Double)) -> Double { atan2(z.im, z.re) * 180 / .pi }

    static func phaseDiff(_ a: Double, _ b: Double) -> Double { FrequencyResponse.wrapPhase(a - b) }
}

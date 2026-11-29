import Accelerate
import Foundation
import MPCore

/// Deterministic pseudo-random generator (SplitMix64). Platform-independent and stable across
/// Swift versions, unlike `SystemRandomNumberGenerator`, so seeded scenarios are reproducible.
struct SimRNG {
    private var state: UInt64

    init(seed: UInt64) { state = seed }

    /// Derives an independent stream seed from a base seed and a tag.
    static func mix(_ seed: UInt64, _ tag: UInt64) -> UInt64 {
        var r = SimRNG(seed: seed ^ (tag &* 0x9E37_79B9_7F4A_7C15))
        return r.next()
    }

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }

    /// Uniform in (0, 1).
    mutating func uniform() -> Double { (Double(next() >> 11) + 0.5) / Double(1 << 53) }

    /// Uniform in [-1, 1).
    mutating func symmetric() -> Double { 2 * uniform() - 1 }

    /// Standard normal (Box–Muller, one value per call).
    mutating func gaussian() -> Double {
        let u1 = uniform(), u2 = uniform()
        return (-2 * log(u1)).squareRoot() * cos(2 * Double.pi * u2)
    }

    mutating func gaussianArray(count: Int) -> [Double] {
        var out = [Double](repeating: 0, count: count)
        for i in 0..<count { out[i] = gaussian() }
        return out
    }
}

/// Internal DSP building blocks for the simulator.
enum SimDSP {
    static func dbToLinear(_ db: Double) -> Double { pow(10, db / 20) }

    /// Runs a biquad cascade (transposed direct form II, double precision) over `x` in place.
    static func runCascade(_ x: inout [Double], sections: [Biquad]) {
        guard !sections.isEmpty, !x.isEmpty else { return }
        let n = x.count
        x.withUnsafeMutableBufferPointer { bp in
            let p = bp.baseAddress!
            for s in sections {
                let b0 = s.b0, b1 = s.b1, b2 = s.b2, a1 = s.a1, a2 = s.a2
                var z1 = 0.0, z2 = 0.0
                for i in 0..<n {
                    let xi = p[i]
                    let y = b0 * xi + z1
                    z1 = b1 * xi - a1 * y + z2
                    z2 = b2 * xi - a2 * y
                    p[i] = y
                }
            }
        }
    }

    static func scale(_ x: inout [Double], by g: Double) {
        guard g != 1, !x.isEmpty else { return }
        var gg = g
        let n = vDSP_Length(x.count)
        x.withUnsafeMutableBufferPointer { vDSP_vsmulD($0.baseAddress!, 1, &gg, $0.baseAddress!, 1, n) }
    }

    static func add(_ x: inout [Double], _ y: [Double]) {
        precondition(x.count == y.count)
        guard !x.isEmpty else { return }
        let n = vDSP_Length(x.count)
        x.withUnsafeMutableBufferPointer { vDSP_vaddD($0.baseAddress!, 1, y, 1, $0.baseAddress!, 1, n) }
    }

    static func rms(_ x: [Double]) -> Double {
        guard !x.isEmpty else { return 0 }
        var r = 0.0
        vDSP_rmsqvD(x, 1, &r, vDSP_Length(x.count))
        return r
    }

    /// Linear convolution of `x` with the product of the given FIRs, computed in one FFT pass.
    /// Output length = x.count + Σ(len − 1).
    static func fftConvolve(_ x: [Double], firs: [[Double]]) -> [Double] {
        let firs = firs.filter { !$0.isEmpty }
        guard !x.isEmpty, !firs.isEmpty else { return x }
        let outCount = x.count + firs.reduce(0) { $0 + $1.count - 1 }
        let n = FFT.nextPowerOfTwo(outCount)
        var acc = FFT.forward(real: x + [Double](repeating: 0, count: n - x.count))
        for h in firs {
            let H = FFT.forward(real: h + [Double](repeating: 0, count: n - h.count))
            for k in 0..<n {
                let re = acc.real[k] * H.real[k] - acc.imag[k] * H.imag[k]
                let im = acc.real[k] * H.imag[k] + acc.imag[k] * H.real[k]
                acc.real[k] = re; acc.imag[k] = im
            }
        }
        return Array(FFT.inverse(real: acc.real, imag: acc.imag).real[0..<outCount])
    }

    /// Exact DTFT H(f) = Σ h[n] e^{-j2πfn/fs} at each frequency (vectorised).
    static func dtft(_ h: [Double], at frequencies: [Double], sampleRate: Double) -> [Complex] {
        let n = h.count
        guard n > 0 else { return frequencies.map { _ in Complex(re: 0, im: 0) } }
        if n == 1 { return frequencies.map { _ in Complex(re: h[0], im: 0) } }
        var phase = [Double](repeating: 0, count: n)
        var s = [Double](repeating: 0, count: n), c = [Double](repeating: 0, count: n)
        var cnt = Int32(n)
        return frequencies.map { f in
            var start = 0.0
            var step = -2 * Double.pi * f / sampleRate
            vDSP_vrampD(&start, &step, &phase, 1, vDSP_Length(n))
            vvsincos(&s, &c, phase, &cnt)
            var re = 0.0, im = 0.0
            vDSP_dotprD(h, 1, c, 1, &re, vDSP_Length(n))
            vDSP_dotprD(h, 1, s, 1, &im, vDSP_Length(n))
            return Complex(re: re, im: im)
        }
    }

    /// Minimum-phase FIR whose magnitude follows `response` (dB over frequency, held constant
    /// outside its range), designed by the real-cepstrum method on an `fftSize`-point grid and
    /// truncated to `fftSize / 2` taps with a short raised-cosine taper on the last eighth.
    static func minimumPhaseFIR(magnitude response: FrequencyResponse, sampleRate: Double,
                                fftSize: Int) -> [Double] {
        let n = fftSize, half = n / 2
        var logMag = [Double](repeating: 0, count: n)
        for k in 0...half {
            let f = max(Double(k) * sampleRate / Double(n), 1e-3)
            let db = response.magnitude(at: f, extrapolation: .hold) ?? 0
            logMag[k] = db / 20 * log(10.0)  // natural log of linear magnitude
            if k > 0 && k < half { logMag[n - k] = logMag[k] }
        }
        // Real cepstrum.
        let cep = FFT.inverse(real: logMag, imag: [Double](repeating: 0, count: n)).real
        // Fold to a causal cepstrum (minimum phase).
        var folded = [Double](repeating: 0, count: n)
        folded[0] = cep[0]
        for i in 1..<half { folded[i] = 2 * cep[i] }
        folded[half] = cep[half]
        let spec = FFT.forward(real: folded)
        var re = [Double](repeating: 0, count: n), im = [Double](repeating: 0, count: n)
        for k in 0..<n {
            let m = exp(spec.real[k])
            re[k] = m * cos(spec.imag[k]); im[k] = m * sin(spec.imag[k])
        }
        var h = Array(FFT.inverse(real: re, imag: im).real[0..<half])
        let taper = half / 8
        for i in 0..<taper {
            let u = Double(i + 1) / Double(taper)
            h[half - taper + i] *= 0.5 * (1 + cos(Double.pi * u))
        }
        return h
    }

    // MARK: Fractional delay / resampling

    /// Half-length of the windowed-sinc interpolation kernel (taps = 2·K).
    static let interpHalfLength = 32
    private static let kaiserBeta = 8.0

    private static func besselI0(_ x: Double) -> Double {
        var sum = 1.0, term = 1.0
        let y = x * x / 4
        for k in 1..<50 {
            term *= y / Double(k * k)
            sum += term
            if term < 1e-17 * sum { break }
        }
        return sum
    }

    /// Kaiser-windowed sinc evaluated at offset `x` (samples) from the interpolation point.
    static func interpKernel(_ x: Double) -> Double {
        let k = Double(interpHalfLength)
        guard abs(x) < k else { return 0 }
        let sinc = x == 0 ? 1 : sin(Double.pi * x) / (Double.pi * x)
        let r = x / k
        return sinc * besselI0(kaiserBeta * (1 - r * r).squareRoot()) / besselI0(kaiserBeta)
    }

    /// Delays `y` by `delay` ≥ 0 samples (fractional allowed) and returns `count` samples:
    /// out[n] = y(n − delay). Integer delays are an exact shift.
    static func delayed(_ y: [Double], by delay: Double, count: Int) -> [Double] {
        precondition(delay >= 0, "latency must be >= 0")
        let d = Int(delay.rounded(.down))
        let frac = delay - Double(d)
        var out = [Double](repeating: 0, count: count)
        if frac < 1e-12 {
            for i in 0..<count where i - d >= 0 && i - d < y.count { out[i] = y[i - d] }
            return out
        }
        // t = n − d − frac; base = n − d − 1; u = 1 − frac. out[n] = Σ_p y[base − K + 1 + p]·k[p].
        let K = interpHalfLength, taps = 2 * K
        let u = 1 - frac
        let kernel = (0..<taps).map { p in interpKernel(u - Double(p - K + 1)) }
        // y index for (n, p): n − d − K + p. Pad so that index ≥ 0.
        let padL = d + K
        let need = count + taps
        var ypad = [Double](repeating: 0, count: max(padL + y.count, need) + taps)
        for i in 0..<y.count { ypad[padL + i] = y[i] }
        // ypad[n + p + (padL − d − K)] = ypad[n + p]
        ypad.withUnsafeBufferPointer { yp in
            out.withUnsafeMutableBufferPointer { op in
                vDSP_convD(yp.baseAddress!, 1, kernel, 1, op.baseAddress!, 1,
                           vDSP_Length(count), vDSP_Length(taps))
            }
        }
        return out
    }

    /// Resamples `y` onto a capture clock running `ppm` parts-per-million fast relative to the
    /// playback clock, also applying `delay` (in capture samples): out[n] = y((n − delay)/(1+ε)).
    static func resampled(_ y: [Double], clockOffsetPPM ppm: Double, delay: Double, count: Int) -> [Double] {
        let eps = ppm * 1e-6
        let K = interpHalfLength, taps = 2 * K
        let phases = 1024
        // Polyphase table: row q holds taps for u = q / phases.
        var table = [Double](repeating: 0, count: (phases + 1) * taps)
        for q in 0...phases {
            let u = Double(q) / Double(phases)
            for p in 0..<taps { table[q * taps + p] = interpKernel(u - Double(p - K + 1)) }
        }
        var out = [Double](repeating: 0, count: count)
        let ratio = 1 / (1 + eps)
        let ny = y.count
        y.withUnsafeBufferPointer { yp in
            table.withUnsafeBufferPointer { tp in
                out.withUnsafeMutableBufferPointer { op in
                    for n in 0..<count {
                        let t = Double(n) * ratio - delay * ratio
                        let base = Int(t.rounded(.down))
                        let u = t - Double(base)
                        let qf = u * Double(phases)
                        let q = min(Int(qf), phases - 1)
                        let w = qf - Double(q)
                        let r0 = tp.baseAddress! + q * taps, r1 = r0 + taps
                        var acc = 0.0
                        let start = base - K + 1
                        if start >= 0 && start + taps <= ny {
                            let src = yp.baseAddress! + start
                            for p in 0..<taps { acc += src[p] * (r0[p] + w * (r1[p] - r0[p])) }
                        } else {
                            for p in 0..<taps {
                                let idx = start + p
                                if idx >= 0 && idx < ny { acc += yp[idx] * (r0[p] + w * (r1[p] - r0[p])) }
                            }
                        }
                        op[n] = acc
                    }
                }
            }
        }
        return out
    }

    // MARK: Noise

    /// Seeded noise with sine-referenced RMS level `levelDBFS` (RMS = 10^(L/20)/√2, matching
    /// MPMeasure's noise-floor convention).
    static func noise(count: Int, colour: NoiseColour, levelDBFS: Double, seed: UInt64) -> [Double] {
        guard count > 0 else { return [] }
        var rng = SimRNG(seed: seed)
        var x: [Double]
        switch colour {
        case .white:
            x = rng.gaussianArray(count: count)
        case .pink:
            // Paul Kellet's refined pink filter (±0.05 dB above ~10 Hz at 44.1/48 kHz), warmed up.
            var b0 = 0.0, b1 = 0.0, b2 = 0.0, b3 = 0.0, b4 = 0.0, b5 = 0.0, b6 = 0.0
            let warm = 20_000
            x = [Double](repeating: 0, count: count)
            for i in 0..<(count + warm) {
                let w = rng.gaussian()
                b0 = 0.99886 * b0 + w * 0.0555179
                b1 = 0.99332 * b1 + w * 0.0750759
                b2 = 0.96900 * b2 + w * 0.1538520
                b3 = 0.86650 * b3 + w * 0.3104856
                b4 = 0.55000 * b4 + w * 0.5329522
                b5 = -0.7616 * b5 - w * 0.0168980
                let p = b0 + b1 + b2 + b3 + b4 + b5 + b6 + w * 0.5362
                b6 = w * 0.115926
                if i >= warm { x[i - warm] = p }
            }
        }
        let target = pow(10, levelDBFS / 20) / 2.0.squareRoot()
        let r = rms(x)
        if r > 0 { scale(&x, by: target / r) }
        return x
    }
}

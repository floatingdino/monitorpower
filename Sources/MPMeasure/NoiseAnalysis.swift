import Accelerate
import Foundation
import MPCore

/// Background-noise estimate from the silent parts of a recording (leading silence and, when the
/// recording is long enough, the trailing silence after the sweep has decayed).
///
/// Method: each silent segment is cut into 50 %-overlapping Hann frames; every frame has its
/// mean *and linear trend* removed before the FFT (so DC offset and slow infrasonic drift, which
/// are irrelevant to a band-limited sweep measurement, do not leak into low bins), and the frame
/// periodograms are averaged (Welch). The PSD is normalised as a variance density per bin: an
/// M-sample rectangular FFT of the same noise has E|N_k|² = M · S(f_k), and the variance in a band
/// is (2/M) · Σ S_k over the band's bins.
struct NoiseEstimate {
    /// Variance density per bin, bins 0...M/2.
    var psd: [Double]
    /// Welch frame length M.
    var length: Int
    var sampleRate: Double
    /// Mean of all silent samples (linear, full scale = 1).
    var dc: Double
    /// RMS of all silent samples including DC and drift (the pre-T19 "noise floor").
    var rawRMS: Double
    /// Number of silent samples analysed.
    var sampleCount: Int
    /// Seconds of leading / trailing silence used.
    var leadSeconds: Double
    var trailSeconds: Double

    var binWidth: Double { sampleRate / Double(length) }

    func bin(_ f: Double) -> Int { min(length / 2, max(0, Int((f / binWidth).rounded()))) }

    /// Noise variance (linear²) between `lo` and `hi` Hz.
    func variance(from lo: Double, to hi: Double) -> Double {
        guard hi > lo else { return 0 }
        let k0 = max(1, Int((lo / binWidth).rounded(.up)))
        let k1 = min(length / 2 - 1, Int((hi / binWidth).rounded(.down)))
        guard k1 >= k0 else { return 0 }
        var s = 0.0
        for k in k0...k1 { s += psd[k] }
        return 2 * s / Double(length)
    }

    /// Mean variance density over ±`halfWidthOctaves` around `f` (at least the nearest bin).
    func density(at f: Double, halfWidthOctaves: Double) -> Double {
        let r = pow(2, halfWidthOctaves)
        let k0 = bin(f / r), k1 = max(k0, bin(f * r))
        var s = 0.0
        for k in k0...k1 { s += psd[k] }
        return s / Double(k1 - k0 + 1)
    }

    /// Frequency below which `fraction` of the noise power in [lo, hi] lies.
    func cumulativeFrequency(fraction: Double, from lo: Double, to hi: Double) -> Double? {
        let k0 = max(1, Int((lo / binWidth).rounded(.up)))
        let k1 = min(length / 2 - 1, Int((hi / binWidth).rounded(.down)))
        guard k1 >= k0 else { return nil }
        let total = psd[k0...k1].reduce(0, +)
        guard total > 0 else { return nil }
        var acc = 0.0
        for k in k0...k1 {
            acc += psd[k]
            if acc >= fraction * total { return Double(k) * binWidth }
        }
        return Double(k1) * binWidth
    }

    /// Welch estimate over several segments. Frames are `maxLength` long (power of two) or the
    /// largest power of two that fits the longest segment (>= 256); shorter segments are ignored.
    /// With `minFrames`, the frame length is halved (down to `minLength`) until at least that many
    /// frames are averaged; nil if that is impossible.
    static func estimate(segments: [ArraySlice<Double>], sampleRate: Double, maxLength: Int = 8192,
                         minFrames: Int = 1, minLength: Int = 256,
                         leadSeconds: Double, trailSeconds: Double) -> NoiseEstimate? {
        let all = segments.filter { !$0.isEmpty }
        let count = all.reduce(0) { $0 + $1.count }
        guard count > 0 else { return nil }
        var sum = 0.0, sumSq = 0.0
        for s in all { for v in s { sum += v; sumSq += v * v } }
        let dc = sum / Double(count)
        let rawRMS = (sumSq / Double(count)).squareRoot()

        let longest = all.map(\.count).max() ?? 0
        func frameCount(_ l: Int) -> Int { all.reduce(0) { $0 + ($1.count >= l ? ($1.count - l) / (l / 2) + 1 : 0) } }
        var len = maxLength
        while (len > longest || frameCount(len) < minFrames) && len > minLength { len /= 2 }
        guard longest >= len, len >= max(256, minLength), frameCount(len) >= minFrames else { return nil }
        let w = (0..<len).map { 0.5 - 0.5 * cos(2 * Double.pi * Double($0) / Double(len)) }
        let w2 = w.reduce(0) { $0 + $1 * $1 }
        // Least-squares line fit basis (centred index).
        let tc = (0..<len).map { Double($0) - Double(len - 1) / 2 }
        let tt = tc.reduce(0) { $0 + $1 * $1 }
        var acc = [Double](repeating: 0, count: len / 2 + 1)
        var frames = 0
        for s in all where s.count >= len {
            var start = s.startIndex
            while start + len <= s.endIndex {
                var seg = Array(s[start..<start + len])
                var mean = 0.0
                vDSP_meanvD(seg, 1, &mean, vDSP_Length(len))
                var slope = 0.0
                vDSP_dotprD(seg, 1, tc, 1, &slope, vDSP_Length(len))
                slope /= tt
                for i in 0..<len { seg[i] = (seg[i] - mean - slope * tc[i]) * w[i] }
                let f = FFT.forward(real: seg)
                for k in 0...len / 2 { acc[k] += f.real[k] * f.real[k] + f.imag[k] * f.imag[k] }
                frames += 1
                start += len / 2
            }
        }
        guard frames > 0 else { return nil }
        return NoiseEstimate(psd: acc.map { $0 / (Double(frames) * w2) }, length: len, sampleRate: sampleRate,
                             dc: dc, rawRMS: rawRMS, sampleCount: count,
                             leadSeconds: leadSeconds, trailSeconds: trailSeconds)
    }

    /// Finds narrow tonal lines in [lo, hi] standing at least `prominenceDB` above the median of the
    /// neighbouring bins (±5…20 bins), with parabolic (log-power) frequency interpolation; returns at
    /// most `maxCount` lines, strongest first, each with its power (variance, linear²) over the Hann
    /// main lobe above the local floor.
    func tonalLines(from lo: Double, to hi: Double, prominenceDB: Double,
                    maxCount: Int = 16) -> [(frequency: Double, power: Double, prominence: Double)] {
        let k0 = max(3, bin(lo)), k1 = min(length / 2 - 22, bin(hi))
        guard k1 > k0 else { return [] }
        var out: [(Double, Double, Double)] = []
        for k in k0...k1 {
            let v = psd[k]
            guard v > 0, v > psd[k - 1], v >= psd[k + 1], v > psd[k - 2], v >= psd[k + 2] else { continue }
            var neigh: [Double] = []
            for j in max(1, k - 20)...(k + 20) where abs(j - k) >= 5 { neigh.append(psd[j]) }
            guard neigh.count >= 12 else { continue }
            neigh.sort()
            let floor = neigh[neigh.count / 2]
            guard floor > 0 else { continue }
            let prom = 10 * log10(v / floor)
            guard prom >= prominenceDB else { continue }
            let a = log(max(psd[k - 1], 1e-300)), b = log(v), c = log(max(psd[k + 1], 1e-300))
            let den = a - 2 * b + c
            let d = den != 0 ? max(-0.5, min(0.5, 0.5 * (a - c) / den)) : 0
            var line = 0.0
            for j in (k - 2)...(k + 2) { line += max(0, psd[j] - floor) }
            out.append(((Double(k) + d) * binWidth, 2 * line / Double(length), prom))
        }
        return Array(out.sorted { $0.1 > $1.1 }.prefix(maxCount)).map { (frequency: $0.0, power: $0.1, prominence: $0.2) }
    }

    /// Frequency tolerance for matching a line to a nominal frequency.
    func tolerance(_ f: Double) -> Double { max(0.25 * binWidth, 0.005 * f) }

    /// Tonal noise analysis: prominent lines between `bandLow` and min(2 kHz, `bandHigh`), the
    /// harmonic series explaining most of them (if any), and whether they are mains hum
    /// (lines within tolerance of k·50 Hz or k·60 Hz, k = 1…8, including the fundamental or ≥ 2 orders).
    func analyzeTones(prominenceDB: Double, bandLow: Double, bandHigh: Double) -> (TonalNoise?, MainsHum?) {
        let lines = tonalLines(from: bandLow, to: min(2000, bandHigh), prominenceDB: prominenceDB)
        guard !lines.isEmpty else { return (nil, nil) }
        let inBand = variance(from: bandLow, to: bandHigh)
        func fraction(_ p: Double) -> Double { inBand > 0 ? min(1, p / inBand) : 0 }
        func matches(_ f: Double, _ c: Double) -> Int? {
            let k = (f / c).rounded()
            return k >= 1 && abs(f - k * c) <= tolerance(f) ? Int(k) : nil
        }

        // Harmonic series: candidate fundamentals from the strongest lines divided by 1…4.
        var best: (c: Double, n: Int)? = nil
        for l in lines.prefix(4) {
            for k in 1...4 {
                let c = l.frequency / Double(k)
                guard c >= 15 else { continue }
                let n = lines.filter { matches($0.frequency, c) != nil }.count
                if best == nil || n > best!.n || (n == best!.n && c > best!.c) { best = (c, n) }
            }
        }
        var fundamental: Double? = nil, orders: [Int] = []
        if let b = best, b.n >= 3, 2 * b.n >= lines.count {
            // Refine: least-squares fundamental over the matched lines.
            let m = lines.compactMap { l in matches(l.frequency, b.c).map { (l.frequency, Double($0)) } }
            let c = m.reduce(0) { $0 + $1.0 * $1.1 } / m.reduce(0) { $0 + $1.1 * $1.1 }
            fundamental = c
            orders = Array(Set(lines.compactMap { matches($0.frequency, c) })).sorted()
        }
        let total = lines.reduce(0) { $0 + $1.power }
        let tonal = TonalNoise(tones: lines.sorted { $0.frequency < $1.frequency }.map {
                                   NoiseTone(frequency: $0.frequency, levelDBFS: QualityAnalysis.rmsDBFS($0.power.squareRoot()),
                                             prominenceDB: $0.prominence) },
                               seriesFundamental: fundamental, seriesOrders: orders,
                               levelDBFS: QualityAnalysis.rmsDBFS(total.squareRoot()),
                               fractionOfInBandNoise: fraction(total))

        var hum: MainsHum? = nil, humPower = 0.0
        for f0 in [50.0, 60.0] {
            var ords: [Int] = [], power = 0.0, prom = -Double.infinity
            for l in lines {
                guard let k = matches(l.frequency, f0), k <= 8 else { continue }
                ords.append(k); power += l.power; prom = max(prom, l.prominence)
            }
            guard ords.contains(1) || Set(ords).count >= 2, power > 0 else { continue }
            if power > humPower {
                humPower = power
                hum = MainsHum(fundamental: f0, harmonicOrders: Array(Set(ords)).sorted(),
                               levelDBFS: QualityAnalysis.rmsDBFS(power.squareRoot()), maxProminenceDB: prom,
                               noiseFloorWithoutHumDBFS: QualityAnalysis.rmsDBFS(max(0, inBand - power).squareRoot()),
                               fractionOfInBandNoise: fraction(power))
            }
        }
        return (tonal, hum)
    }
}

/// Noise power gain of the deconvolver per frequency: for each FFT bin of the excitation,
/// G_k = B_k² · |X_k|² / (|X_k|² + ε_k)², with the same band-limit B and regularisation ε as
/// `Deconvolver.deconvolve` (≈ 1/|X_k|² in band). Queried as a local mean, which matters near the
/// band edges where the chirp's Fresnel ripple makes mean(1/|X|²) ≫ 1/mean(|X|²).
struct DeconvolutionNoiseGain {
    private var prefix: [Double]
    private var df: Double
    private var half: Int

    init(excitation x: [Double], sampleRate: Double, band: ClosedRange<Double>, config: DeconvolutionConfig) {
        let n = FFT.nextPowerOfTwo(x.count)
        let X = FFT.forward(real: x + [Double](repeating: 0, count: n - x.count))
        half = n / 2
        df = sampleRate / Double(n)
        let f1 = band.lowerBound, f2 = band.upperBound, t = max(config.transitionOctaves, 1e-6)
        var p2 = [Double](repeating: 0, count: half + 1), B = p2
        var meanP = 0.0, cnt = 0
        for k in 0...half {
            let f = Double(k) * df
            p2[k] = X.real[k] * X.real[k] + X.imag[k] * X.imag[k]
            if f <= 0 { B[k] = 0 }
            else if f < f1 { B[k] = DSP.hannRise((log2(f / f1) + t) / t) }
            else if f <= f2 { B[k] = 1 }
            else { B[k] = DSP.hannRise((t - log2(f / f2)) / t) }
            if f >= f1 && f <= f2 { meanP += p2[k]; cnt += 1 }
        }
        meanP = cnt > 0 ? meanP / Double(cnt) : 1
        let eIn = config.inBandRegularization * meanP, eOut = config.outOfBandRegularization * meanP
        var pre = [Double](repeating: 0, count: half + 2)
        for k in 0...half {
            let den = p2[k] + eIn * B[k] + eOut * (1 - B[k])
            let g = den > 0 ? B[k] * B[k] * p2[k] / (den * den) : 0
            pre[k + 1] = pre[k] + g
        }
        prefix = pre
    }

    /// Mean gain over ±`halfWidthOctaves` around `f` (at least ±2 bins).
    func gain(at f: Double, halfWidthOctaves: Double = 1.0 / 24) -> Double {
        let r = pow(2, halfWidthOctaves)
        let c = Int((f / df).rounded())
        let k0 = max(0, min(Int((f / r / df).rounded(.down)), c - 2))
        let k1 = min(half, max(Int((f * r / df).rounded(.up)), c + 2))
        guard k1 >= k0 else { return 0 }
        return (prefix[k1 + 1] - prefix[k0]) / Double(k1 - k0 + 1)
    }
}

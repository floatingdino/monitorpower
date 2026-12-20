import Foundation

/// Unity-magnitude (all-pass) FIR design from a phase curve (T82, `docs/phase-correction.md`).
///
/// The filter realises `exp(j·φ(f))` delayed by `latencySamples`, where `φ` is the requested phase. It is designed
/// by frequency sampling on a dense FFT grid, cut to `2 · latencySamples + 1` taps centred on the delay, tapered at
/// both ends and normalised to unity gain above the curve. A phase curve that asks for more negative group delay than the
/// latency provides cannot be realised: check the result with ``response(taps:latencySamples:at:sampleRate:)``.
public enum PhaseFIR {
    /// Requested phase at `frequency`, degrees.
    ///
    /// Inside the curve: linear over log-frequency. Below the first point: linear in frequency from the first
    /// point's phase to the nearest multiple of 180° at DC (a real filter is +1 or −1 there; −1 is what undoing a
    /// first-order all-pass takes). Above the last
    /// point: the last phase fades linearly over log-frequency to the nearest multiple of 360° one octave up.
    /// An empty curve is 0 everywhere.
    public static func phaseDeg(at frequency: Double, frequencies: [Double], phaseDeg: [Double]) -> Double {
        let n = min(frequencies.count, phaseDeg.count)
        guard n > 0, frequency.isFinite else { return 0 }
        let f0 = frequencies[0], p0 = phaseDeg[0]
        if frequency <= f0 {
            let dc = (p0 / 180).rounded() * 180
            guard f0 > 0, frequency > 0 else { return dc }
            return dc + (p0 - dc) * frequency / f0
        }
        let fl = frequencies[n - 1], pl = phaseDeg[n - 1]
        if frequency >= fl {
            let end = (pl / 360).rounded() * 360
            let t = min(1, log2(frequency / fl))
            return pl + (end - pl) * t
        }
        var lo = 0, hi = n - 1
        while hi - lo > 1 {
            let mid = (lo + hi) / 2
            if frequencies[mid] <= frequency { lo = mid } else { hi = mid }
        }
        let t = log(frequency / frequencies[lo]) / log(frequencies[hi] / frequencies[lo])
        return phaseDeg[lo] + (phaseDeg[hi] - phaseDeg[lo]) * t
    }

    /// Number of taps for a latency: `2 · latencySamples + 1` (the filter is centred on its delay).
    public static func tapCount(latencySamples: Int) -> Int { 2 * max(0, latencySamples) + 1 }

    /// Latency in whole samples for `latencyMS` at `sampleRate`.
    public static func latencySamples(ms latencyMS: Double, sampleRate: Double) -> Int {
        let v = (latencyMS / 1000 * sampleRate).rounded()
        return v.isFinite && v > 0 ? Int(v) : 0
    }

    /// Designs the taps. `frequencies` ascending and positive, `phaseDeg` the phase to add at each (same count).
    /// `latencySamples == 0` returns the identity `[1]`. Deterministic; not realtime-safe.
    public static func design(frequencies: [Double], phaseDeg: [Double], latencySamples: Int,
                              sampleRate: Double) -> [Float] {
        precondition(sampleRate > 0 && frequencies.count == phaseDeg.count)
        let d = max(0, latencySamples)
        guard d > 0, !frequencies.isEmpty else { return [1] }
        let taps = tapCount(latencySamples: d)
        // Bin spacing ≤ 0.5 Hz, and at least 4× the filter length so the discarded wrap-around is small.
        let n = FFT.nextPowerOfTwo(max(4 * taps, Int(sampleRate / 0.5)))
        let half = n / 2
        var re = [Double](repeating: 0, count: n), im = [Double](repeating: 0, count: n)
        for k in 0...half {
            let f = Double(k) * sampleRate / Double(n)
            let phi = Self.phaseDeg(at: f, frequencies: frequencies, phaseDeg: phaseDeg) * .pi / 180
                - 2 * Double.pi * Double(k) * Double(d) / Double(n)
            let c = cos(phi), s = sin(phi)
            re[k] = c
            if k == 0 || k == half { im[k] = 0; re[k] = c >= 0 ? 1 : -1 } else {
                im[k] = s
                re[n - k] = c; im[n - k] = -s
            }
        }
        let h = FFT.inverse(real: re, imag: im).real
        var out = [Double](h[0..<taps])
        // Half-Hann fades over the outer eighths: keeps truncation from ringing in the magnitude.
        let fade = max(1, taps / 8)
        for i in 0..<fade {
            let w = 0.5 * (1 - cos(Double.pi * (Double(i) + 0.5) / Double(fade)))
            out[i] *= w
            out[taps - 1 - i] *= w
        }
        // Unity gain where the phase is left alone (well above the curve), so the audible band keeps its level
        // exactly and any truncation error shows up as ripple inside the corrected band only.
        let fRef = min(sampleRate / 4, 4 * frequencies[frequencies.count - 1])
        let w = 2 * Double.pi * fRef / sampleRate
        var gr = 0.0, gi = 0.0
        for (k, v) in out.enumerated() { gr += v * cos(w * Double(k)); gi -= v * sin(w * Double(k)) }
        let gain = hypot(gr, gi)
        if gain > 0.25 { for i in out.indices { out[i] /= gain } }
        return out.map { Float($0) }
    }

    /// Realised response of `taps` at `frequencies`: magnitude (dB) and phase (degrees, wrapped to (−180, 180]) with
    /// the `latencySamples` delay removed, so it compares directly with the requested phase.
    public static func response(taps: [Float], latencySamples: Int, at frequencies: [Double],
                                sampleRate: Double) -> (magnitudeDB: [Double], phaseDeg: [Double]) {
        var mag = [Double](), ph = [Double]()
        mag.reserveCapacity(frequencies.count); ph.reserveCapacity(frequencies.count)
        for f in frequencies {
            let w = 2 * Double.pi * f / sampleRate
            var re = 0.0, im = 0.0
            for (k, h) in taps.enumerated() {
                let a = w * Double(k - latencySamples)
                re += Double(h) * cos(a)
                im -= Double(h) * sin(a)
            }
            mag.append(10 * log10(max(re * re + im * im, 1e-30)))
            ph.append(FrequencyResponse.wrapPhase(atan2(im, re) * 180 / .pi))
        }
        return (mag, ph)
    }
}

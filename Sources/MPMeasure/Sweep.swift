import Foundation

/// Parameters for an exponential (logarithmic) sine sweep, Farina method.
public struct SweepConfig: Sendable, Equatable, Codable {
    /// Start frequency f1 in Hz (> 0).
    public var startFrequency: Double
    /// End frequency f2 in Hz (> f1, <= sampleRate/2).
    public var endFrequency: Double
    /// Requested sweep duration in seconds. The actual duration is adjusted slightly so the
    /// sweep is *synchronised* (Novak): rate L satisfies L·f1 ∈ ℕ, which phase-aligns the
    /// harmonic distortion impulse responses. See `LogSweep.duration`.
    public var duration: Double
    /// Sample rate in Hz.
    public var sampleRate: Double
    /// Peak amplitude of the sweep in dBFS (0 dBFS = full scale sine).
    public var amplitudeDBFS: Double
    /// Raised-cosine fade-in length at the start of the sweep, seconds.
    public var fadeIn: Double
    /// Raised-cosine fade-out length at the end of the sweep, seconds.
    public var fadeOut: Double
    /// Silence before the first sweep, seconds. Also used as the noise-floor window.
    public var leadingSilence: Double
    /// Silence after the last sweep, seconds (must cover latency + room decay).
    public var trailingSilence: Double
    /// Number of sweeps played back to back (>= 1). Repeats are synchronously averaged.
    public var repeats: Int
    /// Silence between repeats, seconds (must cover latency + room decay).
    public var interSweepGap: Double

    /// Creates a sweep configuration. Defaults: 20 Hz–20 kHz, 5 s, 48 kHz, −12 dBFS,
    /// 50 ms fade-in, 10 ms fade-out, 0.5 s lead, 1 s tail, 1 repeat, 1 s gap.
    public init(startFrequency: Double = 20, endFrequency: Double = 20_000, duration: Double = 5,
                sampleRate: Double = 48_000, amplitudeDBFS: Double = -12,
                fadeIn: Double = 0.05, fadeOut: Double = 0.01,
                leadingSilence: Double = 0.5, trailingSilence: Double = 1.0,
                repeats: Int = 1, interSweepGap: Double = 1.0) {
        self.startFrequency = startFrequency
        self.endFrequency = endFrequency
        self.duration = duration
        self.sampleRate = sampleRate
        self.amplitudeDBFS = amplitudeDBFS
        self.fadeIn = fadeIn
        self.fadeOut = fadeOut
        self.leadingSilence = leadingSilence
        self.trailingSilence = trailingSilence
        self.repeats = repeats
        self.interSweepGap = interSweepGap
    }
}

/// A generated exponential sine sweep: the single-sweep excitation, the full playback buffer
/// (silence + repeats + silence) and the layout needed to analyse the recording.
///
/// x(t) = A · sin(2π f1 L · e^{t/L}),  L = round(f1·T / ln(f2/f1)) / f1.
public struct LogSweep: Sendable {
    /// The configuration this sweep was generated from.
    public let config: SweepConfig
    /// Sweep rate L in seconds (time for the instantaneous frequency to grow by a factor e).
    public let rate: Double
    /// One sweep (with fades, without any silence), linear amplitude.
    public let excitation: [Double]
    /// Leading silence in samples.
    public let leadingSamples: Int
    /// Silence between repeats in samples.
    public let gapSamples: Int
    /// Trailing silence in samples.
    public let trailingSamples: Int
    /// The full buffer to play: leading silence, `repeats` sweeps separated by gaps, trailing silence.
    public let playback: [Float]

    /// Generates the sweep. Preconditions: 0 < f1 < f2 <= fs/2, duration > 0, repeats >= 1.
    public init(config: SweepConfig) {
        let f1 = config.startFrequency, f2 = config.endFrequency, fs = config.sampleRate
        precondition(f1 > 0 && f2 > f1 && f2 <= fs / 2 + 1e-9, "invalid sweep band")
        precondition(config.duration > 0 && config.repeats >= 1, "invalid sweep duration/repeats")
        let lnRatio = log(f2 / f1)
        let k = max(1, (f1 * config.duration / lnRatio).rounded())
        let L = k / f1
        let ns = Int((L * lnRatio * fs).rounded())
        let amp = pow(10, config.amplitudeDBFS / 20)
        var x = [Double](repeating: 0, count: ns)
        for n in 0..<ns {
            x[n] = amp * sin(2 * Double.pi * f1 * L * (exp(Double(n) / (fs * L)) - 1))
        }
        let fi = min(ns / 2, Int(config.fadeIn * fs)), fo = min(ns / 2, Int(config.fadeOut * fs))
        if fi > 0 { for n in 0..<fi { x[n] *= DSP.hannRise(Double(n) / Double(fi)) } }
        if fo > 0 { for n in 0..<fo { x[ns - 1 - n] *= DSP.hannRise(Double(n) / Double(fo)) } }

        self.config = config
        self.rate = L
        self.excitation = x
        self.leadingSamples = Int((config.leadingSilence * fs).rounded())
        self.gapSamples = Int((config.interSweepGap * fs).rounded())
        self.trailingSamples = Int((config.trailingSilence * fs).rounded())

        var buf = [Float](repeating: 0, count: leadingSamples)
        buf.reserveCapacity(leadingSamples + config.repeats * (ns + gapSamples) + trailingSamples)
        let xf = x.map { Float($0) }
        for r in 0..<config.repeats {
            if r > 0 { buf.append(contentsOf: [Float](repeating: 0, count: gapSamples)) }
            buf.append(contentsOf: xf)
        }
        buf.append(contentsOf: [Float](repeating: 0, count: trailingSamples))
        self.playback = buf
    }

    /// Convenience initialiser forwarding to `SweepConfig`.
    public init(from f1: Double = 20, to f2: Double = 20_000, duration: Double = 5,
                sampleRate: Double = 48_000, amplitudeDBFS: Double = -12) {
        self.init(config: SweepConfig(startFrequency: f1, endFrequency: f2, duration: duration,
                                      sampleRate: sampleRate, amplitudeDBFS: amplitudeDBFS))
    }

    /// Samples in one sweep.
    public var sweepSamples: Int { excitation.count }
    /// Actual (synchronised) sweep duration in seconds.
    public var duration: Double { Double(excitation.count) / config.sampleRate }
    /// Distance in samples between the starts of consecutive repeats.
    public var periodSamples: Int { excitation.count + gapSamples }
    /// Sample rate in Hz.
    public var sampleRate: Double { config.sampleRate }
    /// Linear peak amplitude.
    public var amplitude: Double { pow(10, config.amplitudeDBFS / 20) }

    /// Offset in samples, relative to the linear impulse response, at which the k-th order
    /// harmonic impulse response appears after deconvolution (negative time): L·ln(k)·fs.
    public func harmonicOffset(order k: Int) -> Double { rate * log(Double(k)) * config.sampleRate }

    /// Farina's time-domain inverse filter: the time-reversed sweep with a −6 dB/octave
    /// amplitude envelope (e^{-t/L}), normalised so that `excitation ⊛ inverseFilter` has unity
    /// gain at the band's geometric centre. The convolution peak lands at index `sweepSamples - 1`.
    ///
    /// The analyser itself uses regularised spectral division (exact in-band), but this filter is
    /// provided for callers who want classic linear-convolution deconvolution.
    public func inverseFilter() -> [Double] {
        let ns = excitation.count, fs = config.sampleRate
        var inv = [Double](repeating: 0, count: ns)
        for n in 0..<ns {
            inv[n] = excitation[ns - 1 - n] * exp(-Double(n) / (fs * rate))
        }
        let fc = sqrt(config.startFrequency * config.endFrequency)
        let dtft = DTFTEvaluator()
        let w = 2 * Double.pi * fc / fs
        let a = dtft.evaluate(excitation, ref: 0, omega: w)
        let b = dtft.evaluate(inv, ref: 0, omega: w)
        let g = hypot(a.re, a.im) * hypot(b.re, b.im)
        if g > 0 { for n in 0..<ns { inv[n] /= g } }
        return inv
    }
}

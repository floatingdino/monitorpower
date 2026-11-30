import Foundation
import MPCore

// T38: moving-mic measurement — continuous periodic pink noise while the user walks the mic slowly around the
// listening area; the averaged recorded power spectrum divided by the played spectrum is the spatially averaged
// magnitude response. Pure DSP, no audio I/O.
//
// Unlike a sweep this gives MAGNITUDE ONLY: there is no impulse response, no phase, no latency or acoustic delay
// and no distortion estimate. The quality report is the RTA counterpart of T19: a background-noise pre-roll,
// per-band SNR of the averaged spectrum, clipping and level checks.

/// Periodic pseudo-random pink noise: one period of `period` samples repeated forever, whose line spectrum is set
/// exactly (power ∝ 1/f inside `band`, zero outside, random phases), so the played spectrum is known without
/// estimation error. The phases are iterated to lower the crest factor (about 10 dB instead of 12–13 dB), and the
/// peak is scaled to `levelDBFS`, so the noise never exceeds the level the wizard's level check verified.
public struct PeriodicPinkNoise: Sendable, Equatable {
    /// Sample rate, Hz.
    public let sampleRate: Double
    /// Samples per period (a power of two; also the analysis frame length).
    public let period: Int
    /// Excited band, Hz (bins outside it carry no energy: no DC, no infrasound).
    public let band: ClosedRange<Double>
    /// Peak level of the played signal, dBFS.
    public let levelDBFS: Double
    /// One period, peak = `levelDBFS`.
    public let cycle: [Float]
    /// Exact power |C_k|² of each DFT bin k = 0…period/2 of `cycle` (computed from the Float samples played).
    public let linePower: [Double]

    /// Default period for `sampleRate`: the power of two at or above 0.6 s (32768 at 44.1/48 kHz, 1.46 Hz bins).
    public static func defaultPeriod(sampleRate: Double) -> Int { max(4096, FFT.nextPowerOfTwo(Int(0.6 * sampleRate))) }

    /// Default band: 20 Hz to min(22 kHz, 0.95 · Nyquist) — the sweep path's range.
    public static func defaultBand(sampleRate: Double) -> ClosedRange<Double> { 20...min(22_000, sampleRate / 2 * 0.95) }

    /// Builds the noise. Deterministic for equal arguments.
    public init(sampleRate: Double, levelDBFS: Double, band: ClosedRange<Double>? = nil, period: Int? = nil,
                seed: UInt64 = 0x00C0_FFEE) {
        precondition(sampleRate > 0 && levelDBFS.isFinite && levelDBFS <= 0, "invalid noise parameters")
        let n = period ?? Self.defaultPeriod(sampleRate: sampleRate)
        precondition(n >= 256 && n & (n - 1) == 0, "period must be a power of two ≥ 256")
        let b = band ?? Self.defaultBand(sampleRate: sampleRate)
        self.sampleRate = sampleRate
        self.period = n
        self.band = b
        self.levelDBFS = levelDBFS
        let df = sampleRate / Double(n)
        // Target magnitudes: pink (power ∝ 1/f) in band.
        var amp = [Double](repeating: 0, count: n / 2 + 1)
        for k in 1..<(n / 2) {
            let f = Double(k) * df
            if b.contains(f) { amp[k] = 1 / f.squareRoot() }
        }
        var rng = SplitMix(seed)
        var re = [Double](repeating: 0, count: n), im = [Double](repeating: 0, count: n)
        func setSpectrum(phase: (Int) -> Double) {
            for k in 0...(n / 2) {
                let p = phase(k)
                re[k] = amp[k] * cos(p); im[k] = amp[k] * sin(p)
                if k > 0 && k < n / 2 { re[n - k] = re[k]; im[n - k] = -im[k] }
            }
            im[0] = 0; im[n / 2] = 0
        }
        var phases = (0...(n / 2)).map { _ in 2 * Double.pi * rng.uniform() }
        setSpectrum { phases[$0] }
        var x = FFT.inverse(real: re, imag: im).real
        // Crest-factor reduction: clip in time, restore the exact magnitudes in frequency (keeping the new phases).
        for _ in 0..<12 {
            let rms = (x.reduce(0) { $0 + $1 * $1 } / Double(n)).squareRoot()
            let limit = 2.6 * rms
            let clipped = x.map { min(limit, max(-limit, $0)) }
            let spec = FFT.forward(real: clipped)
            phases = (0...(n / 2)).map { atan2(spec.imag[$0], spec.real[$0]) }
            setSpectrum { phases[$0] }
            x = FFT.inverse(real: re, imag: im).real
        }
        let peak = x.reduce(0) { max($0, abs($1)) }
        let g = peak > 0 ? pow(10, levelDBFS / 20) / peak : 0
        var c = x.map { Float($0 * g) }
        // Float rounding can nudge the peak a hair above the level: never exceed it.
        let ceiling = Float(pow(10, levelDBFS / 20))
        for i in c.indices where abs(c[i]) > ceiling { c[i] = c[i] < 0 ? -ceiling : ceiling }
        cycle = c
        let s = FFT.forward(real: c.map(Double.init))
        linePower = (0...(n / 2)).map { s.real[$0] * s.real[$0] + s.imag[$0] * s.imag[$0] }
    }

    /// `count` samples of the endless periodic signal starting at sample `offset` (so consecutive capture segments
    /// can continue where the previous one stopped).
    public func samples(count: Int, startingAt offset: Int = 0) -> [Float] {
        guard count > 0 else { return [] }
        var out = [Float](repeating: 0, count: count)
        let o = ((offset % period) + period) % period
        for i in 0..<count { out[i] = cycle[(o + i) % period] }
        return out
    }

    /// RMS level, dBFS sine-referenced (a full-scale sine reads 0 dBFS).
    public var rmsDBFS: Double {
        let ms = cycle.reduce(0.0) { $0 + Double($1) * Double($1) } / Double(period)
        return 10 * log10(max(ms * 2, 1e-30))
    }

    /// Peak-to-RMS ratio, dB.
    public var crestFactorDB: Double {
        let ms = cycle.reduce(0.0) { $0 + Double($1) * Double($1) } / Double(period)
        let peak = cycle.reduce(Float(0)) { max($0, abs($1)) }
        return 20 * log10(Double(peak)) - 10 * log10(max(ms, 1e-30))
    }

    /// Frequency spacing of the line spectrum (= analysis resolution), Hz.
    public var binWidth: Double { sampleRate / Double(period) }
}

/// What the recorded spectrum is divided by.
public enum MovingMicReference: String, Sendable, Codable, Equatable {
    /// The recorded loopback channel (removes the interface's own response and any output gain change), used when
    /// every capture segment has one.
    case loopback
    /// The generated noise's exact line spectrum.
    case generated
}

/// Moving-mic analysis settings.
public struct MovingMicConfig: Sendable, Equatable {
    /// Start of every capture segment skipped before analysis (interface latency + the room building up), seconds.
    public var settleSeconds: Double
    /// Width of the band each output point averages over, octaves (1/12 by default; at least `minBinsPerBand` bins).
    public var bandwidthOctaves: Double
    /// Fewest DFT bins per output point (widens the band at low frequencies; with 1.46 Hz bins, 3 bins are 1/12
    /// octave at 75 Hz and 1/6 octave at 37 Hz).
    public var minBinsPerBand: Int
    /// Output grid resolution (the sweep path's 48 points per octave).
    public var pointsPerOctave: Int
    /// A band whose averaged-spectrum SNR is below this is unreliable (excluded from `usableRange`), dB. An RTA
    /// average has no deconvolution gain: noise adds its power to the reading, so 10 dB SNR is a +0.4 dB error.
    public var snrFailDB: Double
    /// Bands below this SNR are marginal (warn), dB (+0.04 dB error at 20 dB).
    public var snrWarnDB: Double
    /// Fewer analysis frames than this can't produce a result.
    public var minimumFrames: Int
    /// Clip / level / low-band thresholds (shared with the sweep path).
    public var thresholds: QualityThresholds

    /// Defaults: 0.2 s settle, 1/12 octave, ≥ 3 bins, 48 points/octave, SNR fail 10 dB / warn 20 dB, ≥ 2 frames.
    public init(settleSeconds: Double = 0.2, bandwidthOctaves: Double = 1.0 / 12, minBinsPerBand: Int = 3,
                pointsPerOctave: Int = 48, snrFailDB: Double = 10, snrWarnDB: Double = 20, minimumFrames: Int = 2,
                thresholds: QualityThresholds = QualityThresholds()) {
        self.settleSeconds = settleSeconds
        self.bandwidthOctaves = bandwidthOctaves
        self.minBinsPerBand = minBinsPerBand
        self.pointsPerOctave = pointsPerOctave
        self.snrFailDB = snrFailDB
        self.snrWarnDB = snrWarnDB
        self.minimumFrames = minimumFrames
        self.thresholds = thresholds
    }
}

/// Why a moving-mic result couldn't be produced.
public enum MovingMicError: Error, Equatable, Sendable {
    /// Not enough steady-state signal was captured (segments shorter than settle + one period, or stopped early).
    case notEnoughSignal(frames: Int, required: Int)
    /// The recorded spectrum has no energy in the excited band.
    case noSignal
}

/// A moving-mic (RTA-average) measurement.
///
/// **Magnitude only.** There is no impulse response, no phase (`response.phaseDeg` is nil), no latency or acoustic
/// delay and no harmonic distortion: a power-spectrum average can't measure them. Use a sweep for those.
public struct MovingMicResult: Sendable, Equatable {
    /// Spatially averaged magnitude response, dB re the reference (system gain: 0 dB = the mic records what was
    /// played), on a log grid. `phaseDeg` is always nil. Mic calibration is applied by the caller, as for sweeps.
    public var response: FrequencyResponse
    /// Quality checks: clipping, level, background noise, per-band SNR of the averaged spectrum, usable range.
    /// `irPeakToNoiseDB` and `recommendation` are always nil (no IR; a longer capture doesn't raise an RTA's SNR).
    public var quality: QualityReport
    /// What the spectrum was divided by.
    public var reference: MovingMicReference
    /// Number of averaged analysis frames (each one noise period long).
    public var frameCount: Int
    /// Steady-state signal analysed, seconds (frames overlap by half, so this is less than frames × period).
    public var analysedSeconds: Double
    /// DFT bin spacing, Hz.
    public var frequencyResolutionHz: Double
    /// Averaged-spectrum SNR on `response`'s grid (unsmoothed), dB; nil without a background-noise pre-roll.
    public var snr: FrequencyResponse?

    /// Moving-mic results never carry an impulse response, phase or delay.
    public static let providesImpulseResponse = false
}

/// Accumulates a moving-mic capture: a background-noise pre-roll and any number of noise segments (one per
/// play+record call; each segment's first `settleSeconds` are skipped), then estimates the response.
///
/// Estimator. Frames are exactly one noise period long (rectangular window, hop = period/2, mean removed — the
/// noise itself has zero mean). In steady state a recorded frame of a periodic signal is one full period, so its DFT
/// is the exact line spectrum H_k·C_k with no leakage. For each output frequency f the estimate is
///
///     |H(f)|² = Σ_{k∈B(f)} Σ_frames |Y_k|²  /  Σ_{k∈B(f)} Σ_frames |R_k|²
///
/// with Y the microphone, R the loopback channel (or frames × |C_k|² for the generated noise) and B(f) the bins
/// within ±½ `bandwidthOctaves` of f (at least `minBinsPerBand`). As the mic moves the frames sample different
/// positions, so the sum is the power (spatial) average. The SNR at f is (P_Y − P_N) / P_N with P_N the same sum
/// over the pre-roll's frames.
public struct MovingMicAverager: Sendable {
    public let noise: PeriodicPinkNoise
    public let config: MovingMicConfig

    private var syy: [Double]
    private var sll: [Double]
    private var snn: [Double]
    public private(set) var frameCount = 0
    private var loopbackFrames = 0
    private var noiseFrames = 0
    private var noiseSamples: [Double] = []
    private var clipped = 0
    private var peak: Float = 0
    private var signalSumSq = 0.0
    private var signalCount = 0

    public init(noise: PeriodicPinkNoise, config: MovingMicConfig = MovingMicConfig()) {
        self.noise = noise
        self.config = config
        let bins = noise.period / 2 + 1
        syy = [Double](repeating: 0, count: bins)
        sll = syy
        snn = syy
    }

    /// Samples skipped at the start of each segment.
    public var settleSamples: Int { max(0, Int((config.settleSeconds * noise.sampleRate).rounded())) }

    /// Shortest segment that yields `frames` analysis frames, seconds.
    public func segmentSeconds(frames: Int) -> Double {
        Double(settleSamples + noise.period + max(frames - 1, 0) * noise.period / 2) / noise.sampleRate
    }

    /// Steady-state signal analysed so far, seconds.
    public var analysedSeconds: Double {
        frameCount == 0 ? 0 : Double(noise.period + (frameCount - 1) * noise.period / 2) / noise.sampleRate
    }

    /// True when every segment so far carried a loopback channel.
    public var hasLoopbackReference: Bool { frameCount > 0 && loopbackFrames == frameCount }

    /// Background noise only (nothing playing): the pre-roll. The first 50 ms (interface start-up) are skipped.
    public mutating func addBackground(_ mic: [Float]) {
        let skip = min(mic.count, Int(0.05 * noise.sampleRate))
        let x = mic[skip...].map(Double.init)
        noiseSamples += x
        noiseFrames += accumulate(x[...], into: &snn)
    }

    /// One capture segment of the noise: the microphone and, optionally, the loopback channel (same length, index 0
    /// aligned). The first `settleSeconds` are skipped; clipping and level are checked over the whole segment.
    public mutating func addSegment(mic: [Float], loopback: [Float]? = nil) {
        for v in mic {
            let a = abs(v)
            if a > peak { peak = a }
            if Double(a) >= config.thresholds.clipLevel { clipped += 1 }
        }
        if let l = loopback { for v in l where Double(abs(v)) >= config.thresholds.clipLevel { clipped += 1 } }
        let start = min(settleSamples, mic.count)
        let m = mic[start...].map(Double.init)
        for v in m { signalSumSq += v * v }
        signalCount += m.count
        let n = accumulate(m[...], into: &syy)
        if let l = loopback, l.count >= mic.count {
            let lb = l[start..<mic.count].map(Double.init)
            _ = accumulate(lb[...], into: &sll)
            loopbackFrames += n
        }
        frameCount += n
    }

    /// Adds the power spectra of every full frame of `x` (hop = period/2) to `acc`; returns the frame count.
    private func accumulate(_ x: ArraySlice<Double>, into acc: inout [Double]) -> Int {
        let n = noise.period
        var start = x.startIndex, frames = 0
        while start + n <= x.endIndex {
            var frame = Array(x[start..<start + n])
            let mean = frame.reduce(0, +) / Double(n)
            for i in 0..<n { frame[i] -= mean }
            let s = FFT.forward(real: frame)
            for k in 0...(n / 2) { acc[k] += s.real[k] * s.real[k] + s.imag[k] * s.imag[k] }
            frames += 1
            start += n / 2
        }
        return frames
    }

    /// Output frequencies and the bin range each averages over.
    private var grid: [(f: Double, k0: Int, k1: Int)] {
        let df = noise.binWidth, half = noise.period / 2
        let lo = max(noise.band.lowerBound, df * 2), hi = noise.band.upperBound
        return DSP.logGrid(from: lo, to: hi, pointsPerOctave: config.pointsPerOctave).map { f in
            let r = pow(2, config.bandwidthOctaves / 2)
            var k0 = Int((f / r / df).rounded(.up)), k1 = Int((f * r / df).rounded(.down))
            let minBins = max(1, config.minBinsPerBand)
            if k1 - k0 + 1 < minBins {
                let c = Int((f / df).rounded())
                k0 = c - (minBins - 1) / 2; k1 = k0 + minBins - 1
            }
            return (f, max(1, k0), min(half - 1, k1))
        }
    }

    /// Reference power for bins k0…k1 (summed over the frames).
    private func referencePower(_ k0: Int, _ k1: Int, loopback: Bool) -> Double {
        var s = 0.0
        if loopback { for k in k0...k1 { s += sll[k] } } else { for k in k0...k1 { s += noise.linePower[k] }; s *= Double(frameCount) }
        return s
    }

    /// The running estimate (uncalibrated, magnitude only), nil before the first frame — what a live display shows.
    public func currentResponse() -> FrequencyResponse? {
        guard frameCount > 0 else { return nil }
        let useLoop = hasLoopbackReference
        var fs: [Double] = [], mags: [Double] = []
        for g in grid where g.k1 >= g.k0 {
            let ref = referencePower(g.k0, g.k1, loopback: useLoop)
            guard ref > 0 else { continue }
            var y = 0.0
            for k in g.k0...g.k1 { y += syy[k] }
            fs.append(g.f); mags.append(DSP.dB10(max(y, 1e-300) / ref))
        }
        return fs.count >= 2 ? FrequencyResponse(frequencies: fs, magnitudeDB: mags) : nil
    }

    /// The final estimate with its quality report.
    public func result() throws -> MovingMicResult {
        guard frameCount >= max(1, config.minimumFrames) else {
            throw MovingMicError.notEnoughSignal(frames: frameCount, required: max(1, config.minimumFrames))
        }
        let useLoop = hasLoopbackReference
        let n = Double(noise.period)
        let hasNoise = noiseFrames > 0
        var fs: [Double] = [], mags: [Double] = [], snrs: [Double] = []
        var total = 0.0
        for g in grid where g.k1 >= g.k0 {
            let ref = referencePower(g.k0, g.k1, loopback: useLoop)
            guard ref > 0 else { continue }
            var y = 0.0, nn = 0.0
            for k in g.k0...g.k1 { y += syy[k]; nn += snn[k] }
            total += y
            fs.append(g.f); mags.append(DSP.dB10(max(y, 1e-300) / ref))
            if hasNoise { snrs.append(Self.snrDB(signal: y / Double(frameCount), noise: nn / Double(noiseFrames))) }
        }
        guard fs.count >= 2, total > 0 else { throw MovingMicError.noSignal }
        let response = FrequencyResponse(frequencies: fs, magnitudeDB: mags)
        let snr = hasNoise ? FrequencyResponse(frequencies: fs, magnitudeDB: snrs) : nil
        let t = config.thresholds
        let nyquist = noise.sampleRate / 2

        // Band powers (variance) from frame power sums: a rectangular L-point frame gives E|N_k|² = L·S_k, and the
        // variance in a band is (2/L)·ΣS_k = 2·Σ E|N_k|² / L².
        func bandVariance(_ acc: [Double], frames: Int, _ lo: Double, _ hi: Double) -> Double {
            let df = noise.binWidth
            let k0 = max(1, Int((lo / df).rounded(.up))), k1 = min(noise.period / 2 - 1, Int((hi / df).rounded(.down)))
            guard k1 >= k0, frames > 0 else { return 0 }
            var s = 0.0
            for k in k0...k1 { s += acc[k] }
            return 2 * s / Double(frames) / (n * n)
        }
        func bandSNR(_ lo: Double, _ hi: Double) -> Double {
            Self.snrDB(signal: bandVariance(syy, frames: frameCount, lo, hi), noise: bandVariance(snn, frames: noiseFrames, lo, hi))
        }

        var issues: [QualityIssue] = []
        let peakDB = DSP.dB20(Double(peak))
        if clipped > 0 {
            issues.append(.init(severity: .fail, code: .clipping,
                                message: "The recording clipped (\(clipped) samples at full scale). Lower the level or the input gain and measure again."))
        } else if peakDB > t.nearClipDBFS {
            issues.append(.init(severity: .warn, code: .nearClipping,
                                message: String(format: "Input peak %.1f dBFS is close to clipping; lower the input gain a little.", peakDB)))
        }
        if peakDB < t.lowLevelFailDBFS {
            issues.append(.init(severity: .fail, code: .lowLevel,
                                message: String(format: "Input peak %.1f dBFS: almost nothing reached the microphone. Check the mic, its channel and that the speaker played.", peakDB)))
        } else if peakDB < t.lowLevelWarnDBFS {
            issues.append(.init(severity: .warn, code: .lowLevel,
                                message: String(format: "Input peak %.1f dBFS is low; raise the level or the mic gain if you can.", peakDB)))
        }

        var bands: [BandSNR] = []
        var unreliable: [Double] = [], marginal: [Double] = []
        var usable: ClosedRange<Double>?
        var effective: FrequencyResponse?
        var noiseFloor: Double?, rawNoise: Double?, dc: Double?, lowFraction: Double?, n90: Double?
        var hum: MainsHum?, tonal: TonalNoise?
        let lo = fs.first!, hi = fs.last!
        if let snr {
            for o in QualityAnalysis.octaveBands(in: lo, hi, nyquist: nyquist) {
                let s = QualityAnalysis.clampSNR(bandSNR(max(o.lo, lo), min(o.hi, hi)))
                let nv = bandVariance(snn, frames: noiseFrames, max(o.lo, lo), min(o.hi, hi))
                bands.append(BandSNR(centerFrequency: o.center, snrDB: s, effectiveSNRDB: s,
                                     noiseDBFS: nv > 0 ? QualityAnalysis.rmsDBFS(nv.squareRoot()) : nil,
                                     sweepScaleForTarget: max(1, pow(10, (config.snrWarnDB - s) / 10))))
                if s < config.snrFailDB { unreliable.append(o.center) } else if s < config.snrWarnDB { marginal.append(o.center) }
            }
            let smoothed = snr.count > 2 ? snr.smoothed(.fractionalOctave(3)) : snr
            effective = smoothed
            usable = Self.longestRun(smoothed, atLeast: config.snrFailDB)
            let v = bandVariance(snn, frames: noiseFrames, lo, hi)
            noiseFloor = max(-200, QualityAnalysis.rmsDBFS(v.squareRoot()))
            let count = Double(noiseSamples.count)
            if count > 0 {
                let mean = noiseSamples.reduce(0, +) / count
                dc = mean
                rawNoise = QualityAnalysis.rmsDBFS((noiseSamples.reduce(0) { $0 + $1 * $1 } / count).squareRoot())
            }
            if let est = NoiseEstimate.estimate(segments: [noiseSamples[...]], sampleRate: noise.sampleRate,
                                                leadSeconds: count / noise.sampleRate, trailSeconds: 0) {
                (tonal, hum) = est.analyzeTones(prominenceDB: t.humProminenceDB, bandLow: lo, bandHigh: hi)
                let inBand = est.variance(from: lo, to: hi)
                if inBand > 0 { lowFraction = est.variance(from: lo, to: min(hi, t.lowBandLimitHz)) / inBand }
                n90 = est.cumulativeFrequency(fraction: 0.9, from: lo, to: hi)
            }
            let fmt = { (b: [Double]) in b.map(QualityAnalysis.fmtHz).joined(separator: ", ") }
            let high = unreliable.filter { $0 >= t.lowBandLimitHz }
            if !high.isEmpty {
                issues.append(.init(severity: .fail, code: .lowSNR,
                                    message: "Background noise is within \(Int(config.snrFailDB)) dB of the noise signal around \(fmt(high)). A longer capture doesn't help an average like this: raise the level or make the room quieter."))
            } else if !unreliable.isEmpty {
                issues.append(.init(severity: .warn, code: .lowSNR,
                                    message: "The bass around \(fmt(unreliable)) is too noisy to trust (less than \(Int(config.snrFailDB)) dB above the background); the correction leaves it alone."))
            }
            if !marginal.isEmpty {
                issues.append(.init(severity: .warn, code: .lowSNR,
                                    message: "Marginal signal-to-noise around \(fmt(marginal)) (\(Int(config.snrFailDB))–\(Int(config.snrWarnDB)) dB): readings there may be up to 0.4 dB high."))
            }
            if let h = hum {
                issues.append(.init(severity: .pass, code: .mainsHum,
                                    message: String(format: "Mains hum at %g Hz in the background noise.", h.fundamental)))
            } else if let tn = tonal, let f0 = tn.seriesFundamental {
                issues.append(.init(severity: .pass, code: .tonalNoise,
                                    message: String(format: "A steady tone at %.1f Hz and its harmonics is in the background (fan, pump or air conditioning?).", f0)))
            }
        } else {
            usable = lo...hi
            issues.append(.init(severity: .warn, code: .noNoiseEstimate,
                                message: "No background-noise pre-roll was recorded, so the signal-to-noise ratio is unknown."))
        }
        issues.sort { $0.severity > $1.severity }
        let verdict = issues.map(\.severity).max() ?? .pass
        let rms = signalCount > 0 ? QualityAnalysis.rmsDBFS((signalSumSq / Double(signalCount)).squareRoot()) : -200
        let quality = QualityReport(verdict: verdict, issues: issues, clippedSampleCount: clipped, peakDBFS: peakDB,
                                    rmsDBFS: rms, noiseFloorDBFS: noiseFloor, bandSNR: bands, irPeakToNoiseDB: nil,
                                    rawNoiseFloorDBFS: rawNoise, dcOffset: dc, outOfBandNoiseDBFS: nil,
                                    noiseSampleSeconds: Double(noiseSamples.count) / noise.sampleRate,
                                    lowFrequencyNoiseFraction: lowFraction, noise90PercentFrequency: n90,
                                    mainsHum: hum, tonalNoise: tonal, effectiveSNR: effective, usableRange: usable,
                                    unreliableBands: unreliable, marginalBands: marginal, recommendation: nil)
        return MovingMicResult(response: response, quality: quality, reference: useLoop ? .loopback : .generated,
                               frameCount: frameCount, analysedSeconds: analysedSeconds,
                               frequencyResolutionHz: noise.binWidth, snr: snr)
    }

    /// SNR in dB of a reading `signal` (signal + noise power) against `noise` power, clamped like `BandSNR`.
    static func snrDB(signal: Double, noise: Double) -> Double {
        guard noise > 0 else { return BandSNR.ceilingDB }
        let s = signal - noise
        guard s > 0 else { return BandSNR.floorDB }
        return QualityAnalysis.clampSNR(DSP.dB10(s / noise))
    }

    /// Longest contiguous frequency range of `r` whose values reach `threshold`.
    static func longestRun(_ r: FrequencyResponse, atLeast threshold: Double) -> ClosedRange<Double>? {
        var best: (Int, Int)?, start: Int?
        for i in 0...r.count {
            let ok = i < r.count && r.magnitudeDB[i] >= threshold
            if ok, start == nil { start = i }
            if !ok, let s = start {
                if best == nil || i - 1 - s > best!.1 - best!.0 { best = (s, i - 1) }
                start = nil
            }
        }
        guard let b = best, b.1 > b.0 else { return nil }
        return r.frequencies[b.0]...r.frequencies[b.1]
    }
}

/// One-shot analysis of a single continuous capture (as `mpcal measure --method moving-mic` records it).
public enum MovingMicAnalysis {
    /// Analyses a recording of `[silence(preRollSamples) + noise]`: samples before `preRollSamples` are the
    /// background noise, the rest one noise segment (its settle time skipped). `loopback` (same layout) is the
    /// reference when given.
    public static func analyze(recording mic: [Float], loopback: [Float]? = nil, preRollSamples: Int,
                               noise: PeriodicPinkNoise, config: MovingMicConfig = MovingMicConfig()) throws -> MovingMicResult {
        guard !mic.isEmpty else { throw MeasurementError.emptyInput }
        var a = MovingMicAverager(noise: noise, config: config)
        let split = min(max(preRollSamples, 0), mic.count)
        if split > 0 { a.addBackground(Array(mic[..<split])) }
        a.addSegment(mic: Array(mic[split...]), loopback: loopback.map { Array($0[min(split, $0.count)...]) })
        return try a.result()
    }
}

/// Small deterministic RNG (SplitMix64).
private struct SplitMix {
    var state: UInt64
    init(_ seed: UInt64) { state = seed }
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
    mutating func uniform() -> Double { Double(next() >> 11) / Double(1 << 53) }
}

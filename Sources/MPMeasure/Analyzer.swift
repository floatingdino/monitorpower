import Foundation
import MPCore

/// Settings for `MeasurementAnalyzer.analyze`.
public struct AnalysisConfig: Sendable, Equatable {
    /// IR windowing used for the frequency response (default: `.gate(FixedGate())`, the
    /// recommended room gate — 125 ms half-Hann left, 500 ms Tukey(0.5) right; see `FixedGate.init`).
    public var windowing: IRWindowing
    /// Log-grid resolution of the output response.
    public var pointsPerOctave: Int
    /// Lower edge of the output grid (default: sweep start frequency).
    public var minFrequency: Double?
    /// Upper edge of the output grid (default: sweep end frequency).
    public var maxFrequency: Double?
    /// Absolute level handling for the magnitude.
    public var level: LevelCalibration
    /// Phase reference for the output response.
    public var phaseReference: PhaseReference
    /// Deconvolution regularisation.
    public var deconvolution: DeconvolutionConfig
    /// Maximum pre-peak span kept in the extracted IR, seconds (further clamped to half the gap
    /// to the 2nd-harmonic IR so distortion never leaks into the linear IR).
    public var maxPreRoll: Double
    /// Maximum post-peak span kept in the extracted IR, seconds.
    public var maxIRLength: Double
    /// Highest harmonic order separated for distortion analysis (< 2 disables).
    public var maxHarmonicOrder: Int
    /// Verdict thresholds.
    public var thresholds: QualityThresholds

    /// Creates a configuration with sensible room-measurement defaults.
    public init(windowing: IRWindowing = .gate(FixedGate()), pointsPerOctave: Int = 48,
                minFrequency: Double? = nil, maxFrequency: Double? = nil,
                level: LevelCalibration = LevelCalibration(), phaseReference: PhaseReference = .reference,
                deconvolution: DeconvolutionConfig = DeconvolutionConfig(),
                maxPreRoll: Double = 0.25, maxIRLength: Double = 1.0, maxHarmonicOrder: Int = 5,
                thresholds: QualityThresholds = QualityThresholds()) {
        self.windowing = windowing
        self.pointsPerOctave = pointsPerOctave
        self.minFrequency = minFrequency
        self.maxFrequency = maxFrequency
        self.level = level
        self.phaseReference = phaseReference
        self.deconvolution = deconvolution
        self.maxPreRoll = maxPreRoll
        self.maxIRLength = maxIRLength
        self.maxHarmonicOrder = maxHarmonicOrder
        self.thresholds = thresholds
    }
}

/// A separated harmonic distortion product.
public struct HarmonicResponse: Sendable, Equatable {
    /// Harmonic order k (2 = second harmonic).
    public var order: Int
    /// The k-th harmonic IR as cut from the deconvolved buffer (already windowed).
    public var impulseResponse: ImpulseResponse
    /// Level of the k-th harmonic relative to the fundamental, dB, indexed by the *excitation*
    /// frequency f (the harmonic itself is at k·f). Only frequencies with k·f inside the sweep band.
    ///
    /// Points flagged in `noiseLimited` are dominated by background noise: the value there is an
    /// upper bound, not a distortion measurement. Use `reliableRelativeLevel` to get only the
    /// trustworthy points.
    public var relativeLevel: FrequencyResponse
    /// Per point of `relativeLevel`: true where the harmonic is less than
    /// `QualityThresholds.harmonicMinSNRDB` above the noise expected in its IR segment (since T20).
    /// All false when no noise estimate was possible (no silence in the recording).
    public var noiseLimited: [Bool] = []
    /// Expected noise level in the harmonic's IR segment relative to the fundamental, dB, on the
    /// same frequencies as `relativeLevel` — the detection floor. nil without a noise estimate.
    public var noiseFloor: FrequencyResponse? = nil

    /// `relativeLevel` restricted to the points that are not noise-limited.
    public var reliableRelativeLevel: FrequencyResponse {
        guard noiseLimited.count == relativeLevel.count, noiseLimited.contains(true) else { return relativeLevel }
        let keep = relativeLevel.frequencies.indices.filter { !noiseLimited[$0] }
        return FrequencyResponse(frequencies: keep.map { relativeLevel.frequencies[$0] },
                                 magnitudeDB: keep.map { relativeLevel.magnitudeDB[$0] })
    }

    /// Relative level (dB) at the grid point nearest `frequency`; nil outside the range or where
    /// that point is noise-limited.
    public func level(at frequency: Double) -> Double? {
        guard let i = MeasurementResult.nearestIndex(relativeLevel.frequencies, frequency) else { return nil }
        if i < noiseLimited.count, noiseLimited[i] { return nil }
        return relativeLevel.magnitudeDB[i]
    }
}

/// Timing of the measurement channel against a loopback timing reference (an input channel that
/// records the output signal electrically, e.g. a cable from output 1 to input 1).
///
/// Device latency reports are often wrong (243 vs 176 samples on the user's interface), so the
/// absolute IR peak position includes unknown converter/driver delay. The reference channel goes
/// through the same playback and capture paths minus the acoustic path, so the difference is the
/// true acoustic delay (speaker → mic).
public struct TimingReferenceResult: Sendable, Equatable, Codable {
    /// Arrival of the reference (its IR peak, sub-sample) relative to playback start, samples.
    public var latencySamples: Double
    /// `latencySamples` in seconds.
    public var latencySeconds: Double
    /// Measurement arrival − reference arrival, samples (sub-sample). Positive when the
    /// measurement arrives later (the usual case: acoustic path).
    public var acousticDelaySamples: Double
    /// `acousticDelaySamples` in seconds.
    public var acousticDelaySeconds: Double
    /// Reference IR peak relative to its deconvolved noise tail, dB (nil if no tail).
    public var peakToNoiseDB: Double?

    /// Memberwise initialiser.
    public init(latencySamples: Double, latencySeconds: Double, acousticDelaySamples: Double,
                acousticDelaySeconds: Double, peakToNoiseDB: Double?) {
        self.latencySamples = latencySamples
        self.latencySeconds = latencySeconds
        self.acousticDelaySamples = acousticDelaySamples
        self.acousticDelaySeconds = acousticDelaySeconds
        self.peakToNoiseDB = peakToNoiseDB
    }

    /// Acoustic path length for `speedOfSound` (m/s; 343 ≈ 20 °C air), metres.
    public func distanceMeters(speedOfSound: Double = 343) -> Double { acousticDelaySeconds * speedOfSound }
}

/// Everything produced by analysing one recorded sweep.
public struct MeasurementResult: Sendable, Equatable {
    /// The linear IR (repeats averaged), `referenceIndex` at the main peak, unwindowed.
    public var impulseResponse: ImpulseResponse
    /// Windowed frequency response on the configured log grid, level-calibrated.
    public var response: FrequencyResponse
    /// Playback→capture latency (main IR peak) in samples.
    public var latencySamples: Int
    /// Sub-sample latency estimate.
    public var fractionalLatencySamples: Double
    /// Latency in seconds.
    public var latencySeconds: Double
    /// Separated harmonic distortion products (orders 2…maxHarmonicOrder that fit in band).
    public var harmonics: [HarmonicResponse]
    /// Total harmonic distortion relative to the fundamental (dB), indexed by excitation
    /// frequency (only where at least the 2nd harmonic is in band). nil if disabled.
    ///
    /// Since T20 only harmonics that clear the noise (`HarmonicResponse.noiseLimited` false) are
    /// summed, and frequencies where *no* harmonic clears it are left out (listed in
    /// `thdNoiseLimitedFrequencies`) rather than reporting the noise as distortion.
    public var thd: FrequencyResponse?
    /// Quality checks and verdict.
    public var quality: QualityReport
    /// The level offset (dB) that was added to `response` magnitudes.
    public var levelOffsetDB: Double
    /// Excitation frequencies (grid points) where THD could not be separated from the noise.
    public var thdNoiseLimitedFrequencies: [Double] = []
    /// Timing against the loopback reference channel, when one was analysed
    /// (`MeasurementAnalyzer.analyze(recording:timingReference:sweep:config:)`).
    public var timingReference: TimingReferenceResult? = nil

    /// Acoustic delay vs the timing reference, samples (nil without a reference).
    public var acousticDelaySamples: Double? { timingReference?.acousticDelaySamples }

    /// THD in percent at the grid point nearest `frequency`, if available. nil outside the THD
    /// range and where THD is noise-limited (see `thdNoiseLimitedFrequencies`).
    public func thdPercent(at frequency: Double) -> Double? {
        guard let thd else { return nil }
        let all = (thd.frequencies + thdNoiseLimitedFrequencies).sorted()
        guard let j = Self.nearestIndex(all, frequency) else { return nil }
        guard let i = thd.frequencies.firstIndex(of: all[j]) else { return nil }
        return 100 * pow(10, thd.magnitudeDB[i] / 20)
    }

    /// Index of the value in `fs` (ascending) nearest `frequency` in log terms, nil when
    /// `frequency` lies more than 1 % outside the range.
    static func nearestIndex(_ fs: [Double], _ frequency: Double) -> Int? {
        guard let lo = fs.first, let hi = fs.last, frequency > 0,
              frequency >= lo * 0.99, frequency <= hi * 1.01 else { return nil }
        return fs.indices.min { abs(log(fs[$0] / frequency)) < abs(log(fs[$1] / frequency)) }
    }
}

/// High-level entry point: recorded sweep in, impulse response + frequency response + quality out.
public enum MeasurementAnalyzer {
    /// Synchronous average + deconvolution + main peak of one recorded channel.
    struct Deconvolved {
        var averaged: [Double]
        var h: [Double]
        var peak: (index: Int, fractional: Double)
        var searchEnd: Int
    }

    static func deconvolve(recording: [Double], sweep: LogSweep, config: AnalysisConfig) throws -> Deconvolved {
        guard !recording.isEmpty else { throw MeasurementError.emptyInput }
        let lead = sweep.leadingSamples, ns = sweep.sweepSamples, reps = sweep.config.repeats
        let required = lead + (reps - 1) * sweep.periodSamples + ns
        guard recording.count >= required else {
            throw MeasurementError.recordingTooShort(required: required, actual: recording.count)
        }
        // Synchronous average of repeats -> [lead silence | one averaged period].
        let averaged: [Double]
        if reps == 1 {
            averaged = recording
        } else {
            let p = sweep.periodSamples
            var acc = [Double](repeating: 0, count: p)
            for r in 0..<reps {
                let s = lead + r * p
                for i in 0..<p where s + i < recording.count { acc[i] += recording[s + i] }
            }
            averaged = Array(recording[0..<lead]) + acc.map { $0 / Double(reps) }
        }
        let f1 = sweep.config.startFrequency, f2 = sweep.config.endFrequency
        let h = Deconvolver.deconvolve(recording: averaged, excitation: sweep.excitation, sampleRate: sweep.sampleRate,
                                       band: f1...f2, config: config.deconvolution)
        let searchEnd = min(averaged.count, h.count)
        let pk = Deconvolver.findPeak(in: h, range: 0..<searchEnd)
        return Deconvolved(averaged: averaged, h: h, peak: (pk.index, pk.fractional), searchEnd: searchEnd)
    }

    /// IR peak-to-noise of a deconvolved buffer, from the tail well after `post` samples.
    static func peakToNoise(_ d: Deconvolved, post: Int, sampleRate fs: Double) -> Double? {
        let tailStart = d.peak.index + post
        guard d.searchEnd - tailStart > Int(0.05 * fs) else { return nil }
        let r = DSP.rms(d.h[tailStart..<d.searchEnd])
        return DSP.dB20(abs(d.h[d.peak.index]) / max(r, 1e-300))
    }

    /// Peak-to-noise of a timing-reference channel: the IR peak vs the RMS of the whole deconvolved
    /// buffer outside [peak − 10 ms, peak + 100 ms] (an electrical loopback's IR is short, and the
    /// peak may sit anywhere if the channel carries no sweep). nil if nothing is left to compare.
    static func referencePeakToNoise(_ d: Deconvolved, sampleRate fs: Double) -> Double? {
        let lo = max(0, d.peak.index - Int(0.01 * fs)), hi = min(d.searchEnd, d.peak.index + Int(0.1 * fs))
        var sum = 0.0, n = 0
        for i in 0..<d.searchEnd where i < lo || i >= hi { sum += d.h[i] * d.h[i]; n += 1 }
        guard n >= Int(0.05 * fs) else { return nil }
        return DSP.dB20(abs(d.h[d.peak.index]) / max((sum / Double(n)).squareRoot(), 1e-300))
    }

    /// Analyses a recording of `sweep.playback`.
    ///
    /// The recording must start at (or before, by a fixed latency) the start of playback and cover
    /// the whole playback buffer; any positive latency up to the gap/trailing silence is found
    /// automatically. Repeats are synchronously averaged before deconvolution.
    /// - Throws: `MeasurementError.recordingTooShort` / `.emptyInput`.
    public static func analyze(recording: [Double], sweep: LogSweep,
                               config: AnalysisConfig = AnalysisConfig()) throws -> MeasurementResult {
        try analyze(recording: recording, reference: nil, sweep: sweep, config: config)
    }

    /// Analyses a recording together with a loopback timing-reference channel captured in the same
    /// pass (same length and time base, e.g. input 1 wired to the driven output).
    ///
    /// The reference is deconvolved like the measurement; its IR peak is the electrical arrival
    /// time. The result's `timingReference` reports the acoustic delay (measurement − reference),
    /// immune to unreported device latency, and the noise window after the sweep is placed using
    /// the later of the two arrivals. With `config.phaseReference == .timingReference` the
    /// response phase is referenced to the reference arrival, so the acoustic delay stays in the
    /// phase and several speakers measured this way share one time base (alignment).
    /// If the reference shows no clear IR (peak-to-noise below
    /// `QualityThresholds.minIRPeakToNoiseDB`) a `.timingReferenceNotFound` warning is added.
    /// - Throws: as `analyze(recording:sweep:config:)`, also for a too-short reference.
    public static func analyze(recording: [Double], timingReference: [Double], sweep: LogSweep,
                               config: AnalysisConfig = AnalysisConfig()) throws -> MeasurementResult {
        try analyze(recording: recording, reference: timingReference, sweep: sweep, config: config)
    }

    /// `Float` convenience overload of `analyze(recording:timingReference:sweep:config:)`.
    public static func analyze(recording: [Float], timingReference: [Float], sweep: LogSweep,
                               config: AnalysisConfig = AnalysisConfig()) throws -> MeasurementResult {
        try analyze(recording: recording.map(Double.init), reference: timingReference.map(Double.init),
                    sweep: sweep, config: config)
    }

    static func analyze(recording: [Double], reference: [Double]?, sweep: LogSweep,
                        config: AnalysisConfig) throws -> MeasurementResult {
        let fs = sweep.sampleRate
        let lead = sweep.leadingSamples, reps = sweep.config.repeats

        // 1–2. Average repeats, deconvolve, find the main peak.
        let main = try deconvolve(recording: recording, sweep: sweep, config: config)
        let h = main.h, peak = main.peak, averaged = main.averaged
        let latency = peak.index - lead

        // 3. Extract linear IR.
        let h2Offset = sweep.harmonicOffset(order: 2)
        let pre = max(1, min(Int(config.maxPreRoll * fs), Int(0.5 * h2Offset)))
        let post = max(1, Int(config.maxIRLength * fs))
        let linear = ImpulseResponse(samples: DSP.circularSlice(h, start: peak.index - pre, count: pre + post),
                                     sampleRate: fs, referenceIndex: pre)
        let irPNR = peakToNoise(main, post: post, sampleRate: fs)

        // Optional timing reference.
        var timing: TimingReferenceResult? = nil
        var referenceLatency: Int? = nil
        if let reference {
            let ref = try deconvolve(recording: reference, sweep: sweep, config: config)
            let refLatency = ref.peak.fractional - Double(lead)
            let delay = peak.fractional - ref.peak.fractional
            referenceLatency = ref.peak.index - lead
            timing = TimingReferenceResult(latencySamples: refLatency, latencySeconds: refLatency / fs,
                                           acousticDelaySamples: delay, acousticDelaySeconds: delay / fs,
                                           peakToNoiseDB: referencePeakToNoise(ref, sampleRate: fs))
        }

        // 4. Frequency response.
        let f1 = sweep.config.startFrequency, f2 = sweep.config.endFrequency
        let fmin = config.minFrequency ?? f1, fmax = min(config.maxFrequency ?? f2, fs / 2)
        let grid = DSP.logGrid(from: fmin, to: fmax, pointsPerOctave: config.pointsPerOctave)
        let offset = config.level.offsetDB(excitationLevelDBFS: sweep.config.amplitudeDBFS)
        let response = ResponseExtractor.frequencyResponse(of: linear, windowing: config.windowing,
                                                           frequencies: grid, phaseReference: config.phaseReference,
                                                           timingReferenceOffsetSamples: timing?.acousticDelaySamples,
                                                           levelOffsetDB: offset)

        // Background noise from the silences (shared by the harmonic gate and the quality report).
        let silence = QualityAnalysis.silenceNoise(raw: recording, sweep: sweep,
                                                   latency: max(latency, referenceLatency ?? latency),
                                                   thresholds: config.thresholds)

        // 5. Harmonics + THD.
        var harmonics: [HarmonicResponse] = []
        var thd: FrequencyResponse? = nil
        var thdNoiseLimited: [Double] = []
        if config.maxHarmonicOrder >= 2 {
            let fundamental = response.magnitudeDB.map { $0 - offset }
            let dtft = DTFTEvaluator()
            var power = [Double](repeating: 0, count: grid.count)
            var anyReliable = [Bool](repeating: false, count: grid.count)
            let noiseGain: DeconvolutionNoiseGain? = silence.noise == nil ? nil
                : DeconvolutionNoiseGain(excitation: sweep.excitation, sampleRate: fs, band: f1...f2,
                                         config: config.deconvolution)
            let minSNR = pow(10, config.thresholds.harmonicMinSNRDB / 10)
            let gateHarmonics = config.thresholds.harmonicMinSNRDB > -100
            let maxK = min(config.maxHarmonicOrder, Int(f2 / f1))
            if maxK >= 2 {
                for k in 2...maxK {
                    let c = Double(peak.index) - sweep.harmonicOffset(order: k)
                    let cPrev = Double(peak.index) - (k == 2 ? 0 : sweep.harmonicOffset(order: k - 1))
                    let cNext = Double(peak.index) - sweep.harmonicOffset(order: k + 1)
                    let left = Int(0.5 * (c - cNext)), right = Int(0.5 * (cPrev - c))
                    guard left > 4, right > 4 else { break }
                    let ci = Int(c.rounded())
                    var seg = DSP.circularSlice(h, start: ci - left, count: left + right)
                    let gate = FixedGate(leftWidth: Double(left) / fs, rightWidth: Double(right) / fs,
                                         leftShape: .tukey(taper: 0.5), rightShape: .tukey(taper: 0.5))
                    var windowEnergy = 0.0
                    for i in 0..<seg.count {
                        let w = gate.weight(offset: Double(i - left), sampleRate: fs)
                        seg[i] *= w; windowEnergy += w * w
                    }
                    let ir = ImpulseResponse(samples: seg, sampleRate: fs, referenceIndex: left)
                    var fs_: [Double] = [], mags: [Double] = [], limited: [Bool] = [], floor: [Double] = []
                    let hiLimit = min(f2, fs / 2)
                    for (i, f) in grid.enumerated() where Double(k) * f <= hiLimit {
                        let z = dtft.evaluate(seg, ref: Double(left), omega: 2 * .pi * Double(k) * f / fs)
                        let p = z.re * z.re + z.im * z.im
                        let rel = DSP.dB10(p) - fundamental[i]
                        fs_.append(f); mags.append(rel)
                        var isLimited = false
                        if let noise = silence.noise, let G = noiseGain {
                            let kf = Double(k) * f
                            let pn = windowEnergy * noise.density(at: kf, halfWidthOctaves: 1.0 / 24)
                                * G.gain(at: kf) / Double(reps)
                            floor.append(DSP.dB10(pn) - fundamental[i])
                            isLimited = gateHarmonics && pn > 0 && (p - pn) < pn * minSNR
                        }
                        limited.append(isLimited)
                        if !isLimited { power[i] += pow(10, rel / 10); anyReliable[i] = true }
                    }
                    guard !fs_.isEmpty else { continue }
                    harmonics.append(HarmonicResponse(order: k, impulseResponse: ir,
                        relativeLevel: FrequencyResponse(frequencies: fs_, magnitudeDB: mags),
                        noiseLimited: limited,
                        noiseFloor: floor.count == fs_.count ? FrequencyResponse(frequencies: fs_, magnitudeDB: floor) : nil))
                }
            }
            if let h2 = harmonics.first(where: { $0.order == 2 }) {
                let n = h2.relativeLevel.count
                let keep = (0..<n).filter { anyReliable[$0] }
                thdNoiseLimited = (0..<n).filter { !anyReliable[$0] }.map { grid[$0] }
                thd = FrequencyResponse(frequencies: keep.map { grid[$0] },
                                        magnitudeDB: keep.map { DSP.dB10(power[$0]) })
            }
        }

        // 6. Quality.
        let gated = GatedResponseInfo(frequencies: grid,
                                      power: response.magnitudeDB.map { pow(10, ($0 - offset) / 10) },
                                      windowEnergy: windowEnergies(windowing: config.windowing, frequencies: grid,
                                                                   preSamples: pre, postSamples: post, sampleRate: fs))
        var quality = QualityAnalysis.evaluate(raw: recording, averaged: averaged, sweep: sweep,
                                               latency: latency, irPeakToNoiseDB: irPNR,
                                               band: (fmin, fmax), gated: gated,
                                               deconvolution: config.deconvolution,
                                               thresholds: config.thresholds, silence: silence)
        if let timing, (timing.peakToNoiseDB ?? -.infinity) < config.thresholds.minIRPeakToNoiseDB {
            let how = timing.peakToNoiseDB.map { String(format: "peak only %.1f dB above noise", $0) } ?? "no noise reference"
            quality.issues.append(QualityIssue(severity: .warn, code: .timingReferenceNotFound,
                message: "Timing reference channel shows no clear impulse response (\(how)); the acoustic delay is unreliable. Check the loopback cable and channel."))
            quality.issues.sort { $0.severity > $1.severity }
            quality.verdict = max(quality.verdict, .warn)
        }

        var result = MeasurementResult(impulseResponse: linear, response: response,
                                       latencySamples: latency,
                                       fractionalLatencySamples: peak.fractional - Double(lead),
                                       latencySeconds: (peak.fractional - Double(lead)) / fs,
                                       harmonics: harmonics, thd: thd, quality: quality, levelOffsetDB: offset)
        result.thdNoiseLimitedFrequencies = thdNoiseLimited
        result.timingReference = timing
        return result
    }

    /// Σw² of the IR window applied at each frequency, restricted to the extracted IR span
    /// [−pre, post) samples around the peak.
    static func windowEnergies(windowing: IRWindowing, frequencies: [Double], preSamples pre: Int,
                               postSamples post: Int, sampleRate fs: Double) -> [Double] {
        func energy(_ g: FixedGate) -> Double {
            let l = min(pre, Int((g.leftWidth * fs).rounded(.up)))
            let r = min(post - 1, Int((g.rightWidth * fs).rounded(.up)))
            guard r >= -l else { return 0 }
            var e = 0.0
            for d in -l...r { let w = g.weight(offset: Double(d), sampleRate: fs); e += w * w }
            return e
        }
        switch windowing {
        case .none: return frequencies.map { _ in Double(pre + post) }
        case .gate(let g): let e = energy(g); return frequencies.map { _ in e }
        case .frequencyDependent(let w):
            var cache: [Double: Double] = [:] // keyed by right width (left follows from it)
            return frequencies.map { f in
                let g = w.gate(at: f)
                if let e = cache[g.rightWidth] { return e }
                let e = energy(g); cache[g.rightWidth] = e; return e
            }
        }
    }

    /// `Float` convenience overload (capture buffers are usually `Float`).
    public static func analyze(recording: [Float], sweep: LogSweep,
                               config: AnalysisConfig = AnalysisConfig()) throws -> MeasurementResult {
        try analyze(recording: recording.map(Double.init), sweep: sweep, config: config)
    }

    /// Averages the responses of several measurements (e.g. mic positions).
    /// - Throws: see `ResponseAverager.average`.
    public static func average(_ results: [MeasurementResult], method: AveragingMethod = .power,
                               alignment: ResponseLevelAlignment = .none) throws -> FrequencyResponse {
        try ResponseAverager.average(results.map(\.response), method: method, alignment: alignment)
    }
}

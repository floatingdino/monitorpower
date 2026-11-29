import Foundation
import MPCore

/// Settings for `MeasurementAnalyzer.analyze`.
public struct AnalysisConfig: Sendable, Equatable {
    /// IR windowing used for the frequency response (default: 125 ms / 500 ms half-Hann gate).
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
    public var relativeLevel: FrequencyResponse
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
    public var thd: FrequencyResponse?
    /// Quality checks and verdict.
    public var quality: QualityReport
    /// The level offset (dB) that was added to `response` magnitudes.
    public var levelOffsetDB: Double

    /// THD in percent at the grid point nearest `frequency`, if available.
    public func thdPercent(at frequency: Double) -> Double? {
        guard let thd, !thd.frequencies.isEmpty,
              frequency >= thd.frequencies.first! * 0.99, frequency <= thd.frequencies.last! * 1.01 else { return nil }
        let i = thd.frequencies.indices.min { abs(log(thd.frequencies[$0] / frequency)) < abs(log(thd.frequencies[$1] / frequency)) }!
        return 100 * pow(10, thd.magnitudeDB[i] / 20)
    }
}

/// High-level entry point: recorded sweep in, impulse response + frequency response + quality out.
public enum MeasurementAnalyzer {
    /// Analyses a recording of `sweep.playback`.
    ///
    /// The recording must start at (or before, by a fixed latency) the start of playback and cover
    /// the whole playback buffer; any positive latency up to the gap/trailing silence is found
    /// automatically. Repeats are synchronously averaged before deconvolution.
    /// - Throws: `MeasurementError.recordingTooShort` / `.emptyInput`.
    public static func analyze(recording: [Double], sweep: LogSweep,
                               config: AnalysisConfig = AnalysisConfig()) throws -> MeasurementResult {
        guard !recording.isEmpty else { throw MeasurementError.emptyInput }
        let fs = sweep.sampleRate
        let lead = sweep.leadingSamples, ns = sweep.sweepSamples, reps = sweep.config.repeats
        let required = lead + (reps - 1) * sweep.periodSamples + ns
        guard recording.count >= required else {
            throw MeasurementError.recordingTooShort(required: required, actual: recording.count)
        }

        // 1. Synchronous average of repeats -> [lead silence | one averaged period].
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

        // 2. Deconvolve.
        let f1 = sweep.config.startFrequency, f2 = sweep.config.endFrequency
        let h = Deconvolver.deconvolve(recording: averaged, excitation: sweep.excitation, sampleRate: fs,
                                       band: f1...f2, config: config.deconvolution)
        let searchEnd = min(averaged.count, h.count)
        let peak = Deconvolver.findPeak(in: h, range: 0..<searchEnd)
        let latency = peak.index - lead

        // 3. Extract linear IR.
        let h2Offset = sweep.harmonicOffset(order: 2)
        let pre = max(1, min(Int(config.maxPreRoll * fs), Int(0.5 * h2Offset)))
        let post = max(1, Int(config.maxIRLength * fs))
        let linear = ImpulseResponse(samples: DSP.circularSlice(h, start: peak.index - pre, count: pre + post),
                                     sampleRate: fs, referenceIndex: pre)

        // IR peak-to-noise from the deconvolved tail well after the IR.
        var irPNR: Double? = nil
        let tailStart = peak.index + post
        if searchEnd - tailStart > Int(0.05 * fs) {
            let r = DSP.rms(h[tailStart..<searchEnd])
            irPNR = DSP.dB20(abs(h[peak.index]) / max(r, 1e-300))
        }

        // 4. Frequency response.
        let fmin = config.minFrequency ?? f1, fmax = min(config.maxFrequency ?? f2, fs / 2)
        let grid = DSP.logGrid(from: fmin, to: fmax, pointsPerOctave: config.pointsPerOctave)
        let offset = config.level.offsetDB(excitationLevelDBFS: sweep.config.amplitudeDBFS)
        let response = ResponseExtractor.frequencyResponse(of: linear, windowing: config.windowing,
                                                           frequencies: grid, phaseReference: config.phaseReference,
                                                           levelOffsetDB: offset)

        // 5. Harmonics + THD.
        var harmonics: [HarmonicResponse] = []
        var thd: FrequencyResponse? = nil
        if config.maxHarmonicOrder >= 2 {
            let fundamental = response.magnitudeDB.map { $0 - offset }
            let dtft = DTFTEvaluator()
            var power = [Double](repeating: 0, count: grid.count)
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
                    for i in 0..<seg.count { seg[i] *= gate.weight(offset: Double(i - left), sampleRate: fs) }
                    let ir = ImpulseResponse(samples: seg, sampleRate: fs, referenceIndex: left)
                    var fs_: [Double] = [], mags: [Double] = []
                    let hiLimit = min(f2, fs / 2)
                    for (i, f) in grid.enumerated() where Double(k) * f <= hiLimit {
                        let z = dtft.evaluate(seg, ref: Double(left), omega: 2 * .pi * Double(k) * f / fs)
                        let rel = DSP.dB20(hypot(z.re, z.im)) - fundamental[i]
                        fs_.append(f); mags.append(rel)
                        power[i] += pow(10, rel / 10)
                    }
                    guard !fs_.isEmpty else { continue }
                    harmonics.append(HarmonicResponse(order: k, impulseResponse: ir,
                        relativeLevel: FrequencyResponse(frequencies: fs_, magnitudeDB: mags)))
                }
            }
            if let h2 = harmonics.first(where: { $0.order == 2 }) {
                let n = h2.relativeLevel.count
                thd = FrequencyResponse(frequencies: Array(grid[0..<n]),
                                        magnitudeDB: power[0..<n].map { DSP.dB10($0) })
            }
        }

        // 6. Quality.
        let gated = GatedResponseInfo(frequencies: grid,
                                      power: response.magnitudeDB.map { pow(10, ($0 - offset) / 10) },
                                      windowEnergy: windowEnergies(windowing: config.windowing, frequencies: grid,
                                                                   preSamples: pre, postSamples: post, sampleRate: fs))
        let quality = QualityAnalysis.evaluate(raw: recording, averaged: averaged, sweep: sweep,
                                               latency: latency, irPeakToNoiseDB: irPNR,
                                               band: (fmin, fmax), gated: gated,
                                               deconvolution: config.deconvolution,
                                               thresholds: config.thresholds)

        return MeasurementResult(impulseResponse: linear, response: response,
                                 latencySamples: latency,
                                 fractionalLatencySamples: peak.fractional - Double(lead),
                                 latencySeconds: (peak.fractional - Double(lead)) / fs,
                                 harmonics: harmonics, thd: thd, quality: quality, levelOffsetDB: offset)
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
                               alignment: LevelAlignment = .none) throws -> FrequencyResponse {
        try ResponseAverager.average(results.map(\.response), method: method, alignment: alignment)
    }
}

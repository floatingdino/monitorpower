import Foundation
import MPCore
import MPCurves
import MPFit
import MPMeasure
import MPProfile
import MPSim
import XCTest

/// The end-to-end conformance loop, shared by every conformance test:
///
///     scenario → sweep → SimulatedSystem.process → MeasurementAnalyzer (quality gate)
///       → mic calibration (cal-file text → MicCalibration.parse → apply)
///       → optional multi-position power average
///       → PEQFitter.fit (smooths internally, FitConfig.smoothing) against a TargetCurve
///       → Profile → native + Equalizer APO round trips (the APO-imported EQ is what gets applied)
///       → re-measure through process(through:) at every position → mic cal → average
///       → compare with the level-aligned target (see `Conformance.evaluate`).
///
/// Measurements are memoised (`Harness.cache`) so the matrix, prediction and windowing tests share
/// them. Everything is deterministic (seeded sim, deterministic fitter).
enum Harness {
    static let fs = 48_000.0

    /// 2 s synchronised log sweep, 15 Hz–22 kHz (sweeping past 20 kHz keeps MPMeasure's top-octave
    /// droop out of the band, see BACKLOG T02), −12 dBFS, 0.5 s lead (noise estimate), 1.2 s tail
    /// (covers latency + the boomy room's 0.6 s RT60).
    static let sweep = LogSweep(config: SweepConfig(startFrequency: 15, endFrequency: 22_000, duration: 2,
                                                    sampleRate: fs, amplitudeDBFS: -12,
                                                    leadingSilence: 0.5, trailingSilence: 1.2))

    /// Analysis output grid: 20 Hz–20 kHz, 48 points/octave.
    static func analysisConfig(_ windowing: IRWindowing) -> AnalysisConfig {
        // Harmonic separation is disabled: it does not affect the linear response and costs time.
        AnalysisConfig(windowing: windowing, pointsPerOctave: 48, minFrequency: 20, maxFrequency: 20_000,
                       maxHarmonicOrder: 1)
    }

    // MARK: Windowing options under evaluation

    enum Window: String, CaseIterable, Codable {
        /// The pre-T20 MPMeasure default: 125 ms / 500 ms half-Hann gate (spelled out, since
        /// T20 made `FixedGate()` the recommended Tukey gate, i.e. `tukeyGate500`).
        case halfHannGate
        /// MPMeasure `FrequencyDependentWindow()` defaults (15 cycles, 1 ms…500 ms).
        case frequencyDependent
        /// Rectangular, whole 1 s IR (no gate).
        case ungated
        /// Same 500 ms length as the half-Hann gate, but flat-topped: Tukey(0.5) (rectangular to
        /// 250 ms). The product default; equals MPMeasure's `FixedGate()` since T20.
        case tukeyGate500
        /// Long flat-top gate: 125 ms left, 1 s right with Tukey(0.25) taper (rectangular to 750 ms).
        case longTukeyGate

        var irWindowing: IRWindowing {
            switch self {
            case .halfHannGate:
                return .gate(FixedGate(leftWidth: 0.125, rightWidth: 0.5, leftShape: .halfHann, rightShape: .halfHann))
            case .frequencyDependent: return .frequencyDependent(FrequencyDependentWindow())
            case .ungated: return .none
            case .tukeyGate500:
                return .gate(FixedGate(leftWidth: 0.125, rightWidth: 0.5, leftShape: .halfHann,
                                       rightShape: .tukey(taper: 0.5)))
            case .longTukeyGate:
                return .gate(FixedGate(leftWidth: 0.125, rightWidth: 1.0, leftShape: .halfHann,
                                       rightShape: .tukey(taper: 0.25)))
            }
        }
    }

    /// Windowing used by the conformance matrix (the product default recommended by T10; see
    /// `WindowingStudyTests` and docs/conformance.md).
    static let productWindow: Window = .tukeyGate500

    // MARK: Measurement

    struct Measurement {
        var result: MeasurementResult
        /// Mic-calibrated response (or raw when calibration was skipped).
        var calibrated: FrequencyResponse
        var calibration: MicCalibration?
    }

    /// Writes the mic's calibration data as a miniDSP-style cal-file text (the format the user's
    /// real files come in) so the parser path is exercised, not just the data.
    static func calibrationFileText(for mic: Microphone, serial: String = "7001234") -> String {
        let grid = FrequencyGrid.logSpaced(fmin: 10, fmax: 24_000, pointsPerOctave: 24)
        let data = mic.calibrationData(on: grid)
        var lines = ["\"Sens Factor =\(String(format: "%.3f", mic.sensitivityDB))dB, SERNO: \(serial)\""]
        for (f, m) in zip(data.frequencies, data.magnitudeDB) {
            lines.append(String(format: "%.3f\t%.4f", f, m))
        }
        return lines.joined(separator: "\n") + "\n"
    }

    static func parsedCalibration(for mic: Microphone) throws -> MicCalibration {
        try MicCalibration.parse(calibrationFileText(for: mic), fileName: "7001234_90deg.txt")
    }

    /// The measurement sweep played `gainDB` louder (capped at 0 dBFS); same timing.
    static func sweep(louderBy gainDB: Double) -> LogSweep {
        guard gainDB > 0 else { return sweep }
        var c = sweep.config
        c.amplitudeDBFS = min(0, c.amplitudeDBFS + gainDB)
        return LogSweep(config: c)
    }

    /// Plays the sweep through `system` (optionally through `eq`), analyses it and applies the mic
    /// calibration. Throws only on analysis errors; quality is returned in the result.
    ///
    /// Verification through `eq` compensates the preamp (D3): the sweep is played |preamp| dB
    /// louder (capped at 0 dBFS), so the signal reaching the speaker — and the SNR — matches the
    /// uncorrected measurement instead of dropping by |preamp|. The preamp keeps the digital peak
    /// after the EQ below −margin dBFS (see `PEQFitter.preamp`), so this cannot clip. The analyser
    /// deconvolves with the sweep that was actually played, so the response level is unchanged.
    static func measure(_ system: SimulatedSystem, window: Window, calibrate: Bool = true,
                        eq: EQSettings? = nil) throws -> Measurement {
        let rec: [Float]
        var played = sweep
        if let eq {
            played = sweep(louderBy: -eq.preampDB)
            rec = system.process(played.playback, sampleRate: fs, through: eq.filters, preampDB: eq.preampDB)
        } else {
            rec = system.process(sweep.playback, sampleRate: fs)
        }
        let result = try MeasurementAnalyzer.analyze(recording: rec, sweep: played,
                                                     config: analysisConfig(window.irWindowing))
        guard calibrate else { return Measurement(result: result, calibrated: result.response, calibration: nil) }
        let cal = try parsedCalibration(for: system.microphone)
        return Measurement(result: result, calibrated: cal.apply(to: result.response), calibration: cal)
    }

    /// Memoised uncorrected measurement of `system` (key must identify the system uniquely).
    static func cachedMeasurement(key: String, _ system: SimulatedSystem, window: Window,
                                  calibrate: Bool = true) throws -> Measurement {
        let k = "\(key)|\(window.rawValue)|\(calibrate)"
        if let m = cache.get(k) { return m }
        let m = try measure(system, window: window, calibrate: calibrate)
        cache.set(k, m)
        return m
    }

    final class Cache {
        private var store: [String: Measurement] = [:]
        private let lock = NSLock()
        func get(_ k: String) -> Measurement? { lock.lock(); defer { lock.unlock() }; return store[k] }
        func set(_ k: String, _ v: Measurement) { lock.lock(); store[k] = v; lock.unlock() }
    }

    static let cache = Cache()

    // MARK: Profile round trips

    struct RoundTrip {
        /// EQ as read back from the Equalizer APO text (the EQ actually applied in re-measurement).
        var appliedEQ: EQSettings
        var nativeEqual: Bool
        /// Max |dB| difference between the APO-imported EQ and the fitted EQ, 10 Hz–20 kHz.
        var apoMaxDiffDB: Double
        var apoText: String
    }

    static func makeProfile(name: String, kind: Profile.Kind, fit: FitResult, target: TargetCurve,
                            measured: FrequencyResponse) -> Profile {
        Profile(name: name, kind: kind, filters: fit.filters, preampDB: fit.preampDB, targetID: target.id,
                targetCurve: fit.alignedTarget,
                measurements: [MeasurementSnapshot(label: name, raw: measured, predictedCorrected: fit.predicted)],
                notes: "T10 conformance", createdAt: Date(timeIntervalSince1970: 1_780_000_000), source: .measured)
    }

    static func roundTrip(_ profile: Profile) throws -> RoundTrip {
        let data = try NativeProfileCodec.export(profile)
        let back = try NativeProfileCodec.parse(data)
        let apo = EqualizerAPOCodec.export(profile, includeHeader: true)
        let imported = try EqualizerAPOCodec.parse(apo, options: ImportOptions(sampleRate: fs))
        let applied = imported.eq.left
        let grid = FrequencyGrid.logSpaced(fmin: 10, fmax: 20_000, pointsPerOctave: 48)
        let a = applied.response(on: grid, sampleRate: fs).magnitudeDB
        let b = profile.baseEQ.response(on: grid, sampleRate: fs).magnitudeDB
        let diff = zip(a, b).map { abs($0 - $1) }.max() ?? 0
        return RoundTrip(appliedEQ: applied, nativeEqual: back == profile, apoMaxDiffDB: diff, apoText: apo)
    }

    // MARK: Headroom / clipping

    struct Headroom {
        /// Peak of a full-scale (0 dBFS) 2 s 10 Hz–20 kHz log sweep through the correction, dBFS.
        var sweepPeakDBFS: Double
        /// Peak of a full-scale sine at the cascade's max-gain frequency (steady state), dBFS.
        var worstSinePeakDBFS: Double
        /// Peak of full-scale-peak white noise through the correction, dBFS (informational).
        var noisePeakDBFS: Double
        /// Worst case for an arbitrary full-scale signal: preamp × Σ|h[n]| (L1 norm), dBFS
        /// (informational: magnitude-based preamps do not bound this).
        var l1BoundDBFS: Double
    }

    static func headroom(_ eq: EQSettings) -> Headroom {
        func run(_ x: [Float]) -> [Float] {
            let p = BiquadProcessor(channelCount: 1, filters: eq.filters, preampDB: eq.preampDB, sampleRate: fs)
            var ch = [x]
            p.process(&ch)
            return ch[0]
        }
        func peakDB(_ x: [Float]) -> Double { 20 * log10(Double(x.map { abs($0) }.max() ?? 0) + 1e-30) }
        let s = LogSweep(config: SweepConfig(startFrequency: 10, endFrequency: 20_000, duration: 2, sampleRate: fs,
                                             amplitudeDBFS: 0, fadeIn: 0.05, fadeOut: 0.01,
                                             leadingSilence: 0, trailingSilence: 0.3))
        let sweepPeak = peakDB(run(s.playback))
        let (_, fMax) = PEQFitter.maxGain(filters: eq.filters, sampleRate: fs)
        let n = Int(fs)
        let sine = (0..<n).map { Float(sin(2 * Double.pi * fMax * Double($0) / fs)) }
        let sineOut = run(sine)
        let sinePeak = peakDB(Array(sineOut[(n / 2)...]))  // steady state
        var rng = SystemRandomNumberGenerator.Seeded(seed: 0x7E57)
        let noise = (0..<n).map { _ in Float(rng.nextUnit() * 2 - 1) }
        let noisePeak = peakDB(run(noise))
        var imp = [Float](repeating: 0, count: Int(fs / 2)); imp[0] = 1
        let h = run(imp)
        let l1 = 20 * log10(h.reduce(0) { $0 + Double(abs($1)) })
        return Headroom(sweepPeakDBFS: sweepPeak, worstSinePeakDBFS: sinePeak, noisePeakDBFS: noisePeak,
                        l1BoundDBFS: l1)
    }
}

extension SystemRandomNumberGenerator {
    /// Tiny deterministic generator (SplitMix64) for test signals.
    struct Seeded {
        var state: UInt64
        init(seed: UInt64) { state = seed }
        mutating func next() -> UInt64 {
            state &+= 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            return z ^ (z >> 31)
        }
        mutating func nextUnit() -> Double { Double(next() >> 11) / Double(1 << 53) }
    }
}

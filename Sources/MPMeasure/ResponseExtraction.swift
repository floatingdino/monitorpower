import Foundation
import MPCore

/// Absolute level reference for a measured magnitude response.
public enum LevelMode: Sendable, Equatable, Codable {
    /// System gain in dB re unity (0 dB = output equals input).
    case relative
    /// Recorded level in dBFS for a sine at the excitation level (gain + excitation dBFS).
    case dBFS
    /// Sound pressure level: dBFS − micSensitivityDBFS + 94, where `micSensitivityDBFS` is the
    /// recorded level (dBFS, sine-referenced) the mic/interface chain produces at 94 dB SPL.
    case dBSPL(micSensitivityDBFS: Double)
}

/// Level calibration applied to magnitude responses.
public struct LevelCalibration: Sendable, Equatable, Codable {
    /// The level reference.
    public var mode: LevelMode
    /// Extra offset in dB added on top (e.g. preamp gain correction, mic-cal file sensitivity).
    public var additionalOffsetDB: Double

    /// Creates a calibration; defaults to `.relative` with no offset.
    public init(mode: LevelMode = .relative, additionalOffsetDB: Double = 0) {
        self.mode = mode
        self.additionalOffsetDB = additionalOffsetDB
    }

    /// Total dB offset to add to a system-gain magnitude, given the excitation level.
    public func offsetDB(excitationLevelDBFS: Double) -> Double {
        switch mode {
        case .relative: return additionalOffsetDB
        case .dBFS: return excitationLevelDBFS + additionalOffsetDB
        case .dBSPL(let s): return excitationLevelDBFS - s + 94 + additionalOffsetDB
        }
    }
}

/// Where phase is referenced when transforming an IR.
public enum PhaseReference: Sendable, Equatable, Codable {
    /// Relative to the IR's `referenceIndex` (bulk delay removed).
    case reference
    /// Relative to sample 0 of the IR buffer.
    case bufferStart
    /// Relative to the arrival of a loopback timing reference (T20): the acoustic delay stays in
    /// the phase, so measurements share the playback time base. Needs a timing reference
    /// (`MeasurementAnalyzer.analyze(recording:timingReference:sweep:config:)` or the
    /// `timingReferenceOffsetSamples` argument); without one it behaves like `.reference`.
    case timingReference
}

/// Converts impulse responses to `FrequencyResponse`s on a log grid.
public enum ResponseExtractor {
    /// Log-spaced frequencies from `fmin` to `fmax` inclusive at `pointsPerOctave`.
    public static func logFrequencies(from fmin: Double, to fmax: Double, pointsPerOctave: Int) -> [Double] {
        DSP.logGrid(from: fmin, to: fmax, pointsPerOctave: pointsPerOctave)
    }

    /// Complex response (re, im) of the windowed IR at each frequency (exact DTFT, no FFT-bin
    /// interpolation).
    public static func complexResponse(of ir: ImpulseResponse, windowing: IRWindowing,
                                       frequencies: [Double],
                                       phaseReference: PhaseReference = .reference) -> [(re: Double, im: Double)] {
        complexResponse(of: ir, windowing: windowing, frequencies: frequencies, phaseReference: phaseReference,
                        timingReferenceOffsetSamples: nil)
    }

    /// Complex response with an explicit timing reference: for `.timingReference` the phase is
    /// referenced to `ir.referenceIndex − timingReferenceOffsetSamples` (the reference arrival when
    /// the offset is the acoustic delay). A nil offset makes `.timingReference` act like `.reference`.
    public static func complexResponse(of ir: ImpulseResponse, windowing: IRWindowing,
                                       frequencies: [Double], phaseReference: PhaseReference,
                                       timingReferenceOffsetSamples: Double?) -> [(re: Double, im: Double)] {
        let fs = ir.sampleRate
        let dtft = DTFTEvaluator()
        // Reference position relative to the IR peak (0 = peak).
        let shift: Double = phaseReference == .timingReference ? -(timingReferenceOffsetSamples ?? 0) : 0
        func segment(_ gate: FixedGate) -> (seg: [Double], ref: Double) {
            let g = gate.apply(to: ir)
            let lo = ir.referenceIndex - g.referenceIndex
            let ref = phaseReference == .bufferStart ? Double(-lo) : Double(g.referenceIndex) + shift
            return (g.samples, ref)
        }
        switch windowing {
        case .none:
            let ref = phaseReference == .bufferStart ? 0 : Double(ir.referenceIndex) + shift
            return frequencies.map { dtft.evaluate(ir.samples, ref: ref, omega: 2 * .pi * $0 / fs) }
        case .gate(let gate):
            let s = segment(gate)
            return frequencies.map { dtft.evaluate(s.seg, ref: s.ref, omega: 2 * .pi * $0 / fs) }
        case .frequencyDependent(let fdw):
            return frequencies.map { f in
                let s = segment(fdw.gate(at: f))
                return dtft.evaluate(s.seg, ref: s.ref, omega: 2 * .pi * f / fs)
            }
        }
    }

    /// Magnitude (dB) + phase (degrees, wrapped to (−180, 180]) of the windowed IR.
    /// - Parameters:
    ///   - levelOffsetDB: added to every magnitude (see `LevelCalibration.offsetDB`).
    public static func frequencyResponse(of ir: ImpulseResponse, windowing: IRWindowing,
                                         frequencies: [Double],
                                         phaseReference: PhaseReference = .reference,
                                         levelOffsetDB: Double = 0) -> FrequencyResponse {
        frequencyResponse(of: ir, windowing: windowing, frequencies: frequencies, phaseReference: phaseReference,
                          timingReferenceOffsetSamples: nil, levelOffsetDB: levelOffsetDB)
    }

    /// As `frequencyResponse(of:windowing:frequencies:phaseReference:levelOffsetDB:)` with an
    /// explicit timing-reference offset (see `complexResponse(…timingReferenceOffsetSamples:)`).
    public static func frequencyResponse(of ir: ImpulseResponse, windowing: IRWindowing,
                                         frequencies: [Double], phaseReference: PhaseReference,
                                         timingReferenceOffsetSamples: Double?,
                                         levelOffsetDB: Double = 0) -> FrequencyResponse {
        let c = complexResponse(of: ir, windowing: windowing, frequencies: frequencies,
                                phaseReference: phaseReference, timingReferenceOffsetSamples: timingReferenceOffsetSamples)
        let mag = c.map { DSP.dB20(hypot($0.re, $0.im)) + levelOffsetDB }
        let ph = c.map { FrequencyResponse.wrapPhase(atan2($0.im, $0.re) * 180 / .pi) }
        return FrequencyResponse(frequencies: frequencies, magnitudeDB: mag, phaseDeg: ph)
    }

    /// Convenience: response on a log grid [fmin, fmax] at `pointsPerOctave`.
    public static func frequencyResponse(of ir: ImpulseResponse, windowing: IRWindowing,
                                         from fmin: Double, to fmax: Double, pointsPerOctave: Int = 48,
                                         phaseReference: PhaseReference = .reference,
                                         levelOffsetDB: Double = 0) -> FrequencyResponse {
        frequencyResponse(of: ir, windowing: windowing,
                          frequencies: logFrequencies(from: fmin, to: fmax, pointsPerOctave: pointsPerOctave),
                          phaseReference: phaseReference, levelOffsetDB: levelOffsetDB)
    }
}

import Accelerate
import Foundation
import RTCore

// T82: opt-in low-frequency excess-phase correction stored with a profile (docs/phase-correction.md).
//
// The profile stores *what* to correct, not filter taps: per channel a phase curve (the phase to add, degrees, on
// ascending frequencies) and one latency in milliseconds shared by both channels. That is independent of the sample
// rate; the engine and the FIR export design the all-pass FIR (`RTCore.PhaseFIR`) for the rate they run at.
//
// Absent from a profile (the default, and every profile written before T82) means off: the engine's path and every
// export are exactly what they were. Builds before T82 keep the field as an unknown key and write it back unchanged.

/// A profile's phase correction (JSON key `phaseCorrection`; absent = none).
public struct PhaseCorrection: Codable, Equatable, Sendable {
    /// The phase to add for one channel.
    public struct Curve: Codable, Equatable, Sendable {
        /// Ascending, positive, Hz.
        public var frequencies: [Double]
        /// Phase to add at each frequency, degrees (unwrapped; 0 at the last point).
        public var phaseDeg: [Double]

        public init(frequencies: [Double], phaseDeg: [Double]) {
            self.frequencies = frequencies; self.phaseDeg = phaseDeg
        }

        /// Same count, at least two points, frequencies positive and ascending, everything finite.
        public var isValid: Bool {
            frequencies.count == phaseDeg.count && frequencies.count >= 2
                && frequencies.allSatisfy { $0.isFinite && $0 > 0 } && phaseDeg.allSatisfy(\.isFinite)
                && zip(frequencies, frequencies.dropFirst()).allSatisfy { $0 < $1 }
        }

        /// Largest phase the curve adds, degrees (absolute).
        public var maxAbsDeg: Double { phaseDeg.map(abs).max() ?? 0 }
    }

    /// Off without discarding the fit (the profile editor's switch). Written only when false.
    public var enabled: Bool
    /// Latency added to both channels, ms (clamped to `latencyRange`).
    public var latencyMS: Double { didSet { latencyMS = Self.clampLatency(latencyMS) } }
    /// Left channel (and right, when `right` is nil).
    public var left: Curve
    /// Right channel; nil = same as left.
    public var right: Curve?
    /// Band the measurement positions agreed over, Hz (informational).
    public var bandMinHz: Double?
    public var bandMaxHz: Double?
    /// Positions the correction was fitted from (informational).
    public var positions: Int?

    public static let latencyRange: ClosedRange<Double> = 0...50
    /// Highest rate the correction is applied at. Above it the direct convolution costs too much: the engine leaves
    /// the correction out (and says so) and the FIR export warns.
    public static let maxSampleRate = 96_000.0

    public init(latencyMS: Double, left: Curve, right: Curve? = nil, enabled: Bool = true, bandMinHz: Double? = nil,
                bandMaxHz: Double? = nil, positions: Int? = nil) {
        self.enabled = enabled; self.latencyMS = Self.clampLatency(latencyMS); self.left = left; self.right = right
        self.bandMinHz = bandMinHz; self.bandMaxHz = bandMaxHz; self.positions = positions
    }

    static func clampLatency(_ v: Double) -> Double {
        guard v.isFinite else { return 0 }
        return min(max(v, latencyRange.lowerBound), latencyRange.upperBound)
    }

    private enum CodingKeys: String, CodingKey { case enabled, latencyMS, left, right, bandMinHz, bandMaxHz, positions }

    /// Strict about the curves: a correction that cannot be played as written fails decoding (it is never silently
    /// dropped or altered, since that would change what the user hears).
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        enabled = try c.decodeIfPresent(Bool.self, forKey: .enabled) ?? true
        latencyMS = Self.clampLatency(try c.decode(Double.self, forKey: .latencyMS))
        left = try c.decode(Curve.self, forKey: .left)
        right = try c.decodeIfPresent(Curve.self, forKey: .right)
        bandMinHz = try c.decodeIfPresent(Double.self, forKey: .bandMinHz)
        bandMaxHz = try c.decodeIfPresent(Double.self, forKey: .bandMaxHz)
        positions = try c.decodeIfPresent(Int.self, forKey: .positions)
        guard left.isValid, right?.isValid ?? true else {
            throw DecodingError.dataCorrupted(.init(codingPath: c.codingPath,
                debugDescription: "phaseCorrection: curve arrays are inconsistent, not ascending or not finite"))
        }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        if !enabled { try c.encode(enabled, forKey: .enabled) }
        try c.encode(latencyMS, forKey: .latencyMS)
        try c.encode(left, forKey: .left)
        try c.encodeIfPresent(right, forKey: .right)
        try c.encodeIfPresent(bandMinHz, forKey: .bandMinHz)
        try c.encodeIfPresent(bandMaxHz, forKey: .bandMaxHz)
        try c.encodeIfPresent(positions, forKey: .positions)
    }

    /// The curve of one channel.
    public func curve(for channel: AudioChannel) -> Curve { channel == .right ? (right ?? left) : left }

    /// Both channels use one curve.
    public var isLinked: Bool { right == nil || right == left }

    /// Enabled, valid and with a latency: something to play.
    public var isActive: Bool { enabled && latencyMS > 0 && left.isValid && (right?.isValid ?? true) }

    /// The correction can run at `sampleRate` (see `maxSampleRate`).
    public func isApplicable(at sampleRate: Double) -> Bool {
        isActive && sampleRate.isFinite && sampleRate > 0 && sampleRate <= Self.maxSampleRate
            && latencySamples(sampleRate: sampleRate) > 0
    }

    /// Latency in whole samples at `sampleRate`.
    public func latencySamples(sampleRate: Double) -> Int { PhaseFIR.latencySamples(ms: latencyMS, sampleRate: sampleRate) }

    /// All-pass FIR taps for `channel` at `sampleRate` (`2 · latencySamples + 1` taps, centred on the latency).
    /// Not realtime-safe.
    public func taps(for channel: AudioChannel, sampleRate: Double) -> [Float] {
        let c = curve(for: channel)
        return PhaseFIR.design(frequencies: c.frequencies, phaseDeg: c.phaseDeg,
                               latencySamples: latencySamples(sampleRate: sampleRate), sampleRate: sampleRate)
    }

    /// e.g. "21–479 Hz, 12 ms latency"; "Off" when disabled.
    public var summary: String {
        guard isActive else { return "Off" }
        let ms = latencyMS == latencyMS.rounded() ? String(format: "%.0f", latencyMS) : String(format: "%.1f", latencyMS)
        if let lo = bandMinHz, let hi = bandMaxHz { return String(format: "%.0f–%.0f Hz, %@ ms latency", lo, hi, ms) }
        return "\(ms) ms latency"
    }
}

extension Profile {
    /// The phase correction to play: `phaseCorrection` when it is enabled and valid, else nil.
    public var activePhaseCorrection: PhaseCorrection? {
        guard let p = phaseCorrection, p.isActive else { return nil }
        return p
    }

    /// A warning for exporting this profile to a format that cannot hold its phase correction (nil when there is
    /// none, or the format carries it). Filter-text formats (Equalizer APO, REW, CamillaDSP biquads) cannot.
    public func phaseCorrectionExportWarning(formatName: String, carries: Bool = false) -> String? {
        guard let p = activePhaseCorrection, !carries else { return nil }
        return "\(formatName) cannot hold the phase correction (\(p.summary)); not exported. "
            + "Use a Roomtone profile (.rtprofile) or a FIR WAV to keep it."
    }

    /// What a FIR WAV export at `sampleRate` does with the phase correction: nil when there is none; otherwise a
    /// note that the impulse includes it (with its latency), or a warning that it is left out above
    /// `PhaseCorrection.maxSampleRate`.
    public func phaseCorrectionFIRNote(sampleRate: Double) -> String? {
        guard let p = activePhaseCorrection else { return nil }
        if p.isApplicable(at: sampleRate) {
            return String(format: "The FIR includes the phase correction: the impulse starts %.1f ms late (its latency).",
                          Double(p.latencySamples(sampleRate: sampleRate)) / sampleRate * 1000)
        }
        return String(format: "The phase correction is not applied above %.0f kHz; the FIR at %.1f kHz leaves it out.",
                      PhaseCorrection.maxSampleRate / 1000, sampleRate / 1000)
    }
}

extension FIRExport {
    /// `ir` convolved with the phase correction's taps for `channel`, truncated to `ir.count` (the latency becomes
    /// leading delay). `ir` unchanged when the correction does not apply at `sampleRate`.
    static func applying(_ phase: PhaseCorrection?, channel: AudioChannel, to ir: [Float], sampleRate: Double) -> [Float] {
        guard let phase, phase.isApplicable(at: sampleRate), !ir.isEmpty else { return ir }
        let taps = phase.taps(for: channel, sampleRate: sampleRate)
        let n = ir.count, l = taps.count
        // out[i] = Σ_k padded[i + k] · reversed[k] with padded = (l − 1 zeros) + ir.
        let padded = [Float](repeating: 0, count: l - 1) + ir
        let reversed = [Float](taps.reversed())
        var out = [Float](repeating: 0, count: n)
        vDSP_conv(padded, 1, reversed, 1, &out, 1, vDSP_Length(n), vDSP_Length(l))
        return out
    }
}

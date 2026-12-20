import Foundation

/// SB1: a two-way crossover between main speakers and a subwoofer, built from the RBJ low/high-pass sections
/// `PEQFilter` already has, so every renderer, export and response helper can use it unchanged.
///
/// Alignments (all sections share the crossover frequency):
///
/// | Slope | Sections per side | Q values | Sum of low + high |
/// |---|---|---|---|
/// | ``Slope/lr2`` (12 dB/oct) | 1 | 0.5 | flat with the sub **inverted** (the outputs are 180° apart) |
/// | ``Slope/lr4`` (24 dB/oct, default) | 2 | 0.7071, 0.7071 | flat, in phase |
/// | ``Slope/lr8`` (48 dB/oct) | 4 | 0.5412, 1.3066, 0.5412, 1.3066 | flat, in phase |
/// | ``Slope/bw2`` (12 dB/oct) | 1 | 0.7071 | +3 dB bump with the sub inverted (Butterworth; for speakers whose own roll-off completes it) |
///
/// Linkwitz–Riley sections are squared Butterworth sections, so each side is −6 dB at the crossover frequency and
/// the two sides sum to an all-pass (flat magnitude) when they arrive in time and with the polarity
/// ``Slope/sumsInPhase`` asks for.
public struct Crossover: Codable, Equatable, Sendable {
    /// Filter alignment and steepness.
    public enum Slope: String, Codable, CaseIterable, Sendable {
        case lr2, lr4, lr8, bw2

        /// Nominal steepness, dB per octave.
        public var dBPerOctave: Int {
            switch self { case .lr2, .bw2: return 12; case .lr4: return 24; case .lr8: return 48 }
        }

        /// Q of each second-order section, in processing order.
        public var sectionQs: [Double] {
            let bw = 1 / 2.0.squareRoot()
            // Butterworth 4th order: Q = 1 / (2 cos(π/8)), 1 / (2 cos(3π/8)).
            let q1 = 1 / (2 * cos(Double.pi / 8)), q2 = 1 / (2 * cos(3 * Double.pi / 8))
            switch self {
            case .lr2: return [0.5]
            case .bw2: return [bw]
            case .lr4: return [bw, bw]
            case .lr8: return [q1, q2, q1, q2]
            }
        }

        /// True when low + high sum flat (or, for `bw2`, best) with both outputs in the same polarity; false when
        /// the sub must be inverted (2nd-order alignments, whose outputs are 180° apart).
        public var sumsInPhase: Bool { self == .lr4 || self == .lr8 }

        /// Short label, e.g. "LR4 · 24 dB/oct".
        public var label: String {
            switch self {
            case .lr2: return "Linkwitz–Riley 12 dB/oct"
            case .lr4: return "Linkwitz–Riley 24 dB/oct"
            case .lr8: return "Linkwitz–Riley 48 dB/oct"
            case .bw2: return "Butterworth 12 dB/oct"
            }
        }
    }

    /// Range of crossover frequencies offered, Hz.
    public static let frequencyRange: ClosedRange<Double> = 30...250
    /// THX-style default crossover, Hz.
    public static let defaultFrequency = 80.0

    /// Crossover frequency, Hz (clamped to ``frequencyRange``).
    public var frequency: Double { didSet { frequency = Self.clampFrequency(frequency) } }
    public var slope: Slope

    public init(frequency: Double = Crossover.defaultFrequency, slope: Slope = .lr4) {
        self.frequency = Self.clampFrequency(frequency)
        self.slope = slope
    }

    static func clampFrequency(_ f: Double) -> Double {
        guard f.isFinite else { return defaultFrequency }
        return min(max(f, frequencyRange.lowerBound), frequencyRange.upperBound)
    }

    /// The subwoofer side: low-pass sections.
    public var lowPassFilters: [PEQFilter] { filters(.lowPass) }
    /// The main-speaker side: high-pass sections.
    public var highPassFilters: [PEQFilter] { filters(.highPass) }

    private func filters(_ kind: PEQFilter.Kind) -> [PEQFilter] {
        slope.sectionQs.map { PEQFilter(kind: kind, frequency: frequency, gainDB: 0, q: $0) }
    }

    /// Complex response of the low (`highPass == false`) or high side at `frequency` Hz.
    public func complexResponse(highPass: Bool, at f: Double, sampleRate: Double = 48_000) -> Complex {
        FilterCascade.complexResponse(filters: highPass ? highPassFilters : lowPassFilters, at: f, sampleRate: sampleRate)
    }

    /// Magnitude/phase of low + high on `frequencies` (the sub's polarity per ``Slope/sumsInPhase``). Flat (0 dB)
    /// for the Linkwitz–Riley alignments.
    public func summedResponse(on frequencies: [Double], sampleRate: Double = 48_000) -> FrequencyResponse {
        let sign: Double = slope.sumsInPhase ? 1 : -1
        var mag = [Double](), ph = [Double]()
        for f in frequencies {
            let h = complexResponse(highPass: true, at: f, sampleRate: sampleRate)
                + complexResponse(highPass: false, at: f, sampleRate: sampleRate) * sign
            mag.append(20 * log10(max(h.magnitude, 1e-12)))
            ph.append(h.phase * 180 / .pi)
        }
        return FrequencyResponse(frequencies: frequencies, magnitudeDB: mag, phaseDeg: ph)
    }

    // Lenient decoding: a missing slope is LR4, an unknown one falls back to LR4, the frequency is clamped.
    private enum CodingKeys: String, CodingKey { case frequency, slope }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let f = try c.decodeIfPresent(Double.self, forKey: .frequency) ?? Self.defaultFrequency
        let s = (try? c.decodeIfPresent(String.self, forKey: .slope)).flatMap { $0.flatMap(Slope.init(rawValue:)) } ?? .lr4
        self.init(frequency: f, slope: s)
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(frequency, forKey: .frequency)
        try c.encode(slope, forKey: .slope)
    }
}

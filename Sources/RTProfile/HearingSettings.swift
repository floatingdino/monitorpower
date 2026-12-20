import Foundation
import RTCore

// HL1: the "My hearing" layer's settings (docs/hearing-support.md). Hearing belongs to the listener, not the device:
// these settings live in the app's settings (`AppSettings.hearing`), never in a profile, and never reach an export.
// They live in RTProfile (not RTAppKit) so the composer (`HearingLayer`) and its tests don't depend on the app.
//
// Decoding is lenient throughout, like `ToneTrims`: missing fields take defaults, out-of-range values are clamped,
// unreadable entries are dropped.

/// Hearing thresholds of one ear: frequency (Hz) → threshold (dB HL). Missing frequencies are allowed (the layer
/// interpolates on log frequency between the points that are there).
///
/// JSON: `{"thresholds": {"250": 15, "4000": 55}}` (string keys, so the file stays readable and hand-editable).
public struct Audiogram: Codable, Hashable, Sendable {
    /// The standard audiometric frequencies the setup grid offers, Hz.
    public static let standardFrequencies: [Double] = [250, 500, 1_000, 2_000, 3_000, 4_000, 6_000, 8_000]
    /// Allowed threshold range, dB HL (values outside are clamped).
    public static let thresholdRange: ClosedRange<Double> = -10...120
    /// Allowed frequency range of an entry, Hz (entries outside are dropped).
    public static let frequencyRange: ClosedRange<Double> = 20...20_000

    /// Frequency (Hz) → threshold (dB HL), already sanitised: frequencies inside `frequencyRange`, thresholds
    /// clamped to `thresholdRange`. Setting it sanitises again.
    public var thresholds: [Double: Double] { didSet { thresholds = Self.sanitised(thresholds) } }

    /// An audiogram with no points (no adjustment).
    public static let empty = Audiogram()

    public init(thresholds: [Double: Double] = [:]) {
        self.thresholds = Self.sanitised(thresholds)
    }

    /// No points: the ear gets no adjustment.
    public var isEmpty: Bool { thresholds.isEmpty }

    /// The points sorted by frequency.
    public var sortedPoints: [(frequencyHz: Double, thresholdDB: Double)] {
        thresholds.sorted { $0.key < $1.key }.map { (frequencyHz: $0.key, thresholdDB: $0.value) }
    }

    /// Threshold at `frequencyHz` if that exact point was entered.
    public subscript(frequencyHz: Double) -> Double? {
        get { thresholds[frequencyHz] }
        set { thresholds[frequencyHz] = newValue }
    }

    /// Threshold interpolated linearly on log frequency between the entered points, held flat beyond the lowest and
    /// highest point. nil for an empty audiogram.
    public func interpolatedThreshold(at frequencyHz: Double) -> Double? {
        let pts = sortedPoints
        guard let first = pts.first, let last = pts.last, frequencyHz > 0 else { return nil }
        if frequencyHz <= first.frequencyHz { return first.thresholdDB }
        if frequencyHz >= last.frequencyHz { return last.thresholdDB }
        for (a, b) in zip(pts, pts.dropFirst()) where frequencyHz <= b.frequencyHz {
            let t = log(frequencyHz / a.frequencyHz) / log(b.frequencyHz / a.frequencyHz)
            return a.thresholdDB + t * (b.thresholdDB - a.thresholdDB)
        }
        return last.thresholdDB
    }

    static func sanitised(_ t: [Double: Double]) -> [Double: Double] {
        var out: [Double: Double] = [:]
        for (f, v) in t where f.isFinite && frequencyRange.contains(f) && v.isFinite {
            out[f] = min(max(v, thresholdRange.lowerBound), thresholdRange.upperBound)
        }
        return out
    }

    private enum CodingKeys: String, CodingKey { case thresholds }

    private struct AnyKey: CodingKey {
        var stringValue: String
        var intValue: Int? { nil }
        init(stringValue: String) { self.stringValue = stringValue }
        init?(intValue: Int) { return nil }
    }

    /// Lenient: a missing `thresholds` is empty; keys that aren't numbers and values that aren't numbers are dropped;
    /// out-of-range thresholds are clamped.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        var t: [Double: Double] = [:]
        if let inner = try? c.nestedContainer(keyedBy: AnyKey.self, forKey: .thresholds) {
            for key in inner.allKeys {
                guard let f = Double(key.stringValue.trimmingCharacters(in: .whitespaces)),
                      let v = (try? inner.decodeIfPresent(Double.self, forKey: key)) ?? nil else { continue }
                t[f] = v
            }
        }
        self.init(thresholds: t)
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        var inner = c.nestedContainer(keyedBy: AnyKey.self, forKey: .thresholds)
        for (f, v) in sortedPoints { try inner.encode(v, forKey: AnyKey(stringValue: Self.keyText(f))) }
    }

    /// "250", "1000", "1500.5": integers without a decimal point.
    static func keyText(_ f: Double) -> String {
        f == f.rounded() && abs(f) < 1e9 ? String(Int(f)) : String(f)
    }
}

/// The experimental tinnitus notch: one notch, one octave wide, centred on a frequency the user types in, applied to
/// both channels (tailor-made notched music, Okamoto et al. 2010; evidence is mixed, Stein et al. 2016).
public struct TinnitusNotch: Codable, Hashable, Sendable {
    /// Allowed centre frequency range, Hz (values outside are clamped).
    public static let frequencyRange: ClosedRange<Double> = 1_000...12_000
    /// Centre frequency used when none was set, Hz.
    public static let defaultFrequencyHz = 6_000.0

    /// The notch is applied (it is off by default).
    public var enabled: Bool
    /// Centre frequency, Hz (clamped to `frequencyRange`).
    public var frequencyHz: Double { didSet { frequencyHz = Self.clamp(frequencyHz) } }

    public init(enabled: Bool = false, frequencyHz: Double = TinnitusNotch.defaultFrequencyHz) {
        self.enabled = enabled
        self.frequencyHz = Self.clamp(frequencyHz)
    }

    static func clamp(_ f: Double) -> Double {
        guard f.isFinite else { return defaultFrequencyHz }
        return min(max(f, frequencyRange.lowerBound), frequencyRange.upperBound)
    }

    private enum CodingKeys: String, CodingKey { case enabled, frequencyHz }

    /// Lenient: missing fields take defaults, the frequency is clamped.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(enabled: (try? c.decodeIfPresent(Bool.self, forKey: .enabled)) ?? false,
                  frequencyHz: ((try? c.decodeIfPresent(Double.self, forKey: .frequencyHz)) ?? nil) ?? Self.defaultFrequencyHz)
    }
}

/// The listener's "My hearing" settings (`AppSettings.hearing`; absent there = never set up).
///
/// Nothing applies until the user enters an audiogram (or enables the notch) and switches the layer on. Which
/// outputs it applies to: profiles with `kind == .headphones`, or every profile when `applyToSpeakers` is on
/// (`applies(to:)`).
public struct HearingSettings: Codable, Hashable, Sendable {
    /// The layer is switched on.
    public var enabled: Bool
    /// Left-ear thresholds.
    public var left: Audiogram
    /// Right-ear thresholds (ignored while `sameForBothEars` is on: the left audiogram is used for both).
    public var right: Audiogram
    /// One audiogram (`left`) applies to both ears.
    public var sameForBothEars: Bool
    /// Also apply on speakers and other non-headphone profiles (ears power-averaged, both channels).
    public var applyToSpeakers: Bool
    /// The tinnitus notch (nil = never set up).
    public var notch: TinnitusNotch?

    /// Never set up: off, no audiogram, no notch.
    public static let off = HearingSettings()

    public init(enabled: Bool = false, left: Audiogram = .empty, right: Audiogram = .empty, sameForBothEars: Bool = false,
                applyToSpeakers: Bool = false, notch: TinnitusNotch? = nil) {
        self.enabled = enabled; self.left = left; self.right = right; self.sameForBothEars = sameForBothEars
        self.applyToSpeakers = applyToSpeakers; self.notch = notch
    }

    /// The audiogram that applies to `ear` (`left` for both ears while `sameForBothEars` is on).
    public func audiogram(for ear: AudioChannel) -> Audiogram {
        ear == .left || sameForBothEars ? left : right
    }

    /// The notch, when it is set up and switched on.
    public var activeNotch: TinnitusNotch? { notch.flatMap { $0.enabled ? $0 : nil } }

    /// There is something to apply: an audiogram point for either ear, or an enabled notch (regardless of `enabled`).
    public var hasContent: Bool {
        !audiogram(for: .left).isEmpty || !audiogram(for: .right).isEmpty || activeNotch != nil
    }

    /// Whether the layer covers a profile of `kind`: headphones always, everything else only with `applyToSpeakers`.
    /// (Says nothing about `enabled`; see `isActive(for:)`.)
    public func applies(to kind: Profile.Kind) -> Bool { kind == .headphones || applyToSpeakers }

    /// The layer changes what a profile of `kind` plays: switched on, has content, and covers that kind.
    public func isActive(for kind: Profile.Kind) -> Bool { enabled && hasContent && applies(to: kind) }

    private enum CodingKeys: String, CodingKey { case enabled, left, right, sameForBothEars, applyToSpeakers, notch }

    /// Lenient: every field is optional and an unreadable one takes its default.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(enabled: (try? c.decodeIfPresent(Bool.self, forKey: .enabled)) ?? false,
                  left: ((try? c.decodeIfPresent(Audiogram.self, forKey: .left)) ?? nil) ?? .empty,
                  right: ((try? c.decodeIfPresent(Audiogram.self, forKey: .right)) ?? nil) ?? .empty,
                  sameForBothEars: (try? c.decodeIfPresent(Bool.self, forKey: .sameForBothEars)) ?? false,
                  applyToSpeakers: (try? c.decodeIfPresent(Bool.self, forKey: .applyToSpeakers)) ?? false,
                  notch: (try? c.decodeIfPresent(TinnitusNotch.self, forKey: .notch)) ?? nil)
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(enabled, forKey: .enabled)
        try c.encode(left, forKey: .left)
        try c.encode(right, forKey: .right)
        try c.encode(sameForBothEars, forKey: .sameForBothEars)
        try c.encode(applyToSpeakers, forKey: .applyToSpeakers)
        try c.encodeIfPresent(notch, forKey: .notch)
    }
}
